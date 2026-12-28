import Foundation

/// Outcome of a speculative background cleanup pass while the speaker is still talking.
public struct WarmCleanResult: Equatable, Sendable {
    public var text: String
    /// True only when the model reached end-of-generation (eligible for exact-match reuse).
    public var completed: Bool

    public init(text: String, completed: Bool) {
        self.text = text
        self.completed = completed
    }
}

/// Optional streaming extension of `TextCleaner` that overlaps KV prefill and speculative cleanup
/// with live speech, then finishes quickly when the speaker stops.
public protocol StreamingTextCleaner: TextCleaner {
    func warmPrefill(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool, sessionID: UUID
    ) async throws
    func warmClean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimTail: String?
    ) async throws -> WarmCleanResult
    func warmClean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> WarmCleanResult
    func cleanFinal(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?
    ) async throws -> String
    func cleanFinal(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> String
    func preempt(sessionID: UUID)
}

extension StreamingTextCleaner {
    public func warmClean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> WarmCleanResult {
        try await warmClean(
            dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
            sessionID: sessionID, verbatimTail: verbatimTail
        )
    }

    public func cleanFinal(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> String {
        try await cleanFinal(
            dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
            sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail
        )
    }

    public func warmPrefill(
        _ dictation: String, style: WritingStyle, vocabulary: [String], sessionID: UUID
    ) async throws {
        try await warmPrefill(
            dictation, style: style, vocabulary: vocabulary, removeFillers: true, sessionID: sessionID
        )
    }

    public func warmClean(
        _ dictation: String, style: WritingStyle, vocabulary: [String],
        sessionID: UUID, verbatimTail: String?
    ) async throws -> WarmCleanResult {
        try await warmClean(
            dictation, style: style, vocabulary: vocabulary, removeFillers: true,
            sessionID: sessionID, verbatimTail: verbatimTail
        )
    }

    public func cleanFinal(
        _ dictation: String, style: WritingStyle, vocabulary: [String],
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?
    ) async throws -> String {
        try await cleanFinal(
            dictation, style: style, vocabulary: vocabulary, removeFillers: true,
            sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail
        )
    }
}

/// Coordinates live transcription segments with speculative LLM prefill and cleanup so key release
/// only has to finish the final stretch of speech.
public actor LiveDictationSession {
    public let id: UUID

    private struct WarmKey: Equatable {
        var rulesText: String
        var style: WritingStyle
        var vocabulary: [String]
        var removeFillers: Bool
        var hints: [DictionaryHint]
    }

    private struct CompletedWarm {
        var key: WarmKey
        var output: String
    }

    private let cleaner: TextCleaner?
    private let context: DictationContext
    private let warmCleanMinNewWords: Int
    private let onNeedsLLM: (@Sendable () -> Void)?
    private let queue: SegmentQueue
    private let consumer: ConsumerHandle

    private var segments: [String] = []
    private var lastCueFreePrefix: String?
    private var lastPrefilled: WarmKey?
    private var lastCompleted: CompletedWarm?
    private var didWarmClean = false
    private var didNotifyNeedsLLM = false
    private var lastWarmCleanWordCount = 0
    private var finished = false
    private var cancelled = false

    public init(
        id: UUID = UUID(),
        cleaner: TextCleaner?,
        context: DictationContext,
        warmCleanMinNewWords: Int = 25,
        onNeedsLLM: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.cleaner = cleaner
        self.context = context
        self.warmCleanMinNewWords = max(0, warmCleanMinNewWords)
        self.onNeedsLLM = onNeedsLLM
        let queue = SegmentQueue()
        let consumer = ConsumerHandle()
        self.queue = queue
        self.consumer = consumer

        if context.mode != .rulesOnly, cleaner is StreamingTextCleaner || onNeedsLLM != nil {
            let task = Task { [weak self] in
                defer { queue.markConsumerStopped() }
                for await _ in queue.signals {
                    guard let self, !Task.isCancelled else { break }
                    let (batch, throughSeq) = queue.drain()
                    guard !batch.isEmpty else { continue }
                    await self.processBatch(batch, throughSeq: throughSeq)
                }
            }
            consumer.set(task)
        } else {
            queue.finish()
        }
    }

    deinit {
        queue.finish()
        consumer.cancel()
    }

    /// Feeds a completed live-transcription segment into the background warm-up queue in strict
    /// FIFO order. Safe to call directly from `LiveTranscription`'s `onSegment` callback.
    public nonisolated func enqueue(_ segment: LiveTranscription.Segment) {
        queue.push(segment)
    }

    /// Waits until all segments enqueued before this call have finished processing through the
    /// background consumer loop.
    public func waitUntilIdle() async {
        await queue.waitUntilIdle()
    }

    /// Produces the final cleaned dictation once transcription finishes, reusing any matching warm
    /// cleanup or preempting in-flight speculative work so the final pass starts immediately.
    public func finish(finalRaw: String, context finalContext: DictationContext? = nil) async -> ProcessedDictation {
        finished = true
        queue.finish()

        let ctx = finalContext ?? context
        let started = Date()
        let rules = Rules.apply(finalRaw, removeFillers: ctx.removeFillers)
        let rulesSeconds = Date().timeIntervalSince(started)

        let hints = ctx.mode == .rulesOnly ? [] : DictionaryHints.find(in: rules.text, terms: ctx.dictionary.terms)
        let wantsLLM = DictationProcessor.shouldClean(rules, mode: ctx.mode, hints: hints)
        guard wantsLLM, let cleaner, !rules.text.isEmpty else {
            consumer.cancel()
            (cleaner as? StreamingTextCleaner)?.preempt(sessionID: id)
            return DictationProcessor.postProcess(
                raw: finalRaw, rulesText: rules.text, rulesSeconds: rulesSeconds, cleanedText: nil,
                path: .rules, note: nil, llmSeconds: nil, context: ctx
            )
        }

        let llmStarted = Date()
        let vocabulary = DictationProcessor.cleanupVocabulary(for: rules.text, context: ctx)
        let targetKey = WarmKey(
            rulesText: rules.text, style: ctx.style, vocabulary: vocabulary, removeFillers: ctx.removeFillers,
            hints: hints
        )
        var cleanedText: String?
        var path = ProcessedDictation.Path.rules
        var note: String?

        do {
            let output: String
            if let streaming = cleaner as? StreamingTextCleaner {
                if let completed = lastCompleted, completed.key == targetKey {
                    consumer.cancel()
                    streaming.preempt(sessionID: id)
                    output = completed.output
                } else {
                    streaming.preempt(sessionID: id)
                    await consumer.get()?.value
                    if let completed = lastCompleted, completed.key == targetKey {
                        output = completed.output
                    } else {
                        let hasListCue = rules.cues.contains(.list)
                        let verbatimPrefix = computeVerbatimPrefix(for: rules.text, hasListCue: hasListCue)
                        let verbatimTail = computeVerbatimTail(
                            for: rules.text, hasListCue: hasListCue, removeFillers: ctx.removeFillers
                        )
                        output = try await streaming.cleanFinal(
                            rules.text, style: ctx.style, vocabulary: vocabulary, removeFillers: ctx.removeFillers,
                            sessionID: id, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail, hints: hints
                        )
                    }
                }
            } else {
                output = try await cleaner.clean(
                    rules.text, style: ctx.style, vocabulary: vocabulary, removeFillers: ctx.removeFillers, hints: hints
                )
            }

            switch OutputGuard.check(input: rules.text, output: output, cues: rules.cues) {
            case let .accepted(cleaned):
                cleanedText = cleaned
                path = .llm
            case let .rejected(reason):
                path = .llmRejected
                note = "\(reason): \(output.prefix(200))"
            }
        } catch {
            path = .llmRejected
            note = "cleanup failed: \(error)"
        }

        let llmSeconds = Date().timeIntervalSince(llmStarted)
        return DictationProcessor.postProcess(
            raw: finalRaw, rulesText: rules.text, rulesSeconds: rulesSeconds, cleanedText: cleanedText,
            path: path, note: note, llmSeconds: llmSeconds, context: ctx
        )
    }

    /// Abandons the session and preempts any in-flight speculative work.
    public func cancel() {
        cancelled = true
        queue.finish()
        consumer.cancel()
        (cleaner as? StreamingTextCleaner)?.preempt(sessionID: id)
    }

    // MARK: - Background consumer

    private func processBatch(_ batch: [LiveTranscription.Segment], throughSeq: UInt64) async {
        defer { queue.markProcessed(through: throughSeq) }
        guard !finished, !cancelled else { return }
        for segment in batch {
            let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                segments.append(trimmed)
            }
        }
        guard !segments.isEmpty else { return }
        guard context.mode != .rulesOnly else { return }
        let streaming = cleaner as? StreamingTextCleaner
        guard streaming != nil || onNeedsLLM != nil else { return }

        let accumulatedRaw = LiveTranscription.joinSegments(segments)
        let rules = Rules.apply(accumulatedRaw, removeFillers: context.removeFillers)
        guard !rules.text.isEmpty else {
            lastCompleted = nil
            didWarmClean = false
            lastWarmCleanWordCount = 0
            lastCueFreePrefix = nil
            lastPrefilled = nil
            return
        }

        let vocabulary = DictationProcessor.cleanupVocabulary(for: rules.text, context: context)
        let hints = DictionaryHints.find(in: rules.text, terms: context.dictionary.terms)
        let key = WarmKey(
            rulesText: rules.text, style: context.style, vocabulary: vocabulary, removeFillers: context.removeFillers,
            hints: hints
        )

        if !DictationProcessor.shouldClean(rules, mode: context.mode, hints: hints) {
            // Drop stale warm state if a rule such as "start over" discarded the reason for cleanup.
            lastCompleted = nil
            didWarmClean = false
            lastWarmCleanWordCount = 0
            lastCueFreePrefix = rules.text
            if let streaming { await runWarmPrefill(streaming, key: key) }
            return
        }

        if !didNotifyNeedsLLM {
            didNotifyNeedsLLM = true
            onNeedsLLM?()
        }
        guard let streaming else { return }

        if let completed = lastCompleted, completed.key == key { return }

        let wordCount = rules.text.split(whereSeparator: \.isWhitespace).count
        let minDelta =
            warmCleanMinNewWords > 0 && wordCount >= 100
            ? max(warmCleanMinNewWords, 40)
            : warmCleanMinNewWords
        let shouldWarmClean =
            !didWarmClean
            || wordCount - lastWarmCleanWordCount >= minDelta
            || wordCount < lastWarmCleanWordCount

        guard shouldWarmClean else {
            await runWarmPrefill(streaming, key: key)
            return
        }

        let verbatimTail = computeVerbatimTail(
            for: rules.text, hasListCue: rules.cues.contains(.list), removeFillers: context.removeFillers
        )
        didWarmClean = true
        lastCueFreePrefix = nil
        lastPrefilled = nil

        do {
            let result = try await streaming.warmClean(
                rules.text, style: context.style, vocabulary: vocabulary, removeFillers: context.removeFillers,
                sessionID: id, verbatimTail: verbatimTail, hints: hints
            )
            lastWarmCleanWordCount = wordCount
            if result.completed {
                lastCompleted = CompletedWarm(key: key, output: result.text)
            }
        } catch {
            // Speculative cleanup is best-effort; `finish()` will run `cleanFinal()`.
        }
    }

    private func runWarmPrefill(_ streaming: StreamingTextCleaner, key: WarmKey) async {
        guard lastPrefilled != key else { return }
        do {
            try await streaming.warmPrefill(
                key.rulesText, style: key.style, vocabulary: key.vocabulary, removeFillers: key.removeFillers,
                sessionID: id
            )
            lastPrefilled = key
        } catch {
            // Warm prefill is best-effort; `finish()` will still run cleanly.
        }
    }

    private func computeVerbatimPrefix(for rulesText: String, hasListCue: Bool) -> String? {
        guard !hasListCue, lastCompleted == nil, !didWarmClean, let prefix = lastCueFreePrefix, !prefix.isEmpty else {
            return nil
        }
        guard rulesText.hasPrefix(prefix + " ") else { return nil }
        return prefix
    }

    private func computeVerbatimTail(for rulesText: String, hasListCue: Bool, removeFillers: Bool) -> String? {
        guard !hasListCue, let completed = lastCompleted else { return nil }
        let prefix = completed.key.rulesText + " "
        guard rulesText.hasPrefix(prefix) else { return nil }
        let tail = String(rulesText.dropFirst(prefix.count))
        guard !tail.isEmpty, !Rules.apply(tail, removeFillers: removeFillers).needsLLM else { return nil }
        return tail
    }
}

/// Thread-safe FIFO buffer that wakes a single consumer via an `AsyncStream` signal and drains all
/// buffered segments at once so slow speculative passes never fall behind.
private final class SegmentQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [LiveTranscription.Segment] = []
    private var enqueuedSeq: UInt64 = 0
    private var processedSeq: UInt64 = 0
    private var finished = false
    private var stopped = false
    private var idleWaiters: [(target: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
    private let continuation: AsyncStream<Void>.Continuation
    let signals: AsyncStream<Void>

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.signals = stream
        self.continuation = continuation
    }

    func push(_ segment: LiveTranscription.Segment) {
        lock.lock()
        let shouldSignal = !finished && !stopped
        if shouldSignal {
            enqueuedSeq += 1
            buffer.append(segment)
        }
        lock.unlock()
        if shouldSignal { continuation.yield(()) }
    }

    func drain() -> (segments: [LiveTranscription.Segment], throughSeq: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return ([], processedSeq) }
        let batch = buffer
        let seq = enqueuedSeq
        buffer.removeAll(keepingCapacity: true)
        return (batch, seq)
    }

    func markProcessed(through seq: UInt64) {
        let toResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        if seq > processedSeq { processedSeq = seq }
        toResume = takeReadyWaitersLocked()
        lock.unlock()
        for waiter in toResume { waiter.resume() }
    }

    func finish() {
        let shouldFinish: Bool
        let toResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        shouldFinish = !finished
        finished = true
        buffer.removeAll()
        toResume = takeAllWaitersLocked()
        lock.unlock()
        if shouldFinish { continuation.finish() }
        for waiter in toResume { waiter.resume() }
    }

    func markConsumerStopped() {
        let toResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        stopped = true
        toResume = takeAllWaitersLocked()
        lock.unlock()
        for waiter in toResume { waiter.resume() }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            enqueueIdleWaiter(continuation)
        }
    }

    private func enqueueIdleWaiter(_ continuation: CheckedContinuation<Void, Never>) {
        var resumeNow = false
        lock.lock()
        let target = enqueuedSeq
        if finished || stopped || processedSeq >= target {
            resumeNow = true
        } else {
            idleWaiters.append((target: target, continuation: continuation))
        }
        lock.unlock()
        if resumeNow { continuation.resume() }
    }

    private func takeReadyWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        var remaining: [(target: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in idleWaiters {
            if waiter.target <= processedSeq {
                ready.append(waiter.continuation)
            } else {
                remaining.append(waiter)
            }
        }
        idleWaiters = remaining
        return ready
    }

    private func takeAllWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        let all = idleWaiters.map(\.continuation)
        idleWaiters.removeAll()
        return all
    }
}

/// Lock-protected reference to the background consumer task so `init` and `deinit` can manage it
/// without violating Swift 6 actor initialization isolation.
private final class ConsumerHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        lock.lock()
        let shouldCancel = cancelled
        self.task = task
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func get() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return task
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}
