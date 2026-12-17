import Foundation
import QuietypeCore
import llama
import os

/// The on-device cleanup LLM.
///
/// At load time the fixed part of the prompt (system prompt and examples) is evaluated once and
/// stays in the KV cache. Each dictation reuses any matching prompt token prefix in the KV cache,
/// verifies any provisional cleaned prefix in large batched passes, and generates the tail with
/// calibrated prompt-lookup speculative decoding.
///
/// `@unchecked Sendable` is sound because once `init` returns the llama context and KV cache
/// bookkeeping are only touched on `queue`, a serial queue, and the mutable coordination values
/// shared with callers sit behind `state`'s lock. Everything else is immutable.
public final class LlamaCleaner: StreamingTextCleaner, @unchecked Sendable {
    public struct Stats: Sendable {
        public var promptTokens = 0
        public var reusedPromptTokens = 0
        public var outputTokens = 0
        public var decode = DecodeStats()
        public var prefillSeconds = 0.0
        public var generateSeconds = 0.0
        /// Whether the answer ended on its own, hit the limit, or was preempted.
        public var stop: GenerationStop { decode.stop }
    }

    public let model: CleanupModel
    private let session: LlamaSession
    private let queue = DispatchQueue(label: "quietype.llama", qos: .userInitiated)
    private let prefixLength: Int
    private let suffixTemplate: String

    // Only touched on `queue`.
    private var cachedSuffix: [llama_token] = []
    private var kvHasGeneratedTokens = false
    private var warmSession: (id: UUID, outputTokens: [llama_token])?
    private var lastActivity = ContinuousClock.now

    private struct State {
        var speculative = true
        var lastStats = Stats()
        var preemptedSessions: Set<UUID> = []
        var warmTokens: [UUID: UInt64] = [:]
    }

    /// The app flips `speculative` or calls `preempt` from other threads while a cleanup may be
    /// running, and `lastStats` is written on `queue` but read by callers.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Turn off to compare against plain greedy decoding.
    public var speculative: Bool {
        get { state.withLock { $0.speculative } }
        set { state.withLock { $0.speculative = newValue } }
    }

    public var lastStats: Stats { state.withLock { $0.lastStats } }

    /// Time to evaluate 8 tokens at once divided by the time for 1, measured at load.
    public let batchCostRatio: Double
    /// Time to evaluate 32 tokens at once divided by the time for 1, measured at load.
    public let prefixVerifyCostRatio: Double
    /// Best prompt-lookup draft length chosen from the load-time batch sweep.
    public let calibratedMaxDraft: Int
    /// Estimated speedup of prompt-lookup speculation at `calibratedMaxDraft` under conservative
    /// copy acceptance (p = 0.85).
    public let expectedSpeculativeSpeedup: Double
    /// True when the calibrated draft length yields a meaningful net speedup over batch-1 decode.
    public var speculationPaysOff: Bool { expectedSpeculativeSpeedup > 1.15 }
    /// True when verifying a 32-token high-confidence prefix beats single-token decoding by >= 2x.
    public var prefixVerifyPaysOff: Bool { prefixVerifyCostRatio < 16.0 }

    private struct Calibration {
        var batch8Ratio: Double
        var batch32Ratio: Double
        var maxDraft: Int
        var expectedSpeedup: Double
    }

    private init(model: CleanupModel, session: LlamaSession) throws {
        self.model = model
        self.session = session

        let rendered = try session.applyTemplate(
            CleanupPrompt.prefixMessages + [ChatMessage(role: "user", content: CleanupPrompt.contentMarker)],
            addAssistant: true
        )
        guard let marker = rendered.range(of: CleanupPrompt.contentMarker) else { throw LlamaError.templateFailed }
        suffixTemplate = String(rendered[marker.upperBound...]) + model.assistantPrefill

        let prefix = try session.tokenize(String(rendered[..<marker.lowerBound]), addSpecial: true)
        try session.decode(prefix, at: 0, allLogits: false)
        prefixLength = prefix.count

        let calibration = Self.calibrateBatchCosts(session, at: prefix.count, using: prefix)
        batchCostRatio = calibration.batch8Ratio
        prefixVerifyCostRatio = calibration.batch32Ratio
        calibratedMaxDraft = calibration.maxDraft
        expectedSpeculativeSpeedup = calibration.expectedSpeedup
    }

    /// Sweeps batch sizes at load time (after warming each size so Metal pipeline selection and
    /// output buffers don't bias the measurement) and picks the draft length that maximizes
    /// expected tokens/second under dictation cleanup's high verbatim copy rate.
    private static func calibrateBatchCosts(
        _ session: LlamaSession, at position: Int, using tokens: [llama_token]
    ) -> Calibration {
        let clock = ContinuousClock()

        func seconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
        }

        func measureOnce(_ count: Int) -> Double? {
            guard count <= tokens.count, count <= LlamaSession.maxLogitBatch else { return nil }
            let slice = Array(tokens.suffix(count))
            let started = clock.now
            do {
                try session.decode(slice, at: position, allLogits: true)
                for i in 0..<count { _ = try session.argmax(at: Int32(i)) }
                let elapsed = seconds(clock.now - started)
                try session.removeTokens(from: position)
                return elapsed
            } catch {
                try? session.removeTokens(from: position)
                return nil
            }
        }

        func fastest(_ count: Int, runs: Int = 4) -> Double {
            _ = measureOnce(count) // warm up Metal pipeline & fault pages for this exact batch shape
            _ = measureOnce(count)
            var best = Double.infinity
            for _ in 0..<runs {
                guard let elapsed = measureOnce(count) else { return .infinity }
                best = min(best, elapsed)
            }
            return best
        }

        let single = fastest(1, runs: 5)
        guard single > 0, single.isFinite else {
            return Calibration(batch8Ratio: .infinity, batch32Ratio: .infinity, maxDraft: 4, expectedSpeedup: 0)
        }

        // Conservative per-token verbatim copy probability for dictation cleanup (typically 0.85-0.95).
        let acceptProb = 0.85
        let candidates = [4, 6, 8, 12, 16]
        var ratios: [Int: Double] = [:]
        var bestBatch = 4
        var bestSpeedup = 0.0

        for batchSize in candidates {
            let t = fastest(batchSize)
            let ratio = t.isFinite ? t / single : .infinity
            ratios[batchSize] = ratio
            if ratio > 0, ratio.isFinite {
                let expectedTokens = (1.0 - pow(acceptProb, Double(batchSize))) / (1.0 - acceptProb)
                let speedup = expectedTokens / ratio
                if speedup > bestSpeedup {
                    bestSpeedup = speedup
                    bestBatch = batchSize
                }
            }
        }

        let t32 = fastest(32, runs: 3)
        let batch32Ratio = t32.isFinite ? t32 / single : .infinity
        let batch8Ratio = ratios[8] ?? .infinity
        return Calibration(
            batch8Ratio: batch8Ratio,
            batch32Ratio: batch32Ratio,
            maxDraft: max(2, bestBatch - 1),
            expectedSpeedup: bestSpeedup
        )
    }

    /// Loads the model and caches the prompt prefix. Takes a few seconds; call it off the main thread.
    public static func load(_ model: CleanupModel, path: URL, gpuLayers: Int32? = nil) async throws -> LlamaCleaner {
        let layers = gpuLayers ?? ProcessInfo.processInfo.environment["QUIETYPE_GPU_LAYERS"].flatMap(Int32.init) ?? 999
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    with: Result {
                        try LlamaCleaner(model: model, session: LlamaSession(modelPath: path.path, gpuLayers: layers))
                    })
            }
        }
    }

    /// Touches the model with a 1-token decode on key-down if it has been idle, ramping GPU clocks
    /// and paging mmap'd weights + swapped KV cache back into RAM *while the speaker is talking*
    /// instead of stalling after key release.
    public func warmUp(idleThreshold: Duration = .seconds(10)) {
        queue.async { [weak self] in
            guard let self else { return }
            guard ContinuousClock.now - self.lastActivity >= idleThreshold else { return }
            guard let touch = try? self.session.tokenize(" ", addSpecial: false), let first = touch.first else {
                return
            }
            self.cachedSuffix = []
            self.kvHasGeneratedTokens = false
            try? self.session.removeTokens(from: self.prefixLength)
            _ = try? self.session.decode([first], at: self.prefixLength, allLogits: false)
            try? self.session.removeTokens(from: self.prefixLength)
            self.lastActivity = ContinuousClock.now
        }
    }

    /// A generator for longer jobs (meeting notes) on the same model. It has its own context, so
    /// the cleanup prompt stays cached, and runs on this cleaner's queue, so the two never compute
    /// at once and a dictation waits at most for one notes request.
    public func makeGenerator(contextLength: Int = MeetingNotesPrompt.contextTokens) async throws -> LlamaGenerator {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result {
                        let shared = try LlamaSession(sharingModelOf: self.session, contextLength: contextLength)
                        return LlamaGenerator(
                            session: shared,
                            queue: self.queue,
                            assistantPrefill: self.model.assistantPrefill,
                            speculative: self.speculative && self.speculationPaysOff
                        )
                    })
            }
        }
    }

    // MARK: TextCleaner

    public func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
    ) async throws -> String {
        try await clean(dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, hints: [])
    }

    public func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        hints: [DictionaryHint]
    ) async throws -> String {
        let content = CleanupPrompt.userContent(
            dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, hints: hints
        )
        let result = try await complete(userContent: content)
        // A cut-off answer can still pass the output guard as a long enough prefix, so it fails
        // here instead and the dictation falls back to the rules pass, as meeting notes do.
        guard result.stats.stop == .endOfGeneration else { throw LlamaError.outputTruncated(result.stats.outputTokens) }
        return result.text
    }

    /// Runs one cleanup from a fully built user message. Exposed for tests and benchmarks. Unlike
    /// `clean`, it returns a cut-off answer too; `stats.stop` says whether it was.
    /// `speculative` forces speculation on or off; by default it follows the setting and the
    /// load-time measurement.
    public func complete(
        userContent: String,
        speculative: Bool? = nil,
        verifiedPrefixText: String? = nil
    ) async throws -> (text: String, stats: Stats) {
        let useSpeculative = speculative ?? (self.speculative && speculationPaysOff)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result {
                        let prefixTokens: [llama_token]
                        if let verifiedPrefixText, !verifiedPrefixText.isEmpty, self.prefixVerifyPaysOff {
                            prefixTokens = try self.session.tokenize(verifiedPrefixText, addSpecial: false)
                        } else {
                            prefixTokens = []
                        }
                        let output = try self.run(
                            userContent: userContent,
                            speculative: useSpeculative,
                            verifiedPrefix: prefixTokens,
                            isCancelled: { false }
                        )
                        return (output.text, output.stats)
                    })
            }
        }
    }

    // MARK: StreamingTextCleaner

    public func warmPrefill(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool, sessionID: UUID
    ) async throws {
        let token = beginWarmOperation(for: sessionID)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(
                    with: Result {
                        guard !self.isWarmStale(sessionID: sessionID, token: token) else { return }
                        let openPrefix = CleanupPrompt.userContentPrefix(
                            dictationPrefix: dictation, style: style, vocabulary: vocabulary,
                            removeFillers: removeFillers
                        )
                        let tokens = try self.session.tokenize(openPrefix, addSpecial: false)
                        guard self.prefixLength + tokens.count + 64 < self.session.contextLength else { return }
                        _ = try self.preparePrompt(tokens, needLastLogits: false)
                        self.lastActivity = ContinuousClock.now
                    })
            }
        }
    }

    public func warmClean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimTail: String?
    ) async throws -> WarmCleanResult {
        try await warmClean(
            dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
            sessionID: sessionID, verbatimTail: verbatimTail, hints: []
        )
    }

    public func warmClean(
        _ dictation: String,
        style: WritingStyle,
        vocabulary: [String],
        removeFillers: Bool,
        sessionID: UUID,
        verbatimTail: String?,
        hints: [DictionaryHint]
    ) async throws -> WarmCleanResult {
        let token = beginWarmOperation(for: sessionID)
        let useSpeculative = self.speculative && speculationPaysOff
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result {
                        guard !self.isWarmStale(sessionID: sessionID, token: token) else {
                            return WarmCleanResult(text: "", completed: false)
                        }
                        let content = CleanupPrompt.userContent(
                            dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                            hints: hints
                        )
                        var verifiedPrefix: [llama_token] = []
                        if self.prefixVerifyPaysOff, let prior = self.warmSession, prior.id == sessionID,
                            !prior.outputTokens.isEmpty
                        {
                            verifiedPrefix = prior.outputTokens
                            if let verbatimTail, !verbatimTail.isEmpty {
                                verifiedPrefix += try self.session.tokenize(" " + verbatimTail, addSpecial: false)
                            }
                        }
                        let result = try self.run(
                            userContent: content,
                            speculative: useSpeculative,
                            verifiedPrefix: verifiedPrefix,
                            isCancelled: { self.isWarmStale(sessionID: sessionID, token: token) }
                        )
                        if !result.tokens.isEmpty {
                            self.warmSession = (id: sessionID, outputTokens: result.tokens)
                        }
                        return WarmCleanResult(
                            text: result.text,
                            completed: result.stats.stop == .endOfGeneration
                        )
                    })
            }
        }
    }

    public func cleanFinal(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?
    ) async throws -> String {
        try await cleanFinal(
            dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
            sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail, hints: []
        )
    }

    public func cleanFinal(
        _ dictation: String,
        style: WritingStyle,
        vocabulary: [String],
        removeFillers: Bool,
        sessionID: UUID,
        verbatimPrefix: String?,
        verbatimTail: String?,
        hints: [DictionaryHint]
    ) async throws -> String {
        preempt(sessionID: sessionID)
        let useSpeculative = self.speculative && speculationPaysOff
        let result: (text: String, stats: Stats) = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(
                    with: Result {
                        defer {
                            if self.warmSession?.id == sessionID { self.warmSession = nil }
                            self.clearSessionState(sessionID)
                        }
                        let content = CleanupPrompt.userContent(
                            dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                            hints: hints
                        )
                        var verifiedPrefix: [llama_token] = []
                        if self.prefixVerifyPaysOff {
                            if let prior = self.warmSession, prior.id == sessionID, !prior.outputTokens.isEmpty {
                                verifiedPrefix = prior.outputTokens
                            } else if let verbatimPrefix, !verbatimPrefix.isEmpty {
                                verifiedPrefix = try self.session.tokenize(verbatimPrefix, addSpecial: false)
                            }
                            if !verifiedPrefix.isEmpty, let verbatimTail, !verbatimTail.isEmpty {
                                verifiedPrefix += try self.session.tokenize(" " + verbatimTail, addSpecial: false)
                            }
                        }
                        let output = try self.run(
                            userContent: content,
                            speculative: useSpeculative,
                            verifiedPrefix: verifiedPrefix,
                            isCancelled: { false }
                        )
                        return (output.text, output.stats)
                    })
            }
        }
        guard result.stats.stop == .endOfGeneration else { throw LlamaError.outputTruncated(result.stats.outputTokens) }
        return result.text
    }

    public func preempt(sessionID: UUID) {
        state.withLock {
            $0.preemptedSessions.insert(sessionID)
            $0.warmTokens[sessionID, default: 0] &+= 1
        }
    }

    // MARK: Internals

    private func beginWarmOperation(for sessionID: UUID) -> UInt64 {
        state.withLock {
            if $0.preemptedSessions.contains(sessionID) { return 0 }
            let next = $0.warmTokens[sessionID, default: 0] &+ 1
            $0.warmTokens[sessionID] = next
            return next
        }
    }

    private func isWarmStale(sessionID: UUID, token: UInt64) -> Bool {
        guard token != 0 else { return true }
        return state.withLock {
            $0.preemptedSessions.contains(sessionID) || $0.warmTokens[sessionID] != token
        }
    }

    private func clearSessionState(_ sessionID: UUID) {
        state.withLock {
            $0.preemptedSessions.remove(sessionID)
            $0.warmTokens.removeValue(forKey: sessionID)
        }
    }

    /// Reuses the longest common token prefix already sitting in the KV cache after `prefixLength`,
    /// trims any diverged or previously generated tail, and decodes only the new tokens.
    private func preparePrompt(_ tokens: [llama_token], needLastLogits: Bool) throws -> Int {
        var lcp = 0
        let limit = min(cachedSuffix.count, tokens.count)
        while lcp < limit, cachedSuffix[lcp] == tokens[lcp] { lcp += 1 }
        if needLastLogits, lcp == tokens.count, !tokens.isEmpty {
            // Decode at least the last token so `argmax(at: -1)` always has fresh logits.
            lcp = tokens.count - 1
        }

        if !kvHasGeneratedTokens, lcp == cachedSuffix.count, lcp == tokens.count {
            return lcp
        }

        // Clear bookkeeping before mutating the KV cache so an error leaves us safe to reset.
        cachedSuffix = []
        kvHasGeneratedTokens = false
        do {
            try session.removeTokens(from: prefixLength + lcp)
        } catch {
            lcp = 0
            try session.removeTokens(from: prefixLength)
        }

        if lcp < tokens.count {
            try session.decode(Array(tokens[lcp...]), at: prefixLength + lcp, allLogits: false)
        }
        cachedSuffix = tokens
        return lcp
    }

    private func run(
        userContent: String,
        speculative: Bool,
        verifiedPrefix: [llama_token],
        isCancelled: () -> Bool
    ) throws -> (text: String, tokens: [llama_token], stats: Stats) {
        var stats = Stats()
        let suffix = try session.tokenize(userContent + suffixTemplate, addSpecial: false)
        let maxTokens = CleanupPrompt.maxOutputTokens(forInputTokens: suffix.count)
        stats.promptTokens = suffix.count
        guard prefixLength + suffix.count + maxTokens + 16 < session.contextLength else {
            throw LlamaError.promptTooLong(suffix.count)
        }

        let prefillStart = ContinuousClock.now
        let reused = try preparePrompt(suffix, needLastLogits: true)
        let first = try session.argmax(at: -1)
        stats.reusedPromptTokens = reused
        stats.prefillSeconds = Self.elapsedSeconds(since: prefillStart)

        // Draft only from the dictation body, not the tags or the `Context:`, `Vocabulary:` and `Fillers:` lines.
        let draftBody = Self.dictationBody(from: userContent)
        let draftSource = (try? session.tokenize(draftBody, addSpecial: false)) ?? suffix
        let drafter = PromptLookupDrafter(maxNgram: 4, maxDraft: calibratedMaxDraft)

        let generateStart = ContinuousClock.now
        let (tokens, decodeStats) = try session.generate(
            first: first,
            position: prefixLength + suffix.count,
            source: draftSource,
            verifiedPrefix: verifiedPrefix,
            prefixChunkSize: LlamaSession.maxLogitBatch - 1,
            maxTokens: maxTokens,
            speculative: speculative,
            drafter: drafter,
            isCancelled: isCancelled
        )
        kvHasGeneratedTokens = !tokens.isEmpty || decodeStats.forwardPasses > 0
        lastActivity = ContinuousClock.now

        stats.generateSeconds = Self.elapsedSeconds(since: generateStart)
        stats.outputTokens = tokens.count
        stats.decode = decodeStats
        state.withLock { [stats] in $0.lastStats = stats }
        return (session.detokenize(tokens), tokens, stats)
    }

    /// Extracts the dictation text inside `<dictation>...</dictation>` so prompt-lookup drafting
    /// never proposes template closing tokens at the end of an answer, or words from the
    /// `Context:`, `Vocabulary:` and `Fillers:` lines that come before it.
    private static func dictationBody(from userContent: String) -> String {
        let open = "<dictation>"
        let close = "</dictation>"
        guard let start = userContent.range(of: open)?.upperBound,
            let end = userContent.range(of: close, range: start..<userContent.endIndex)?.lowerBound
        else { return userContent }
        return String(userContent[start..<end])
    }

    private static func elapsedSeconds(since start: ContinuousClock.Instant) -> Double {
        let parts = (ContinuousClock.now - start).components
        return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
    }
}
