import QuietypeCore
import SwiftUI

/// The lip-reading session window's state: sentences from the user's past dictations, each
/// mouthed silently in a take the camera records and saves as a `"silent-labeled"` sample.
@MainActor
final class LipSampleSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        /// Waiting for the camera, and for camera access the first time.
        case starting
        case recording(since: Date)
        case saving
    }

    enum Outcome {
        case saved
        case skipped
    }

    /// Why the last take didn't save, shown in place of the tip.
    enum Notice: Equatable {
        case tooShort
        case timedOut
        case cameraFailed
        case noCameraAccess
        case busy
    }

    static let roundSize = 20
    /// Longer than any sentence takes to mouth; a take still going is someone who walked away.
    static let longestTake: Duration = .seconds(30)

    @Published private(set) var prompts: [LipSamplePrompt]
    /// One per sentence done this round, in order.
    @Published private(set) var outcomes: [Outcome] = []
    @Published private(set) var phase = Phase.idle
    @Published private(set) var notice: Notice?
    /// Whether the history has sentences left for another round, once this one is done.
    @Published private(set) var hasMore = false

    private let recorder: LipSampleRecorder
    private let history: @MainActor () -> [HistoryEntry]
    /// Sentences shown in earlier rounds, so another round doesn't repeat them.
    private var used: Set<String> = []
    /// Counts takes, so callbacks from one that was abandoned are ignored.
    private var takeNumber = 0

    init(recorder: LipSampleRecorder, history: @escaping @MainActor () -> [HistoryEntry]) {
        self.recorder = recorder
        self.history = history
        prompts = LipSamplePrompts.pick(from: history(), count: Self.roundSize)
    }

    var current: LipSamplePrompt? { outcomes.count < prompts.count ? prompts[outcomes.count] : nil }
    var saved: Int { outcomes.count(where: { $0 == .saved }) }
    var skipped: Int { outcomes.count(where: { $0 == .skipped }) }

    /// Space: starts a take, or stops it and saves it. Stopping before the camera is ready drops it.
    func toggleRecording() {
        switch phase {
        case .idle: startTake()
        case .starting: abandonTake()
        case .recording: finishTake()
        case .saving: break
        }
    }

    /// Moves on without saving, dropping a take in progress.
    func skip() {
        guard current != nil, phase != .saving else { return }
        if phase != .idle { abandonTake() }
        notice = nil
        advance(.skipped)
    }

    func nextRound() {
        used.formUnion(prompts.map(\.text))
        let next = LipSamplePrompts.pick(from: history(), count: Self.roundSize, excluding: used)
        guard !next.isEmpty else { return }
        withAnimation(.easeInOut(duration: 0.28)) {
            prompts = next
            outcomes = []
            notice = nil
        }
    }

    /// The window closed: turn the camera off and drop a take in progress. A take already saving
    /// still saves.
    func end() {
        takeNumber += 1
        recorder.cancelLabeled()
        if phase != .saving { phase = .idle }
    }

    private func startTake() {
        guard current != nil else { return }
        notice = nil
        phase = .starting
        takeNumber += 1
        let take = takeNumber
        let recorder = recorder
        Task { [weak self] in
            let result = await recorder.startLabeled(
                onRecording: { [weak self] in self?.began(take) },
                onFailure: { [weak self] in self?.failed(take) })
            guard let self, take == takeNumber else {
                // Stopped, or the window closed, while macOS asked for camera access.
                if result == .started { recorder.cancelLabeled() }
                return
            }
            switch result {
            case .started: break
            case .busy: stopped(.busy)
            case .noCameraAccess: stopped(.noCameraAccess)
            }
        }
    }

    private func began(_ take: Int) {
        guard take == takeNumber, phase == .starting else { return }
        phase = .recording(since: Date())
        Task { [weak self] in
            try? await Task.sleep(for: Self.longestTake)
            guard let self, take == takeNumber, case .recording = phase else { return }
            abandonTake()
            notice = .timedOut
        }
    }

    private func failed(_ take: Int) {
        guard take == takeNumber else { return }
        stopped(.cameraFailed)
    }

    private func finishTake() {
        guard case .recording = phase, let prompt = current else { return }
        phase = .saving
        let take = takeNumber
        Task {
            let saved = await recorder.finishLabeled(label: prompt.text)
            guard take == takeNumber, phase == .saving else { return }
            phase = .idle
            if saved {
                advance(.saved)
            } else {
                notice = .tooShort
            }
        }
    }

    private func abandonTake() {
        takeNumber += 1
        recorder.cancelLabeled()
        phase = .idle
    }

    private func stopped(_ notice: Notice) {
        phase = .idle
        self.notice = notice
    }

    private func advance(_ outcome: Outcome) {
        if outcomes.count + 1 == prompts.count {
            let shown = used.union(prompts.map(\.text))
            hasMore = !LipSamplePrompts.pick(from: history(), count: 1, excluding: shown).isEmpty
        }
        withAnimation(.easeInOut(duration: 0.28)) { outcomes.append(outcome) }
    }
}
