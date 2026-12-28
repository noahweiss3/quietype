import Combine
import Foundation
import QuietypeCore
import QuietypeKit

/// Where a model is between "not on this Mac" and "ready".
enum ModelState: Equatable {
    case notLoaded
    case downloading(Double)
    case loading
    /// Downloaded and cached on disk (or model-only warm standby); wakes automatically when needed.
    case standby
    case ready
    /// The download didn't finish or didn't verify. Anything already on disk is left as it was.
    case downloadFailed(String)
    /// The files are on disk but the model wouldn't load from them.
    case loadFailed(String)

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var isFailed: Bool {
        switch self {
        case .downloadFailed, .loadFailed: return true
        default: return false
        }
    }

    var summary: String {
        switch self {
        case .notLoaded: return "Not loaded"
        case let .downloading(fraction): return "Downloading \(Int(fraction * 100))%"
        case .loading: return "Loading…"
        case .standby: return "Standby"
        case .ready: return "Ready"
        case let .downloadFailed(message): return "Download failed: \(message)"
        case let .loadFailed(message): return "Couldn't load: \(message)"
        }
    }
}

/// Downloads, lazily loads, and manages idle residency for the cleanup model selected in settings.
/// Dictation and meeting notes share the one loaded model; idle timers and macOS memory/sleep
/// signals are delegated to `CleanupLifecycleController` in `QuietypeKit`.
@MainActor
final class CleanupModelLoader: ObservableObject {
    /// Describes the selected model, so work on a model that is no longer selected never reports here.
    @Published private(set) var state: ModelState = .notLoaded
    /// The loaded model, if any (either Hot or Warm Standby).
    private(set) var cleaner: (any CleanupEngine)?

    private let settings: AppSettings
    private let isMeetingActive: () -> Bool
    private let releaseASRCaches: () async -> Void
    private var lifecycle: CleanupLifecycleController!
    /// The model being loaded, if any. Everything that needs the cleaner waits on this one task.
    private var load: (model: CleanupModel, task: Task<(any CleanupEngine)?, Error>, cacheWarmOnly: Bool)?
    /// Set when the model was loaded only for meeting notes (rules-only mode).
    private var loadedForNotes = false
    /// Activity token held while a meeting is active so idle eviction never interrupts notes.
    private var meetingActivityToken: UUID?
    /// Ids of the models being downloaded, so selecting one again shows its progress rather than
    /// offering a second download of the same file.
    private var downloads: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []

    init(
        settings: AppSettings,
        isMeetingActive: @escaping () -> Bool,
        releaseASRCaches: @escaping () async -> Void = {}
    ) {
        self.settings = settings
        self.isMeetingActive = isMeetingActive
        self.releaseASRCaches = releaseASRCaches

        lifecycle = CleanupLifecycleController(
            onEnterWarmStandby: { [weak self] in
                await self?.enterWarmStandby() ?? false
            },
            onEnterDeepIdle: { [weak self] in
                await self?.enterDeepIdle()
            }
        )

        settings.$cleanupModelID.dropFirst().removeDuplicates().sink { [weak self] id in
            guard let self else { return }
            self.dropCleaner()
            self.lifecycle.markDeepIdle()
            self.state =
                self.downloads.contains(id)
                ? .downloading(0)
                : (self.isDownloaded && self.settings.cleanupMode != .rulesOnly ? .standby : .notLoaded)
            self.prepareAtLaunch()
        }.store(in: &cancellables)
        settings.$cleanupMode.dropFirst().removeDuplicates().sink { [weak self] mode in
            guard let self else { return }
            if mode == .rulesOnly {
                if !self.isMeetingActive() {
                    self.dropCleaner()
                    self.lifecycle.markDeepIdle()
                    self.state = .notLoaded
                }
            } else if self.cleaner == nil, self.isDownloaded, !self.state.isDownloading {
                self.state = .standby
                self.prepareAtLaunch()
            }
        }.store(in: &cancellables)
        settings.$speculativeDecoding
            .sink { [weak self] on in self?.cleaner?.speculative = on }
            .store(in: &cancellables)
    }

    var isDownloaded: Bool { ModelStore.isDownloaded(settings.cleanupModel) }

    /// False when the load-time check found that batched decoding is too slow on this Mac for
    /// speculative decoding to help, so it stays off whatever the setting says. Nil until loaded.
    var speculationPaysOff: Bool? { cleaner?.speculationPaysOff }

    /// Keeps the cleanup model unloaded at app launch (Deep Idle) so idle memory stays minimal.
    /// If the one-time disk KV/calibration cache doesn't exist yet, builds it once in the
    /// background (sharing the single in-flight load slot so concurrent dictation never double-loads)
    /// and immediately drops back to Deep Idle without blocking startup.
    func prepareAtLaunch() {
        guard settings.cleanupMode != .rulesOnly, isDownloaded else {
            if !state.isDownloading, cleaner == nil { state = .notLoaded }
            return
        }
        if cleaner == nil, !state.isDownloading, load == nil {
            state = .standby
        }
        let model = settings.cleanupModel
        let path = ModelStore.path(for: model)
        guard load == nil, cleaner == nil, !LlamaCleaner.hasWarmDiskCache(for: model, path: path) else { return }
        let task = Task { try await finishLoading(model, forNotes: false) }
        load = (model, task, cacheWarmOnly: true)
        Task { _ = try? await task.value }
    }

    /// Marks an active dictation or operation so idle/pressure timers never evict mid-flight.
    func beginActivity() -> UUID { lifecycle.beginActivity() }

    /// Ends an active operation and resumes idle timers (or applies deferred memory pressure).
    func endActivity(_ token: UUID) { lifecycle.endActivity(token) }

    /// Called on hotkey press (`startRecording`). In `.always` mode, kicks off async wake-up so
    /// reload overlaps with speech. In `.smart` mode, never wakes an unloaded or standby model —
    /// only touches an already-hot model to ramp GPU clocks.
    func prepareForRecording(mode: CleanupMode) {
        guard mode != .rulesOnly else { return }
        if mode == .always {
            wakeAsync()
        } else if let cleaner, cleaner.residency == .hot {
            cleaner.warmUp()
        }
    }

    /// Triggered asynchronously when a live segment in `.smart` mode detects a cleanup cue or
    /// dictionary hint, overlapping model wake-up with the remainder of the user's speech.
    func triggerCueWakeup() {
        guard settings.cleanupMode != .rulesOnly else { return }
        wakeAsync()
    }

    /// Returns a hot `CleanupEngine` for a dictation that actually needs LLM cleanup, awaiting or
    /// joining any in-flight load/restore. Returns nil if not downloaded or loading fails.
    func ensureCleanerForDictation() async -> (any CleanupEngine)? {
        guard settings.cleanupMode != .rulesOnly else { return nil }
        guard let loaded = try? await loadCleaner() else { return nil }
        if loaded.residency != .hot {
            do {
                _ = try await loaded.restoreContext()
            } catch {
                if loaded.model == settings.cleanupModel {
                    state = .loadFailed(error.localizedDescription)
                }
                return nil
            }
        }
        guard loaded.model == settings.cleanupModel else { return nil }
        state = .ready
        lifecycle.markHot()
        return loaded
    }

    /// Clears a load failure and tries again.
    func retryLoad() {
        guard !state.isDownloading else { return }
        state = isDownloaded && settings.cleanupMode != .rulesOnly ? .standby : .notLoaded
        if settings.cleanupMode != .rulesOnly {
            wakeAsync()
        }
    }

    /// Downloads the selected model. `replacing` fetches it again even when a file of the right
    /// size is on disk, for a copy that no longer loads; the new file is checked against the
    /// model's SHA-256 before it replaces the old one.
    func download(replacing: Bool = false) {
        let model = settings.cleanupModel
        state = .downloading(0)
        guard downloads.insert(model.id).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { downloads.remove(model.id) }
            do {
                _ = try await ModelStore.download(model, replacing: replacing) { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.settings.cleanupModel == model, self.state.isDownloading else { return }
                        self.state = .downloading(fraction)
                    }
                }
                guard settings.cleanupModel == model else { return }
                if replacing {
                    dropCleaner()
                    lifecycle.markDeepIdle()
                }
                state = settings.cleanupMode == .rulesOnly ? .notLoaded : .standby
                prepareAtLaunch()
            } catch {
                if settings.cleanupModel == model { state = .downloadFailed(error.localizedDescription) }
            }
        }
    }

    /// Meeting notes run on the cleanup model, in a context of their own. Returns nil when the
    /// model isn't downloaded. Rules-only mode doesn't load the model for dictation, so it is
    /// loaded here.
    func notesGenerator() async throws -> TextGenerator? {
        try Task.checkCancellation()
        if meetingActivityToken == nil {
            meetingActivityToken = lifecycle.beginActivity()
        }
        do {
            guard let loaded = try await loadCleaner() else {
                endMeetingActivityIfNeeded()
                return nil
            }
            try Task.checkCancellation() // the meeting was stopped while starting
            return try await loaded.makeTextGenerator()
        } catch {
            endMeetingActivityIfNeeded()
            throw error
        }
    }

    /// Called when a meeting ends: releases the meeting activity hold and drops the model if it
    /// was loaded solely for notes in rules-only mode.
    func releaseIfLoadedOnlyForNotes() {
        endMeetingActivityIfNeeded()
        guard loadedForNotes, settings.cleanupMode == .rulesOnly else { return }
        loadedForNotes = false
        dropCleaner()
        lifecycle.markDeepIdle()
        state = .notLoaded
    }

    private func endMeetingActivityIfNeeded() {
        if let token = meetingActivityToken {
            meetingActivityToken = nil
            lifecycle.endActivity(token)
        }
    }

    // MARK: - Private Wake & Eviction

    private func wakeAsync() {
        guard isDownloaded else { return }
        if let cleaner {
            guard cleaner.residency != .hot else {
                cleaner.warmUp()
                return
            }
            Task { [weak self] in
                _ = await self?.ensureCleanerForDictation()
            }
            return
        }
        Task { [weak self] in
            _ = try? await self?.loadCleaner()
        }
    }

    private func enterWarmStandby() async -> Bool {
        guard let cleaner, cleaner.residency == .hot, !isMeetingActive() else { return false }
        await cleaner.evictContext()
        guard self.cleaner === cleaner, cleaner.residency == .warmStandby else { return false }
        if settings.cleanupModel == cleaner.model {
            state = .standby
        }
        return true
    }

    private func enterDeepIdle() async {
        guard !isMeetingActive(), load == nil else { return }
        let previous = cleaner
        cleaner = nil
        if let previous {
            await previous.shutdown()
            if !state.isDownloading {
                state = isDownloaded && settings.cleanupMode != .rulesOnly ? .standby : .notLoaded
            }
        }
        await releaseASRCaches()
    }

    private func dropCleaner() {
        guard let previous = cleaner else { return }
        cleaner = nil
        Task { await previous.shutdown() }
    }

    /// The loaded model, loading it first if needed. A load already running is joined, so
    /// dictation and meeting notes never load it twice. Returns nil when the model isn't downloaded
    /// or a different one was selected while it loaded. Cancelling the caller ends its wait, not the
    /// load.
    private func loadCleaner() async throws -> (any CleanupEngine)? {
        if let cleaner { return cleaner }
        guard isDownloaded else { return nil }
        let model = settings.cleanupModel
        state = .loading
        if var existing = load, existing.model == model {
            // Promote a background launch cache-warm into a live demand so it stays Hot.
            if existing.cacheWarmOnly {
                existing.cacheWarmOnly = false
                load = existing
            }
            return try await existing.task.join()
        }
        let forNotes = settings.cleanupMode == .rulesOnly // dictation doesn't use the model in this mode
        let task = Task { try await finishLoading(model, forNotes: forNotes) }
        load = (model, task, cacheWarmOnly: false)
        return try await task.join()
    }

    /// Loads `model` and installs it as the cleaner. Runs once per load, as the task `loadCleaner`
    /// hands to everyone waiting.
    private func finishLoading(_ model: CleanupModel, forNotes: Bool) async throws -> (any CleanupEngine)? {
        let token = lifecycle.beginActivity()
        defer {
            if load?.model == model { load = nil }
            lifecycle.endActivity(token)
        }
        do {
            let loaded = try await LlamaCleanupRuntime.load(model, path: ModelStore.path(for: model))
            guard model == settings.cleanupModel else {
                await loaded.shutdown()
                return nil
            }
            // If this was a one-time launch cache warm and nobody asked for the model meanwhile,
            // drop straight back to Deep Idle with the disk cache now populated.
            if load?.model == model, load?.cacheWarmOnly == true {
                await loaded.shutdown()
                if !state.isDownloading {
                    state = settings.cleanupMode == .rulesOnly ? .notLoaded : .standby
                }
                lifecycle.markDeepIdle()
                return nil
            }
            loaded.speculative = settings.speculativeDecoding
            cleaner = loaded
            state = .ready
            lifecycle.markHot()
            if forNotes {
                loadedForNotes = true
                if !isMeetingActive() { releaseIfLoadedOnlyForNotes() } // the meeting was stopped while it loaded
            }
            return loaded
        } catch {
            let wasWarmOnly = (load?.model == model && load?.cacheWarmOnly == true)
            if !wasWarmOnly, model == settings.cleanupModel {
                state = .loadFailed(error.localizedDescription)
            }
            throw error
        }
    }
}
