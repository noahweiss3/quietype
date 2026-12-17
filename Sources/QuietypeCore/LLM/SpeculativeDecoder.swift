/// The few operations greedy decoding needs from a language model.
public protocol GreedyLanguageModel {
    associatedtype Token: Equatable

    /// Appends `tokens` to the sequence at `position` and returns, for each of them,
    /// the model's most likely next token.
    mutating func evaluate(_ tokens: [Token], at position: Int) throws -> [Token]

    /// Forgets everything from `position` on (rejected draft tokens).
    mutating func truncate(from position: Int) throws

    func isEndOfGeneration(_ token: Token) -> Bool
}

/// Why generation ended. Only `.endOfGeneration` means the model finished its answer; stopping
/// at the token limit means the answer was cut off, and `.cancelled` means generation was stopped
/// early via `isCancelled`.
public enum GenerationStop: Equatable, Sendable {
    case endOfGeneration
    case tokenLimit
    case cancelled
}

public struct DecodeStats: Equatable, Sendable {
    public var forwardPasses = 0
    public var draftedTokens = 0
    public var acceptedTokens = 0
    public var verifiedPrefixTokens = 0
    public var stop = GenerationStop.endOfGeneration

    public init() {}
}

public enum SpeculativeDecoder {
    /// Greedy generation, optionally speeding it up with verified-prefix batching and prompt-lookup
    /// drafts.
    ///
    /// When `verifiedPrefix` matches the model's output, tokens are verified in larger chunks
    /// (ramping up to `prefixChunkSize`) even when prompt-lookup speculation is disabled. If the
    /// output diverges mid-prefix and later rejoins with an exact 4-token match ahead of the
    /// cursor, verification re-syncs into the remaining prefix.
    ///
    /// Outside verified-prefix mode, prompt-lookup draft length adapts as it goes: it grows while
    /// drafts are fully accepted (copying a long stretch of the input) and shrinks when fewer than
    /// half the drafted tokens are kept (the model is rewriting), so a list or a correction doesn't
    /// pay for long drafts that keep getting thrown away.
    ///
    /// - Parameters:
    ///   - next: the model's prediction after the prompt (already evaluated up to `position`).
    ///   - source: tokens to draft from, usually the dictation.
    ///   - verifiedPrefix: high-confidence tokens expected at the start of the answer (e.g. a
    ///     previous partial cleanup), verified in large chunks before falling back to `drafter`.
    ///   - prefixChunkSize: maximum chunk size used while aligned with `verifiedPrefix`.
    ///   - isCancelled: checked before each decode step; returning `true` stops immediately and
    ///     returns the already-accepted tokens with `stats.stop == .cancelled`.
    /// - Returns: generated tokens, without the end-of-generation token; `stats.stop` says whether
    ///   the model ended its answer, ran into `maxTokens`, or was cancelled.
    public static func generate<Model: GreedyLanguageModel>(
        model: inout Model,
        next first: Model.Token,
        position start: Int,
        source: [Model.Token],
        verifiedPrefix: [Model.Token] = [],
        prefixChunkSize: Int = 32,
        maxTokens: Int,
        speculative: Bool = true,
        drafter initial: PromptLookupDrafter = PromptLookupDrafter(),
        isCancelled: () -> Bool = { false }
    ) throws -> (tokens: [Model.Token], stats: DecodeStats) {
        var drafter = initial
        var stats = DecodeStats()
        var output: [Model.Token] = []
        var next = first
        var position = start
        let longest = max(1, drafter.maxDraft)
        var draftLimit = min(4, longest)

        let maxPrefixChunk = max(1, prefixChunkSize)
        let initialPrefixChunk = min(maxPrefixChunk, 32)
        var alignedAt: Int? = (!verifiedPrefix.isEmpty && verifiedPrefix[0] == first) ? 0 : nil
        var prefixFloor = 0
        var prefixChunk = initialPrefixChunk

        while output.count < maxTokens, !model.isEndOfGeneration(next) {
            if isCancelled() {
                stats.stop = .cancelled
                return (output, stats)
            }

            if alignedAt == nil, !verifiedPrefix.isEmpty,
                verifiedPrefix.count - prefixFloor >= 8, output.count >= 3
            {
                if let matchEnd = findResync(
                    in: verifiedPrefix, from: prefixFloor, output: output, next: next
                ) {
                    alignedAt = matchEnd
                    prefixFloor = matchEnd
                    prefixChunk = initialPrefixChunk
                }
            }

            output.append(next)

            // At the limit this still evaluates the last token, without a draft: one more pass
            // tells an answer that ends exactly at `maxTokens` from one that was cut off.
            let draft: [Model.Token]
            let verifiedIndex: Int?
            if let idx = alignedAt, idx + 1 < verifiedPrefix.count {
                verifiedIndex = idx
                if output.count < maxTokens {
                    let count = min(
                        verifiedPrefix.count - (idx + 1),
                        min(prefixChunk, maxTokens - output.count)
                    )
                    draft = Array(verifiedPrefix[(idx + 1)..<(idx + 1 + count)])
                } else {
                    draft = []
                }
            } else {
                if let idx = alignedAt {
                    alignedAt = nil
                    prefixFloor = max(prefixFloor, idx + 1)
                    prefixChunk = initialPrefixChunk
                }
                verifiedIndex = nil
                if speculative, output.count < maxTokens {
                    let candidate = drafter.draft(generated: output, source: source)
                    draft = Array(candidate.prefix(min(draftLimit, maxTokens - output.count)))
                } else {
                    draft = []
                }
            }

            let predictions = try model.evaluate([next] + draft, at: position)
            stats.forwardPasses += 1
            stats.draftedTokens += draft.count

            // predictions[i] is what the model wants after token i of the batch. Keep drafted
            // tokens while they match what the model would have produced on its own.
            var accepted = 0
            var prediction = predictions[0]
            while accepted < draft.count, prediction == draft[accepted],
                !model.isEndOfGeneration(prediction)
            {
                output.append(prediction)
                accepted += 1
                prediction = predictions[accepted]
            }
            stats.acceptedTokens += accepted
            position += 1 + accepted
            if accepted < draft.count { try model.truncate(from: position) }
            next = prediction

            if let idx = verifiedIndex {
                stats.verifiedPrefixTokens += accepted
                let nextIdx = idx + 1 + accepted
                if accepted == draft.count, nextIdx < verifiedPrefix.count,
                    !model.isEndOfGeneration(next), next == verifiedPrefix[nextIdx]
                {
                    alignedAt = nextIdx
                    prefixFloor = nextIdx
                    prefixChunk = doubled(prefixChunk, cap: maxPrefixChunk)
                } else {
                    alignedAt = nil
                    prefixFloor = max(prefixFloor, nextIdx)
                    prefixChunk = initialPrefixChunk
                }
            } else {
                drafter.accept(accepted)
                if !draft.isEmpty {
                    if accepted == draft.count, draft.count == draftLimit {
                        draftLimit = doubled(draftLimit, cap: longest)
                    } else if accepted == 0 || accepted < draft.count / 2 {
                        draftLimit = min(longest, max(2, accepted + 1))
                    }
                }
            }
        }
        stats.stop = model.isEndOfGeneration(next) ? .endOfGeneration : .tokenLimit
        return (output, stats)
    }

    /// Looks for an exact 4-token match (`output.suffix(3) + [next]`) at or after `floor`,
    /// returning the index in `prefix` corresponding to `next`.
    private static func findResync<Token: Equatable>(
        in prefix: [Token], from floor: Int, output: [Token], next: Token
    ) -> Int? {
        let count = output.count
        let t0 = output[count - 3]
        let t1 = output[count - 2]
        let t2 = output[count - 1]
        var s = floor
        while s + 3 < prefix.count {
            if prefix[s] == t0, prefix[s + 1] == t1, prefix[s + 2] == t2, prefix[s + 3] == next {
                return s + 3
            }
            s += 1
        }
        return nil
    }

    private static func doubled(_ value: Int, cap: Int) -> Int {
        value <= cap / 2 ? value * 2 : cap
    }
}
