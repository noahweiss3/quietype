import AVFoundation
import Foundation
import os

/// Records video-only webcam clips for lip-reading research, saved as a `.mov` with a sibling
/// `.json` in ~/Library/Application Support/Quietype/LipSamples/. Off unless a count in
/// UserDefaults is above zero, and the camera only runs while a clip records: during a dictation,
/// or during a take in the lip-reading session window.
///
/// Each count is how many more clips of its kind to keep:
/// - `lipSampleRemaining`: dictation clips. One with speech is kept as `"mode": "spoken"` with
///   its transcript. One with no speech at all, from mouthing words silently, is kept as
///   `"silent-unlabeled"` with an empty transcript.
/// - `lipSilentRemaining`: silent dictation clips only. A silent clip spends this count first and
///   `lipSampleRemaining` once it runs out; a spoken clip only ever spends `lipSampleRemaining`.
///   With only this count set the camera still records each dictation, since there's no telling
///   beforehand whether it will have speech, but clips with speech are deleted.
///
/// Takes from the session window (`"silent-labeled"`, the transcript is the sentence shown) are
/// each asked for, so they spend neither count.
@MainActor
final class LipSampleRecorder {
    /// The result of asking for a labeled take.
    enum LabeledStart {
        case started
        /// A dictation clip is recording.
        case busy
        case noCameraAccess
    }

    private enum Budget: String, CaseIterable {
        case spoken = "lipSampleRemaining"
        case silent = "lipSilentRemaining"
    }

    private let camera = LipSampleCamera()
    private var current: Clip?
    /// Clips being saved, per count, so the counts can't be overspent while saves finish.
    private var savesInProgress: [Budget: Int] = [:]
    private var requestingAccess = false

    /// Whether either count is above zero.
    var isEnabled: Bool { Budget.allCases.contains { UserDefaults.standard.integer(forKey: $0.rawValue) > 0 } }

    // MARK: Dictation clips

    /// Starts recording a dictation clip if a count allows one. Never asks for camera access: the
    /// prompt would take focus from the app being dictated into (see `requestAccessIfNeeded`).
    func start() {
        guard current == nil, available(.spoken) || available(.silent),
            AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        else { return }
        begin(Clip(kind: .dictation))
    }

    /// Releases the camera as soon as the hotkey ends, while the transcript is still processing.
    func stop() {
        guard let clip = current, clip.kind == .dictation else { return }
        requestStop(clip)
    }

    /// Keeps the dictation clip as a spoken sample if `lipSampleRemaining` allows.
    func finish(transcript: String, rawTranscript: String, appBundleID: String?, audioSeconds: Double) {
        guard let clip = take(.dictation) else { return }
        guard available(.spoken) else { return discard(clip) }
        keep(
            clip, spending: .spoken,
            LipSampleMetadata(
                date: clip.date, mode: .spoken, transcript: transcript, rawTranscript: rawTranscript,
                appBundleID: appBundleID, audioSeconds: audioSeconds))
    }

    /// Keeps a dictation clip that had no speech, from `lipSilentRemaining` or else
    /// `lipSampleRemaining`.
    func finishSilent(appBundleID: String?, audioSeconds: Double) {
        guard let clip = take(.dictation) else { return }
        guard let budget = [Budget.silent, .spoken].first(where: available) else { return discard(clip) }
        keep(
            clip, spending: budget,
            LipSampleMetadata(
                date: clip.date, mode: .silentUnlabeled, transcript: "", rawTranscript: "", appBundleID: appBundleID,
                audioSeconds: audioSeconds))
    }

    /// Throws away the dictation clip, if one is recording or waiting for its transcript.
    func cancel() {
        discard(take(.dictation))
    }

    /// Asks for camera access if collection is on and macOS hasn't asked yet. Called at launch and
    /// a moment after each dictation, so the prompt can't swallow a paste.
    func requestAccessIfNeeded(after delay: Duration = .zero) {
        guard isEnabled, !requestingAccess, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined else {
            return
        }
        requestingAccess = true
        Task {
            defer { requestingAccess = false }
            try? await Task.sleep(for: delay)
            // A dictation started meanwhile; the next one asks.
            guard current == nil, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined else { return }
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
    }

    // MARK: Labeled takes

    /// Starts a take for the session window, asking for camera access first if macOS hasn't yet.
    /// `onRecording` runs once the camera is writing frames, `onFailure` if it couldn't record;
    /// after `onFailure` the take is over.
    func startLabeled(
        onRecording: @escaping @MainActor () -> Void, onFailure: @escaping @MainActor () -> Void
    ) async -> LabeledStart {
        guard current == nil else { return .busy }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return .noCameraAccess }
            guard current == nil else { return .busy }
        default:
            return .noCameraAccess
        }
        let clip = Clip(kind: .labeled)
        clip.onRecording = onRecording
        clip.onFailure = onFailure
        begin(clip)
        return .started
    }

    /// Stops the take and saves it labeled with `label`. False if there was no take or it
    /// couldn't be saved, for example because it was under a second long.
    func finishLabeled(label: String) async -> Bool {
        guard let clip = take(.labeled) else { return false }
        return await withCheckedContinuation { continuation in
            clip.onSaved = { continuation.resume(returning: $0) }
            keep(
                clip, spending: nil,
                LipSampleMetadata(
                    date: clip.date, mode: .silentLabeled, transcript: label, rawTranscript: "", appBundleID: nil,
                    audioSeconds: nil))
        }
    }

    /// Stops and throws away the take, if there is one.
    func cancelLabeled() {
        discard(take(.labeled))
    }

    // MARK: Clips

    private func available(_ budget: Budget) -> Bool {
        UserDefaults.standard.integer(forKey: budget.rawValue) > savesInProgress[budget, default: 0]
    }

    private func begin(_ clip: Clip) {
        current = clip
        let url = clip.url
        camera.start(to: url, stopRequested: clip.stopRequested) { [weak self] in
            clip.recordingStarted = Date()
            guard let self, current === clip else { return }
            clip.onRecording?()
        } completion: { [weak self] success in
            guard let self else {
                Task.detached { discardLipSample(at: url) }
                return
            }
            ended(clip, success: success)
        }
    }

    private func ended(_ clip: Clip, success: Bool) {
        clip.succeeded = success
        // A take that failed on its own, not because it was stopped, is over.
        if !success, clip.kind == .labeled, current === clip, case .undecided = clip.disposition {
            current = nil
            clip.disposition = .discard
            clip.onFailure?()
        }
        resolve(clip)
    }

    private func requestStop(_ clip: Clip) {
        let shouldStop = clip.stopRequested.withLock { requested in
            guard !requested else { return false }
            requested = true
            return true
        }
        if shouldStop { camera.stop(clip.url) }
    }

    /// Stops the camera for the current clip of `kind` and hands it over; it's no longer current.
    private func take(_ kind: Clip.Kind) -> Clip? {
        guard let clip = current, clip.kind == kind else { return nil }
        requestStop(clip)
        current = nil
        return clip
    }

    private func keep(_ clip: Clip, spending budget: Budget?, _ metadata: LipSampleMetadata) {
        if let budget { savesInProgress[budget, default: 0] += 1 }
        var metadata = metadata
        metadata.videoStartOffset = clip.recordingStarted.map { $0.timeIntervalSince(clip.date) }
        clip.disposition = .save(metadata, budget)
        resolve(clip)
    }

    private func discard(_ clip: Clip?) {
        guard let clip else { return }
        clip.disposition = .discard
        resolve(clip)
    }

    /// Saves or deletes the movie once both the camera has finished and the clip's fate is known.
    private func resolve(_ clip: Clip) {
        guard let succeeded = clip.succeeded else { return }
        let url = clip.url
        switch clip.disposition {
        case .undecided:
            break
        case .discard:
            Task.detached { discardLipSample(at: url) }
        case .save(let metadata, let budget):
            Task {
                let saved = await Task.detached {
                    defer { discardLipSample(at: url) }
                    return succeeded ? await metadata.save(movie: url) : false
                }.value
                if let budget {
                    if saved {
                        let defaults = UserDefaults.standard
                        let remaining = defaults.integer(forKey: budget.rawValue)
                        if remaining > 0 { defaults.set(remaining - 1, forKey: budget.rawValue) }
                    }
                    savesInProgress[budget, default: 0] -= 1
                }
                clip.onSaved?(saved)
            }
        }
    }

    @MainActor
    private final class Clip {
        enum Kind {
            case dictation
            case labeled
        }

        enum Disposition {
            case undecided
            case discard
            /// Save, spending one from the count, if any.
            case save(LipSampleMetadata, Budget?)
        }

        let kind: Kind
        let date = Date()
        let url = URL.temporaryDirectory.appendingPathComponent("Quietype-\(UUID().uuidString).mov")
        let stopRequested = OSAllocatedUnfairLock(initialState: false)
        var succeeded: Bool?
        /// When the camera started writing frames; the gap from `date` is cut from the clip's start.
        var recordingStarted: Date?
        var disposition = Disposition.undecided
        /// For labeled takes: the camera started writing, it failed before being stopped, or the
        /// save finished (true if it saved).
        var onRecording: (@MainActor () -> Void)?
        var onFailure: (@MainActor () -> Void)?
        var onSaved: (@MainActor (Bool) -> Void)?

        init(kind: Kind) { self.kind = kind }
    }
}

private struct LipSampleMetadata: Encodable, Sendable {
    enum Mode: String, Encodable {
        /// Recorded while dictating out loud; the transcript is what was said.
        case spoken
        /// Recorded during a dictation that had no speech: words mouthed silently, text unknown.
        case silentUnlabeled = "silent-unlabeled"
        /// Mouthed silently in the session window; the transcript is the sentence shown.
        case silentLabeled = "silent-labeled"
    }

    let date: Date
    let mode: Mode
    let transcript: String
    let rawTranscript: String
    let appBundleID: String?
    /// Nil for labeled takes, which record no audio.
    let audioSeconds: Double?
    /// Seconds from the start of the dictation (or take) to the first video frame: the camera
    /// takes a moment to start, so the clip misses that much of the beginning.
    var videoStartOffset: Double?

    private enum CodingKeys: String, CodingKey {
        case date, mode, transcript, rawTranscript, appBundleID, audioSeconds, videoStartOffset
    }

    private var timestamp: String {
        date.formatted(
            .iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: true).timeSeparator(
                .omitted))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(timestamp, forKey: .date)
        try container.encode(mode, forKey: .mode)
        try container.encode(transcript, forKey: .transcript)
        try container.encode(rawTranscript, forKey: .rawTranscript)
        try container.encode(appBundleID, forKey: .appBundleID)
        try container.encode(audioSeconds, forKey: .audioSeconds)
        try container.encodeIfPresent(videoStartOffset, forKey: .videoStartOffset)
    }

    func save(movie: URL) async -> Bool {
        let files = FileManager.default
        do {
            let duration = try await AVURLAsset(url: movie).load(.duration).seconds
            guard duration.isFinite, duration >= 1 else {
                lipSampleLog.info("Skipped a lip sample shorter than a second (\(duration) s)")
                return false
            }

            try files.createDirectory(
                at: lipSampleDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let basename = lipSampleDirectory.appendingPathComponent(timestamp)
            let finalMovie = basename.appendingPathExtension("mov")
            let metadata = try JSONEncoder().encode(self)
            try files.moveItem(at: movie, to: finalMovie)
            do {
                try metadata.write(to: basename.appendingPathExtension("json"), options: .atomic)
            } catch {
                discardLipSample(at: finalMovie)
                throw error
            }
            return true
        } catch {
            lipSampleLog.error("Could not save lip sample: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }
}

/// Where saved clips go.
let lipSampleDirectory = URL.applicationSupportDirectory.appending(
    path: "Quietype/LipSamples", directoryHint: .isDirectory)

private let lipSampleLog = Logger(subsystem: "com.noahweiss.quietype", category: "LipSamples")

private func discardLipSample(at url: URL) {
    do {
        try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
        // The capture failed before making a file, or the movie has already been moved.
    } catch {
        lipSampleLog.error("Could not delete lip sample: \(error.localizedDescription, privacy: .private)")
    }
}

// All session and recording state is confined to the serial capture queue.
private final class LipSampleCamera: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private struct Recording {
        let url: URL
        let started: @MainActor @Sendable () -> Void
        let completion: @MainActor @Sendable (Bool) -> Void
    }

    private let queue = DispatchQueue(label: "com.noahweiss.quietype.lip-sample-camera")
    private var session: AVCaptureSession?
    private var output: AVCaptureMovieFileOutput?
    private var recording: Recording?

    /// `started` runs once frames are being written; `completion` always runs, once.
    func start(
        to url: URL,
        stopRequested: OSAllocatedUnfairLock<Bool>,
        started: @escaping @MainActor @Sendable () -> Void,
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        queue.async {
            guard !stopRequested.withLock({ $0 }), self.recording == nil, self.prepare(),
                let session = self.session, let output = self.output, !stopRequested.withLock({ $0 })
            else {
                Task { @MainActor in completion(false) }
                return
            }
            session.startRunning()
            guard session.isRunning else {
                lipSampleLog.error("Could not start lip sample camera")
                Task { @MainActor in completion(false) }
                return
            }
            guard !stopRequested.withLock({ $0 }) else {
                session.stopRunning()
                Task { @MainActor in completion(false) }
                return
            }
            self.recording = Recording(url: url, started: started, completion: completion)
            output.startRecording(to: url, recordingDelegate: self)
        }
    }

    func stop(_ url: URL) {
        queue.async {
            guard self.recording?.url == url else { return }
            // Stopping the session here too would cut the movie off before it's finalized;
            // didFinishRecordingTo stops it once the file is written.
            self.output?.stopRecording()
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]
    ) {
        queue.async {
            guard let recording = self.recording, recording.url == fileURL else { return }
            Task { @MainActor in recording.started() }
        }
    }

    func fileOutput(
        _ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection], error: (any Error)?
    ) {
        let successful =
            error == nil
            || (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        if !successful, let error {
            lipSampleLog.error("Could not record lip sample: \(error.localizedDescription, privacy: .private)")
        }
        queue.async {
            guard let recording = self.recording, recording.url == outputFileURL else { return }
            self.session?.stopRunning()
            self.recording = nil
            Task { @MainActor in recording.completion(successful) }
        }
    }

    private func prepare() -> Bool {
        if session != nil { return true }

        let cameras = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified
        ).devices
        guard let camera = cameras.first(where: { $0.position == .front }) ?? cameras.first else {
            lipSampleLog.debug("No built-in camera for lip samples")
            return false
        }
        do {
            let session = AVCaptureSession()
            let input = try AVCaptureDeviceInput(device: camera)
            let output = AVCaptureMovieFileOutput()
            guard session.canAddInput(input) else { return false }
            session.addInput(input)
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
            let presets: [AVCaptureSession.Preset] = [.hd1280x720, .high, .vga640x480, .medium, .low]
            guard
                let preset =
                    presets
                    .first(where: session.canSetSessionPreset)
            else { return false }
            session.sessionPreset = preset

            try camera.lockForConfiguration()
            defer { camera.unlockForConfiguration() }
            guard
                let frameRates = camera.activeFormat.videoSupportedFrameRateRanges
                    .filter({ $0.minFrameRate <= 30 }).max(by: { $0.maxFrameRate < $1.maxFrameRate })
            else { return false }
            camera.activeVideoMinFrameDuration =
                frameRates.maxFrameRate >= 30
                ? CMTime(value: 1, timescale: 30) : frameRates.minFrameDuration

            self.session = session
            self.output = output
            return true
        } catch {
            lipSampleLog.error(
                "Could not configure lip sample camera: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }
}
