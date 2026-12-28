import AppKit
import Combine
import QuietypeCore
import QuietypeKit

/// Runs one dictation at a time: key down → record → key up → transcribe → clean up → paste.
/// Also loads the speech model and watches permissions; the cleanup model has its own loader.
@MainActor
final class AppController: ObservableObject {
    let settings: AppSettings
    let hud = RecordingHUD()
    let meeting: MeetingController
    let cleanup: CleanupModelLoader
    /// Real words, which the dictionary's sound-alike fixes and suggestions leave alone.
    let knownWords: KnownWords
    /// Words the history suggests adding to the dictionary, shared by Settings and the menu bar.
    let suggestions: DictionarySuggestionsModel
    /// Opt-in webcam clips for lip-reading research, shared by dictation and the session window
    /// since both use the one camera.
    let lipSampleRecorder = LipSampleRecorder()

    @Published private(set) var speechState: ModelState = .notLoaded
    @Published private(set) var history: [HistoryEntry] = []
    /// Why history couldn't be read, saved or cleared, for the History tab.
    @Published private(set) var historyError: String?
    @Published private(set) var usageStats = UsageStats()
    /// Why local usage stats couldn't be read, saved or cleared, for the Insights tab.
    @Published private(set) var usageStatsError: String?
    @Published private(set) var isRecording = false
    @Published private(set) var accessibilityGranted = Permissions.accessibilityGranted
    @Published private(set) var microphoneGranted = Permissions.microphoneGranted

    private let transcriber: ParakeetTranscriber
    /// Counts speech-model loads, so only the latest one reports into `speechState`.
    private var speechLoadGeneration = 0
    private let hotkey: HotkeyMonitor
    private let recorder = AudioRecorder()
    private let historyStore: HistoryStore
    private let usageStore: UsageStatsStore
    private var cancellables: Set<AnyCancellable> = []

    // The dictation in progress.
    private var live: LiveTranscription?
    private var session: LiveDictationSession?
    private var sessionCleanerID: ObjectIdentifier?
    private var dictationActivityToken: UUID?
    private var permissionTimer: Timer?
    private var feeder: Task<Void, Never>?
    private var targetBundleID: String?
    private var recordingStarted = Date()
    private var dictationTask: Task<Void, Never>?
    /// Why the saved history couldn't be read at launch; kept until history is cleared.
    private var historyLoadError: String?
    /// Why the saved usage stats couldn't be read at launch; kept until stats are reset.
    private var usageLoadError: String?
    /// The last text pasted this session, for Paste Last Dictation when history is off.
    private var lastDictation: String?

    init(settings: AppSettings) {
        self.settings = settings
        let knownWords = KnownWords()
        self.knownWords = knownWords
        suggestions = DictionarySuggestionsModel(settings: settings, knownWords: knownWords)
        let transcriber = ParakeetTranscriber()
        self.transcriber = transcriber
        let meeting = MeetingController(transcriber: transcriber)
        self.meeting = meeting
        cleanup = CleanupModelLoader(
            settings: settings,
            isMeetingActive: { [weak meeting] in meeting?.isActive ?? false },
            releaseASRCaches: { [weak transcriber] in await transcriber?.releaseTemporaryCaches() }
        )
        hotkey = HotkeyMonitor(
            key: settings.dictationKey, holdToTalkEnabled: settings.holdToTalkEnabled,
            doubleTapEnabled: settings.doubleTapEnabled)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        historyStore = HistoryStore(url: support.appendingPathComponent("Quietype/history.json"))
        usageStore = UsageStatsStore(url: support.appendingPathComponent("Quietype/usage.json"))
        do {
            history = try historyStore.load()
        } catch {
            historyLoadError = error.localizedDescription
            historyError = historyLoadError
        }
        do {
            if settings.trackUsageStats {
                usageStats = try usageStore.loadOrSeed(from: history)
            } else {
                usageStats = try usageStore.load() ?? UsageStats()
            }
        } catch {
            usageLoadError = error.localizedDescription
            usageStatsError = usageLoadError
        }

        hotkey.onAction = { [weak self] action in self?.handle(action) }
        hotkey.onFirstPress = { [weak self] in self?.prewarmLipSample() }
        recorder.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.hud.model.push(level: level) }
        }

        settings.$dictationKey.dropFirst().sink { [weak self] key in self?.hotkey.key = key }.store(in: &cancellables)
        settings.$dictionaryText.sink { [knownWords] text in
            knownWords.setUserTerms(PersonalDictionary(parsing: text).terms)
        }.store(in: &cancellables)
        settings.$holdToTalkEnabled.combineLatest(settings.$doubleTapEnabled).dropFirst().sink {
            [weak self] holdToTalkEnabled, doubleTapEnabled in
            self?.hotkey.setGestures(holdToTalkEnabled: holdToTalkEnabled, doubleTapEnabled: doubleTapEnabled)
        }.store(in: &cancellables)
        settings.$speechModel.dropFirst().removeDuplicates().sink { [weak self] _ in
            Task { await self?.loadSpeechModel() }
        }.store(in: &cancellables)
        meeting.cannotStart = { [weak self] in self?.meetingBlocker() }
        meeting.notesGenerator = { [weak self] in try await self?.cleanup.notesGenerator() }
        meeting.onFinished = { [weak self] in self?.cleanup.releaseIfLoadedOnlyForNotes() }
        suggestions.watch(history: $history.eraseToAnyPublisher())
    }

    func start() {
        hotkey.start()
        watchPermissions()
        Task {
            if !Permissions.microphoneGranted {
                _ = await Permissions.requestMicrophone()
                refreshPermissions()
            }
            lipSampleRecorder.requestAccessIfNeeded()
            await loadSpeechModel()
            cleanup.prepareAtLaunch()
        }
    }

    // MARK: Models

    /// Loads the selected speech model. Switching models while one loads starts another load;
    /// only the latest one reports, so a slow earlier load can't mark the wrong model ready.
    func loadSpeechModel() async {
        speechLoadGeneration += 1
        let generation = speechLoadGeneration
        let variant = settings.speechModel
        speechState = .downloading(0)
        do {
            try await transcriber.load(variant) { [weak self] fraction in
                Task { @MainActor in
                    // By variant, not generation: asking for the same model again joins the
                    // first request's download, whose progress arrives here.
                    guard let self, self.settings.speechModel == variant, self.speechState.isDownloading else { return }
                    self.speechState = .downloading(fraction)
                }
            }
            guard generation == speechLoadGeneration else { return }
            speechState = .ready
        } catch {
            guard generation == speechLoadGeneration else { return }
            switch error {
            case let TranscriberError.downloadFailed(underlying):
                speechState = .downloadFailed(underlying.localizedDescription)
            case let TranscriberError.loadFailed(underlying): speechState = .loadFailed(underlying.localizedDescription)
            default: speechState = .loadFailed(error.localizedDescription)
            }
        }
    }

    // MARK: Permissions

    func requestMicrophone() async {
        if Permissions.microphoneDenied { Permissions.openMicrophoneSettings() }
        _ = await Permissions.requestMicrophone()
        refreshPermissions()
    }

    /// Re-reads both permissions. System Settings changes them without telling the app, so this
    /// runs when the app becomes active, when the menu opens, and on a 2s timer only while a
    /// permission is still missing (zero idle timer wakeups once both are granted).
    func refreshPermissions() {
        let accessibility = Permissions.accessibilityGranted
        if accessibility != accessibilityGranted {
            // Global key monitors registered without Accessibility never fire, and the same goes
            // for ones registered before access was revoked, so register them again when it returns.
            if accessibility { hotkey.start() }
            accessibilityGranted = accessibility
        }
        let microphone = Permissions.microphoneGranted
        if microphone != microphoneGranted { microphoneGranted = microphone }
        updatePermissionTimer()
    }

    private func watchPermissions() {
        updatePermissionTimer()
    }

    private func updatePermissionTimer() {
        let allGranted = accessibilityGranted && microphoneGranted
        if allGranted {
            permissionTimer?.invalidate()
            permissionTimer = nil
            return
        }
        guard permissionTimer == nil else { return }
        // Scheduled on the main run loop, so it fires on the main thread.
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.refreshPermissions() }
        }
        timer.tolerance = 1
        permissionTimer = timer
    }

    // MARK: Dictation

    private func handle(_ action: HotkeyStateMachine.Action) {
        switch action {
        case .startRecording: startRecording()
        case .enterHandsFree: if isRecording { hud.show(.recording(handsFree: true)) }
        case .finishRecording: finishRecording()
        case .cancelRecording: cancelRecording()
        }
    }

    /// Why meeting notes can't start now, or nil. Dictation and meetings share the microphone and
    /// the models, so each refuses to start while the other runs; `startRecording` checks the
    /// other direction.
    private func meetingBlocker() -> String? {
        if isRecording || dictationTask != nil {
            return "A dictation is still in progress. Finish or cancel it, then start meeting notes."
        }
        guard speechState != .ready else { return nil }
        return "The speech model isn't ready yet (\(speechState.summary)). Try again when Settings shows it as Ready."
    }

    /// Starts the lip-sample camera on the first tap, since it takes a couple of seconds to begin
    /// writing frames. Thrown away if no dictation follows within the double-tap window.
    private func prewarmLipSample() {
        guard !isRecording, dictationTask == nil, lipSampleRecorder.isEnabled else { return }
        lipSampleRecorder.start()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !self.isRecording, self.dictationTask == nil else { return }
            self.lipSampleRecorder.cancel()
        }
    }

    private func startRecording() {
        guard dictationTask == nil else { return hotkey.reset() } // still pasting the previous one
        guard !meeting.isActive else {
            hotkey.reset()
            return hud.flash("Dictation is paused during meeting notes")
        }
        guard speechState == .ready else {
            hotkey.reset()
            return hud.flash(
                speechState == .loading || speechState.isDownloading
                    ? "Speech model is loading…" : "Speech model not ready")
        }
        guard !Permissions.microphoneDenied else {
            hotkey.reset()
            return hud.flash("Microphone access is off")
        }

        targetBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let context = dictationContext(forBundleID: targetBundleID)
        let activityToken = cleanup.beginActivity()
        let activeCleaner: TextCleaner? = settings.cleanupMode == .rulesOnly ? nil : cleanup.cleaner
        cleanup.prepareForRecording(mode: settings.cleanupMode)
        let cleanupLoader = cleanup
        let onNeedsLLM: (@Sendable () -> Void)? =
            settings.cleanupMode == .rulesOnly
            ? nil
            : { @Sendable [weak cleanupLoader] in
                Task { @MainActor in cleanupLoader?.triggerCueWakeup() }
            }
        let session = LiveDictationSession(
            cleaner: activeCleaner,
            context: context,
            onNeedsLLM: onNeedsLLM
        )
        let live = LiveTranscription(transcriber: transcriber, segmenter: .dictation) { segment in
            session.enqueue(segment)
        }
        do {
            let stream = try recorder.start()
            feeder = Task.detached {
                for await chunk in stream { await live.append(chunk) }
            }
        } catch {
            cleanup.endActivity(activityToken)
            Task { await session.cancel() }
            hotkey.reset()
            return hud.flash("Mic error: \(error.localizedDescription)")
        }
        lipSampleRecorder.start()
        self.live = live
        self.session = session
        self.sessionCleanerID = activeCleaner.map { ObjectIdentifier($0 as AnyObject) }
        self.dictationActivityToken = activityToken
        recordingStarted = Date()
        isRecording = true
        hud.model.levels = hud.model.levels.map { _ in 0 }
        hud.model.recordingStarted = recordingStarted
        hud.show(.recording(handsFree: false))
        if settings.playSounds { NSSound(named: "Tink")?.play() }
    }

    private func cancelRecording() {
        guard isRecording else { return }
        recorder.stop()
        lipSampleRecorder.cancel()
        feeder?.cancel()
        feeder = nil
        if let live { Task { await live.cancel() } } // segments already queued would still run
        if let session { Task { await session.cancel() } }
        live = nil
        session = nil
        sessionCleanerID = nil
        if let token = dictationActivityToken {
            dictationActivityToken = nil
            cleanup.endActivity(token)
        }
        isRecording = false
        hud.model.recordingStarted = nil
        hud.show(.hidden)
    }

    private func finishRecording() {
        guard isRecording, let live, let feeder else { return }
        let released = Date()
        let session = self.session
        let sessionCleanerID = self.sessionCleanerID
        let activityToken = self.dictationActivityToken
        recorder.stop()
        lipSampleRecorder.stop()
        isRecording = false
        hud.model.recordingStarted = nil
        self.live = nil
        self.session = nil
        self.sessionCleanerID = nil
        self.dictationActivityToken = nil
        self.feeder = nil
        if settings.playSounds { NSSound(named: "Pop")?.play() }

        guard released.timeIntervalSince(recordingStarted) > 0.25 else {
            if let activityToken { cleanup.endActivity(activityToken) }
            lipSampleRecorder.cancel()
            feeder.cancel()
            Task {
                await live.cancel()
                await session?.cancel()
            }
            return hud.show(.hidden)
        }
        hud.show(.processing)

        let bundleID = targetBundleID
        let context = dictationContext(forBundleID: bundleID)

        dictationTask = Task {
            defer {
                dictationTask = nil
                if let activityToken { cleanup.endActivity(activityToken) }
                lipSampleRecorder.cancel() // a clip that never reached finish
                lipSampleRecorder.requestAccessIfNeeded(after: .seconds(1)) // after the paste lands
            }
            do {
                await feeder.value // all audio delivered
                let transcript = try await live.finish()
                guard !transcript.text.isEmpty else {
                    // No speech, maybe words mouthed silently: nothing to paste, but the clip is a sample.
                    lipSampleRecorder.finishSilent(appBundleID: bundleID, audioSeconds: transcript.audioSeconds)
                    await session?.cancel()
                    return hud.show(.hidden)
                }

                let needsLLM = DictationProcessor.needsLLM(transcript.text, context: context)
                let currentCleaner: TextCleaner? =
                    needsLLM ? await cleanup.ensureCleanerForDictation() : nil
                let currentCleanerID = currentCleaner.map { ObjectIdentifier($0 as AnyObject) }

                hud.show(.cleaningUp)
                let processed: ProcessedDictation
                if let session, currentCleaner == nil || sessionCleanerID == currentCleanerID {
                    processed = await session.finish(finalRaw: transcript.text, context: context)
                } else {
                    await session?.cancel()
                    let processor = DictationProcessor(cleaner: currentCleaner)
                    processed = await processor.process(transcript.text, context: context)
                }
                if !processed.text.isEmpty { Paster.paste(processed.text) }
                hud.show(.hidden)
                lastDictation = processed.text
                lipSampleRecorder.finish(
                    transcript: processed.text, rawTranscript: transcript.text, appBundleID: bundleID,
                    audioSeconds: transcript.audioSeconds)
                guard settings.keepHistory || settings.trackUsageStats else { return }

                let entry = HistoryEntry(
                    appBundleID: bundleID,
                    audioSeconds: transcript.audioSeconds,
                    transcribeSeconds: transcript.finishSeconds,
                    totalSeconds: Date().timeIntervalSince(released),
                    result: processed
                )
                if settings.trackUsageStats { recordUsage(entry) }
                if settings.keepHistory { record(entry) }
            } catch {
                await session?.cancel()
                hud.flash("Transcription failed: \(error.localizedDescription)")
            }
        }
    }

    private func dictationContext(forBundleID bundleID: String?) -> DictationContext {
        DictationContext(
            style: AppStyles.style(forBundleID: bundleID),
            mode: settings.cleanupMode,
            dictionary: settings.dictionary,
            snippets: Snippets(settings.snippets),
            appendTrailingSpace: settings.appendTrailingSpace,
            removeFillers: settings.removeFillerWords,
            isKnownWord: knownWords.checker
        )
    }

    // MARK: History

    /// Adds a finished dictation to the history. If the file can't be written it still shows up
    /// for this session.
    private func record(_ entry: HistoryEntry) {
        do {
            history = try historyStore.add(entry)
            historyError = historyLoadError
        } catch {
            history = [entry] + history
            historyError = "Couldn't save this dictation to the history file: \(error.localizedDescription)"
            hud.flash("Couldn't save to history")
        }
    }

    func pasteLast() {
        guard let last = lastDictation ?? history.first?.result.text, !last.isEmpty else { return }
        Paster.paste(last)
    }

    func clearHistory() {
        do {
            try historyStore.clear()
            history = []
            lastDictation = nil
            historyLoadError = nil
            historyError = nil
        } catch {
            historyError = "Couldn't clear the history: \(error.localizedDescription)"
        }
    }

    // MARK: Usage Analytics

    private func recordUsage(_ entry: HistoryEntry) {
        var updated = usageStats
        updated.record(entry)
        usageStats = updated
        do {
            try usageStore.save(updated)
            usageStatsError = usageLoadError
        } catch {
            usageStatsError = "Couldn't save local usage stats: \(error.localizedDescription)"
        }
    }

    func resetUsageStats() {
        do {
            try usageStore.clear()
            usageStats = UsageStats()
            usageLoadError = nil
            usageStatsError = nil
        } catch {
            usageStatsError = "Couldn't reset usage stats: \(error.localizedDescription)"
        }
    }
}
