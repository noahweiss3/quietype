import Foundation

/// Turns 16 kHz mono audio into text.
public protocol SpeechTranscriber: Sendable {
    func transcribe(_ samples: [Float]) async throws -> String
}

/// Transcribes a recording in pieces while it is still being made.
///
/// Audio is fed in as it arrives. Whenever the speaker pauses after a long enough stretch, that
/// stretch is transcribed in the background. `finish()` only has to transcribe what came after the
/// last pause, plus any earlier stretch still queued if transcription has fallen behind, so while
/// transcription keeps up, release-to-text time doesn't grow with the length of the recording.
///
/// Audio already handed to the transcriber is dropped from the buffer; a stretch waiting in the
/// queue keeps its audio until it has been transcribed.
public actor LiveTranscription {
    public struct Segment: Equatable, Sendable {
        public var index: Int
        public var text: String

        public init(index: Int, text: String) {
            self.index = index
            self.text = text
        }
    }

    public struct Result: Sendable {
        public var text: String
        public var audioSeconds: Double
        /// Time from `finish()` to the full transcript.
        public var finishSeconds: Double
        public var segments: Int
    }

    private let transcriber: SpeechTranscriber
    private var segmenter: SpeechSegmenter
    private let onSegment: (@Sendable (Segment) -> Void)?
    /// Samples from `bufferStart` on; everything before has been handed to the transcriber.
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var texts: [Int: String] = [:]
    private var tail: Task<Void, Error>?
    /// Segments not yet finished, so `cancel()` can reach them.
    private var pending: [Int: Task<Void, Error>] = [:]
    private var segmentCount = 0
    private var failure: Error?
    private var cancelled = false

    public init(
        transcriber: SpeechTranscriber,
        segmenter: SpeechSegmenter = SpeechSegmenter(),
        onSegment: (@Sendable (Segment) -> Void)? = nil
    ) {
        self.transcriber = transcriber
        self.segmenter = segmenter
        self.onSegment = onSegment
    }

    private var received: Int { bufferStart + buffer.count }

    /// Audio held in memory, for tests: the stretch still being spoken.
    var bufferedSamples: Int { buffer.count }

    public func append(_ chunk: [Float]) {
        guard !cancelled else { return }
        buffer += chunk
        for range in segmenter.append(chunk) { enqueue(range, isFinal: false) }
    }

    /// Throws `CancellationError` after `cancel()`.
    public func finish() async throws -> Result {
        let started = Date()
        if !cancelled, segmenter.openSegmentStart < received {
            enqueue(segmenter.openSegmentStart..<received, isFinal: true)
        }
        try await tail?.value
        if cancelled { throw CancellationError() }
        if let failure { throw failure }
        let text = Self.joinSegments((0..<segmentCount).compactMap { texts[$0] })
        return Result(
            text: text,
            audioSeconds: Double(received) / Double(segmenter.sampleRate),
            finishSeconds: Date().timeIntervalSince(started),
            segments: segmentCount
        )
    }

    /// Abandons the recording: queued segments never start, the one being transcribed is
    /// cancelled (if the transcriber checks for cancellation), and buffered audio is released.
    /// Later `append` calls are ignored.
    public func cancel() {
        cancelled = true
        for task in pending.values { task.cancel() }
        pending = [:]
        buffer = []
    }

    /// Segments run one at a time, in order, so the model is never asked for two at once.
    private func enqueue(_ range: Range<Int>, isFinal: Bool = false) {
        let index = segmentCount
        segmentCount += 1
        let audio = take(range)
        let previous = tail
        let task = Task {
            defer { self.pending[index] = nil }
            try await previous?.value
            guard !self.cancelled, SpeechSegmenter.containsSpeech(audio) else { return }
            do {
                let text = try await self.transcriber.transcribe(audio)
                self.store(text, at: index, isFinal: isFinal)
            } catch {
                if !self.cancelled { self.fail(error) }
            }
        }
        pending[index] = task
        tail = task
    }

    /// Copies `range` (absolute sample positions) out of the buffer and drops everything before
    /// its end.
    private func take(_ range: Range<Int>) -> [Float] {
        let lower = max(0, range.lowerBound - bufferStart)
        let upper = min(buffer.count, range.upperBound - bufferStart)
        guard lower < upper else { return [] }
        let audio = Array(buffer[lower..<upper])
        buffer.removeFirst(upper)
        bufferStart += upper
        return audio
    }

    private func store(_ text: String, at index: Int, isFinal: Bool) {
        texts[index] = text
        if !cancelled, !isFinal, !text.isEmpty {
            onSegment?(Segment(index: index, text: text))
        }
    }
    private func fail(_ error: Error) { failure = failure ?? error }

    private static let trailingAbbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "st.", "jr.", "sr.",
        "vs.", "etc.", "inc.", "ltd.", "co.",
        "a.m.", "p.m.", "e.g.", "i.e.", "u.s.",
    ]

    private static let leadingFillers: Set<String> = [
        "um", "umm", "ummm", "uh", "uhh", "uhhh", "uhm", "erm", "er", "hmm", "hm", "mm",
    ]

    /// Joins independently punctuated ASR segments into a single transcript, stripping a stray
    /// trailing period when the next segment continues the same sentence.
    public static func joinSegments(_ segments: [String]) -> String {
        let nonEmpty =
            segments
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard var joined = nonEmpty.first else { return "" }

        for next in nonEmpty.dropFirst() {
            if endsWithStrayPeriod(joined), startsWithContinuation(next) {
                joined.removeLast()
            }
            joined.append(" ")
            joined.append(next)
        }
        return joined
    }

    private static func endsWithStrayPeriod(_ segment: String) -> Bool {
        guard segment.hasSuffix("."), !segment.hasSuffix("..") else { return false }
        guard let lastToken = segment.split(whereSeparator: \.isWhitespace).last else { return false }
        let core = lastToken.drop(while: { !$0.isLetter && !$0.isNumber })
        guard core.count > 1, core.last == "." else { return false }

        let lower = core.lowercased()
        if trailingAbbreviations.contains(lower) { return false }
        if lower.hasSuffix("a.m.") || lower.hasSuffix("p.m.") {
            let prefix = lower.dropLast(4)
            if !prefix.isEmpty, prefix.allSatisfy(\.isNumber) { return false }
        }

        let stem = core.dropLast()
        if let lastChar = stem.last, lastChar.isUppercase {
            if stem.count == 1 || stem.dropLast().last == "." { return false }
        }
        return true
    }

    private static func startsWithContinuation(_ segment: String) -> Bool {
        for token in segment.split(whereSeparator: \.isWhitespace) {
            var candidate = token
            if candidate.last == "," || candidate.last == "." {
                candidate = candidate.dropLast()
            }
            if leadingFillers.contains(candidate.lowercased()) {
                continue
            }
            return token.first?.isLowercase == true
        }
        return false
    }
}
