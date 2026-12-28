import Foundation
import XCTest

@testable import QuietypeKit

@MainActor
final class CleanupLifecycleControllerTests: XCTestCase {
    func testConfigReadsEnvironmentOverridesAndClamps() {
        let defaults = CleanupLifecycleConfig.fromEnvironment([:])
        XCTAssertEqual(defaults.warmIdleSeconds, CleanupLifecycleConfig.defaultWarmIdleSeconds)
        XCTAssertEqual(defaults.deepIdleSeconds, CleanupLifecycleConfig.defaultDeepIdleSeconds)

        let overridden = CleanupLifecycleConfig.fromEnvironment([
            "QUIETYPE_WARM_IDLE_SECONDS": "12",
            "QUIETYPE_DEEP_IDLE_SECONDS": "45",
        ])
        XCTAssertEqual(overridden.warmIdleSeconds, 12)
        XCTAssertEqual(overridden.deepIdleSeconds, 45)

        // When deep < warm, warm clamps to deep.
        let clamped = CleanupLifecycleConfig.fromEnvironment([
            "QUIETYPE_WARM_IDLE_SECONDS": "60",
            "QUIETYPE_DEEP_IDLE_SECONDS": "10",
        ])
        XCTAssertEqual(clamped.warmIdleSeconds, 10)
        XCTAssertEqual(clamped.deepIdleSeconds, 10)

        // Invalid values fall back to defaults.
        let invalid = CleanupLifecycleConfig.fromEnvironment([
            "QUIETYPE_WARM_IDLE_SECONDS": "not-a-number",
            "QUIETYPE_DEEP_IDLE_SECONDS": "-5",
        ])
        XCTAssertEqual(invalid.warmIdleSeconds, CleanupLifecycleConfig.defaultWarmIdleSeconds)
        XCTAssertEqual(invalid.deepIdleSeconds, CleanupLifecycleConfig.defaultDeepIdleSeconds)
    }

    func testTwoStageIdleTimersTransitionHotToWarmStandbyToDeepIdle() async {
        var warmCount = 0
        var deepCount = 0
        var transitions: [CleanupResidency] = []

        let controller = CleanupLifecycleController(
            config: CleanupLifecycleConfig(warmIdleSeconds: 0.08, deepIdleSeconds: 0.20),
            observeSystemSignals: false,
            onEnterWarmStandby: {
                warmCount += 1
                return true
            },
            onEnterDeepIdle: {
                deepCount += 1
            }
        )
        controller.onStageChanged = { transitions.append($0) }
        defer { controller.stop() }

        controller.markHot()
        XCTAssertEqual(controller.stage, .hot)

        try? await Task.sleep(for: .milliseconds(130))
        XCTAssertEqual(controller.stage, .warmStandby)
        XCTAssertEqual(warmCount, 1)
        XCTAssertEqual(deepCount, 0)

        try? await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(controller.stage, .deepIdle)
        XCTAssertEqual(deepCount, 1)
        XCTAssertEqual(transitions, [.hot, .warmStandby, .deepIdle])
    }

    func testActivityHoldPreventsEvictionMidDictationOrMeeting() async {
        var warmCount = 0
        var deepCount = 0

        let controller = CleanupLifecycleController(
            config: CleanupLifecycleConfig(warmIdleSeconds: 0.06, deepIdleSeconds: 0.12),
            observeSystemSignals: false,
            onEnterWarmStandby: {
                warmCount += 1
                return true
            },
            onEnterDeepIdle: {
                deepCount += 1
            }
        )
        defer { controller.stop() }

        controller.markHot()
        let token = controller.beginActivity()

        try? await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(controller.stage, .hot)
        XCTAssertEqual(warmCount, 0)
        XCTAssertEqual(deepCount, 0)

        controller.endActivity(token)
        try? await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(controller.stage, .deepIdle)
        XCTAssertEqual(warmCount, 1)
        XCTAssertEqual(deepCount, 1)
    }

    func testMemoryPressureWarningAndCriticalAndSleep() async {
        var warmCount = 0
        var deepCount = 0

        let controller = CleanupLifecycleController(
            config: CleanupLifecycleConfig(warmIdleSeconds: 60, deepIdleSeconds: 600),
            observeSystemSignals: false,
            onEnterWarmStandby: {
                warmCount += 1
                return true
            },
            onEnterDeepIdle: {
                deepCount += 1
            }
        )
        defer { controller.stop() }

        controller.markHot()
        controller.handleMemoryPressure(.warning)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.stage, .warmStandby)
        XCTAssertEqual(warmCount, 1)
        XCTAssertEqual(deepCount, 0)

        controller.handleMemoryPressure(.critical)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.stage, .deepIdle)
        XCTAssertEqual(deepCount, 1)

        // Critical pressure while already in Deep Idle still runs Deep Idle cleanup (e.g., ASR cache clear).
        controller.handleMemoryPressure(.critical)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(deepCount, 2)

        // Sleep immediately drops Hot -> Deep Idle.
        controller.markHot()
        controller.handleWillSleep()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.stage, .deepIdle)
        XCTAssertEqual(deepCount, 3)
    }

    func testDeferredMemoryPressureAppliesAfterActivityEnds() async {
        var warmCount = 0
        var deepCount = 0

        let controller = CleanupLifecycleController(
            config: CleanupLifecycleConfig(warmIdleSeconds: 60, deepIdleSeconds: 600),
            observeSystemSignals: false,
            onEnterWarmStandby: {
                warmCount += 1
                return true
            },
            onEnterDeepIdle: {
                deepCount += 1
            }
        )
        defer { controller.stop() }

        controller.markHot()
        let token = controller.beginActivity()

        // Warning followed by sleep while busy: must not evict mid-activity, and critical/sleep wins.
        controller.handleMemoryPressure(.warning)
        controller.handleWillSleep()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.stage, .hot)
        XCTAssertEqual(warmCount, 0)
        XCTAssertEqual(deepCount, 0)

        controller.endActivity(token)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.stage, .deepIdle)
        XCTAssertEqual(warmCount, 0)
        XCTAssertEqual(deepCount, 1)
    }

    func testConcurrentActivityDuringWarmEvictionDoesNotCorruptStage() async {
        var resumeEvict: CheckedContinuation<Bool, Never>?
        var startedEvict: CheckedContinuation<Void, Never>?

        let controller = CleanupLifecycleController(
            config: CleanupLifecycleConfig(warmIdleSeconds: 60, deepIdleSeconds: 600),
            observeSystemSignals: false,
            onEnterWarmStandby: {
                startedEvict?.resume()
                startedEvict = nil
                return await withCheckedContinuation { continuation in
                    resumeEvict = continuation
                }
            },
            onEnterDeepIdle: {}
        )
        defer { controller.stop() }

        controller.markHot()
        await withCheckedContinuation { continuation in
            startedEvict = continuation
            controller.handleMemoryPressure(.warning)
        }

        // User starts dictating while warm eviction is still mid-flight.
        let token = controller.beginActivity()
        controller.markHot()
        resumeEvict?.resume(returning: true)
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.stage, .hot)
        controller.endActivity(token)
    }
}
