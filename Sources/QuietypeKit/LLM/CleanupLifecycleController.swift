import AppKit
import Foundation

/// Residency tier for the on-device cleanup LLM.
public enum CleanupResidency: Equatable, Sendable {
    /// Neither `llama_model` nor `llama_context` is loaded (~0 MB LLM footprint).
    case deepIdle
    /// `llama_model` is loaded, while `llama_context` is evicted (~466 MB reclaimed).
    case warmStandby
    /// Both `llama_model` and `llama_context` (with cached prefix KV) are resident.
    case hot
}

/// Configurable idle durations for the two-stage LLM lifecycle.
public struct CleanupLifecycleConfig: Equatable, Sendable {
    public static let defaultWarmIdleSeconds: TimeInterval = 180
    public static let defaultDeepIdleSeconds: TimeInterval = 900

    public var warmIdleSeconds: TimeInterval
    public var deepIdleSeconds: TimeInterval

    public init(
        warmIdleSeconds: TimeInterval = defaultWarmIdleSeconds,
        deepIdleSeconds: TimeInterval = defaultDeepIdleSeconds
    ) {
        let clampedDeep = max(0, deepIdleSeconds)
        let clampedWarm = min(max(0, warmIdleSeconds), clampedDeep)
        self.warmIdleSeconds = clampedWarm
        self.deepIdleSeconds = clampedDeep
    }

    /// Reads optional `QUIETYPE_WARM_IDLE_SECONDS` and `QUIETYPE_DEEP_IDLE_SECONDS` overrides so
    /// lifecycle transitions can be tested and profiled deterministically in seconds.
    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> CleanupLifecycleConfig {
        func parse(_ key: String, fallback: TimeInterval) -> TimeInterval {
            guard let raw = env[key], let value = Double(raw), value.isFinite, value >= 0 else {
                return fallback
            }
            return value
        }
        let warm = parse("QUIETYPE_WARM_IDLE_SECONDS", fallback: defaultWarmIdleSeconds)
        let deep = parse("QUIETYPE_DEEP_IDLE_SECONDS", fallback: defaultDeepIdleSeconds)
        return CleanupLifecycleConfig(warmIdleSeconds: warm, deepIdleSeconds: deep)
    }
}

public enum SystemMemoryPressure: Equatable, Sendable {
    case warning
    case critical
}

/// Observes macOS memory pressure (`DispatchSource`) and system sleep (`NSWorkspace`) signals.
@MainActor
public final class SystemLifecycleMonitor {
    private var pressureSource: DispatchSourceMemoryPressure?
    nonisolated(unsafe) private var sleepObserver: NSObjectProtocol?

    public init(
        onMemoryPressure: @escaping @MainActor (SystemMemoryPressure) -> Void,
        onWillSleep: @escaping @MainActor () -> Void
    ) {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak source] in
            guard let source else { return }
            let event = source.data
            if event.contains(.critical) {
                MainActor.assumeIsolated { onMemoryPressure(.critical) }
            } else if event.contains(.warning) {
                MainActor.assumeIsolated { onMemoryPressure(.warning) }
            }
        }
        source.resume()
        pressureSource = source

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { onWillSleep() }
        }
    }

    public func stop() {
        pressureSource?.cancel()
        pressureSource = nil
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
            self.sleepObserver = nil
        }
    }

    deinit {
        pressureSource?.cancel()
        if let sleepObserver {
            let observer = sleepObserver
            DispatchQueue.main.async {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
        }
    }
}

/// Owns the two-stage idle state machine (`hot` -> `warmStandby` -> `deepIdle`) and responds to
/// macOS memory pressure and sleep notifications without ever evicting mid-dictation or mid-meeting.
@MainActor
public final class CleanupLifecycleController {
    private enum PendingPressure {
        case warmStandby
        case deepIdle
    }

    public let config: CleanupLifecycleConfig
    public private(set) var stage: CleanupResidency = .deepIdle {
        didSet {
            if stage != oldValue { onStageChanged?(stage) }
        }
    }
    public var onStageChanged: ((CleanupResidency) -> Void)?

    private let onEnterWarmStandby: () async -> Bool
    private let onEnterDeepIdle: () async -> Void
    private var systemMonitor: SystemLifecycleMonitor?

    private var busyTokens: Set<UUID> = []
    private var pendingPressure: PendingPressure?
    private var generation: UInt64 = 0
    private var warmTimer: Task<Void, Never>?
    private var deepTimer: Task<Void, Never>?
    private var transitionTask: Task<Void, Never>?

    public var isBusy: Bool { !busyTokens.isEmpty }

    public init(
        config: CleanupLifecycleConfig = .fromEnvironment(),
        observeSystemSignals: Bool = true,
        onEnterWarmStandby: @escaping () async -> Bool,
        onEnterDeepIdle: @escaping () async -> Void
    ) {
        self.config = config
        self.onEnterWarmStandby = onEnterWarmStandby
        self.onEnterDeepIdle = onEnterDeepIdle

        if observeSystemSignals {
            systemMonitor = SystemLifecycleMonitor(
                onMemoryPressure: { [weak self] pressure in
                    self?.handleMemoryPressure(pressure)
                },
                onWillSleep: { [weak self] in
                    self?.handleWillSleep()
                }
            )
        }
    }

    deinit {
        warmTimer?.cancel()
        deepTimer?.cancel()
        transitionTask?.cancel()
    }

    /// Marks an active dictation, meeting, or model load so idle/pressure eviction cannot interrupt it.
    public func beginActivity() -> UUID {
        let token = UUID()
        busyTokens.insert(token)
        generation &+= 1
        cancelTimers()
        return token
    }

    /// Ends a previously begun activity. When no activities remain, applies any deferred pressure
    /// event or restarts the idle countdown.
    public func endActivity(_ token: UUID) {
        guard busyTokens.remove(token) != nil else { return }
        guard !isBusy else { return }

        if let pending = pendingPressure {
            pendingPressure = nil
            switch pending {
            case .warmStandby:
                transitionToWarmStandby(scheduleRemainingDeepTimer: true)
            case .deepIdle:
                transitionToDeepIdle()
            }
            return
        }

        scheduleTimersIfIdle()
    }

    /// Records that the cleanup LLM is now Hot (both model and context resident) and resets idle timers.
    public func markHot() {
        generation &+= 1
        stage = .hot
        scheduleTimersIfIdle()
    }

    /// Records that the cleanup LLM is in Warm Standby (model loaded, context evicted).
    public func markWarmStandby() {
        generation &+= 1
        stage = .warmStandby
        scheduleTimersIfIdle()
    }

    /// Records that the cleanup LLM has been completely unloaded to Deep Idle.
    public func markDeepIdle() {
        generation &+= 1
        pendingPressure = nil
        stage = .deepIdle
        cancelTimers()
    }

    /// Handles a macOS memory pressure signal (or test-injected pressure event).
    public func handleMemoryPressure(_ pressure: SystemMemoryPressure) {
        switch pressure {
        case .warning:
            if isBusy {
                if pendingPressure == nil { pendingPressure = .warmStandby }
                return
            }
            guard stage == .hot else { return }
            transitionToWarmStandby(scheduleRemainingDeepTimer: true)

        case .critical:
            if isBusy {
                pendingPressure = .deepIdle
                return
            }
            transitionToDeepIdle()
        }
    }

    /// Handles `NSWorkspace.willSleepNotification` (or test-injected sleep event).
    public func handleWillSleep() {
        if isBusy {
            pendingPressure = .deepIdle
            return
        }
        transitionToDeepIdle()
    }

    /// Stops observing system signals and cancels any pending timers.
    public func stop() {
        generation &+= 1
        cancelTimers()
        transitionTask?.cancel()
        transitionTask = nil
        systemMonitor?.stop()
        systemMonitor = nil
    }

    // MARK: - Scheduling & Transitions

    private func cancelTimers() {
        warmTimer?.cancel()
        warmTimer = nil
        deepTimer?.cancel()
        deepTimer = nil
    }

    private func scheduleTimersIfIdle() {
        cancelTimers()
        guard !isBusy else { return }

        let expectedGen = generation
        switch stage {
        case .hot:
            if config.warmIdleSeconds < config.deepIdleSeconds {
                let warmDelay = config.warmIdleSeconds
                warmTimer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(warmDelay))
                    guard !Task.isCancelled, let self, self.generation == expectedGen, !self.isBusy else { return }
                    self.transitionToWarmStandby(scheduleRemainingDeepTimer: false)
                }
            }
            scheduleDeepTimer(after: config.deepIdleSeconds, expectedGen: expectedGen)

        case .warmStandby:
            let remaining = max(0, config.deepIdleSeconds - config.warmIdleSeconds)
            scheduleDeepTimer(after: remaining, expectedGen: expectedGen)

        case .deepIdle:
            break
        }
    }

    private func scheduleDeepTimer(after delay: TimeInterval, expectedGen: UInt64) {
        deepTimer?.cancel()
        deepTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == expectedGen, !self.isBusy else { return }
            self.transitionToDeepIdle()
        }
    }

    private func transitionToWarmStandby(scheduleRemainingDeepTimer: Bool) {
        guard !isBusy, stage == .hot else { return }
        warmTimer?.cancel()
        warmTimer = nil
        let expectedGen = generation
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            guard let self else { return }
            let entered = await self.onEnterWarmStandby()
            guard !Task.isCancelled, self.generation == expectedGen, !self.isBusy else { return }
            if entered {
                self.stage = .warmStandby
                if scheduleRemainingDeepTimer {
                    let remaining = max(0, self.config.deepIdleSeconds - self.config.warmIdleSeconds)
                    self.scheduleDeepTimer(after: remaining, expectedGen: expectedGen)
                }
            }
        }
    }

    private func transitionToDeepIdle() {
        guard !isBusy else { return }
        generation &+= 1
        let expectedGen = generation
        cancelTimers()
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            guard let self else { return }
            await self.onEnterDeepIdle()
            malloc_zone_pressure_relief(nil, 0)
            guard !Task.isCancelled, self.generation == expectedGen, !self.isBusy else { return }
            self.stage = .deepIdle
        }
    }
}
