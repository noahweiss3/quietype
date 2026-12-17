import XCTest

@testable import QuietypeCore

/// A fake model whose greedy continuation is a fixed script, with KV-cache bookkeeping
/// that fails loudly if the decoder evaluates tokens at the wrong positions.
private struct ScriptedModel: GreedyLanguageModel {
    /// Prompt followed by the text the model "wants" to write, then the end token.
    var script: [Int]
    var cache: [Int]
    var calls = 0
    static let end = -1

    init(prompt: [Int], continuation: [Int]) {
        script = prompt + continuation + [Self.end]
        cache = prompt
    }

    mutating func evaluate(_ tokens: [Int], at position: Int) throws -> [Int] {
        precondition(position == cache.count, "evaluated at \(position), cache has \(cache.count)")
        calls += 1
        cache += tokens
        // Next token after position p is script[p + 1] if everything so far followed the script.
        return tokens.indices.map { i in
            let p = position + i
            return Array(cache[0...p]) == Array(script.prefix(p + 1)) && p + 1 < script.count ? script[p + 1] : Self.end
        }
    }

    mutating func truncate(from position: Int) throws {
        cache.removeLast(cache.count - position)
    }

    func isEndOfGeneration(_ token: Int) -> Bool { token == Self.end }
}

final class SpeculativeDecoderTests: XCTestCase {
    private func run(
        prompt: [Int],
        continuation: [Int],
        speculative: Bool,
        verifiedPrefix: [Int] = [],
        prefixChunkSize: Int = 32,
        maxTokens: Int = 100,
        drafter: PromptLookupDrafter = PromptLookupDrafter(),
        isCancelled: () -> Bool = { false }
    ) throws -> ([Int], DecodeStats) {
        var model = ScriptedModel(prompt: prompt, continuation: continuation)
        // The prompt has been evaluated and its last logits give the first token.
        let first = continuation.first ?? ScriptedModel.end
        model.cache = prompt
        let result = try SpeculativeDecoder.generate(
            model: &model,
            next: first,
            position: prompt.count,
            source: prompt,
            verifiedPrefix: verifiedPrefix,
            prefixChunkSize: prefixChunkSize,
            maxTokens: maxTokens,
            speculative: speculative,
            drafter: drafter,
            isCancelled: isCancelled
        )
        XCTAssertEqual(model.cache, prompt + result.tokens)
        return result
    }

    func testSpeculativeMatchesPlainGreedyAndUsesFewerPasses() throws {
        let dictation = Array(100..<140)
        let prompt = [1, 2, 3] + dictation
        // Output copies the dictation with one word dropped and one changed.
        var continuation = Array(dictation[0..<10]) + Array(dictation[11..<25]) + [999] + Array(dictation[26...])
        continuation += [7]

        let (plain, plainStats) = try run(prompt: prompt, continuation: continuation, speculative: false)
        let (fast, fastStats) = try run(prompt: prompt, continuation: continuation, speculative: true)

        XCTAssertEqual(plain, continuation)
        XCTAssertEqual(fast, continuation)
        XCTAssertEqual(plainStats.forwardPasses, continuation.count)
        XCTAssertLessThan(fastStats.forwardPasses, continuation.count / 3)
        XCTAssertGreaterThan(fastStats.acceptedTokens, continuation.count / 2)
    }

    func testRespectsMaxTokens() throws {
        let prompt = Array(0..<50)
        let (output, _) = try run(prompt: prompt, continuation: Array(10..<50), speculative: true, maxTokens: 7)
        XCTAssertEqual(output, Array(10..<17))
    }

    func testStopsAtEndToken() throws {
        let (output, _) = try run(prompt: [1, 2, 3], continuation: [], speculative: true)
        XCTAssertEqual(output, [])
    }

    func testVerifiedPrefixWithoutSpeculationMatchesGreedyAndCutsForwardPasses() throws {
        let continuation = Array(100..<160)
        let prompt = [1, 2, 3] + continuation

        let (plain, plainStats) = try run(prompt: prompt, continuation: continuation, speculative: false)
        let (fast, fastStats) = try run(
            prompt: prompt,
            continuation: continuation,
            speculative: false,
            verifiedPrefix: continuation
        )

        XCTAssertEqual(fast, plain)
        XCTAssertEqual(fastStats.stop, .endOfGeneration)
        XCTAssertEqual(plainStats.forwardPasses, 60)
        // 32-token chunk, then the remaining 26 tokens: 2 forward passes.
        XCTAssertEqual(fastStats.forwardPasses, 2)
        XCTAssertEqual(fastStats.verifiedPrefixTokens, 58)
        XCTAssertEqual(fastStats.acceptedTokens, 58)
    }

    func testVerifiedPrefixResyncsAfterMidPrefixEditAndDeletion() throws {
        let prefix = Array(100..<155)
        let prompt = [1, 2, 3] + prefix
        let edited = Array(100..<110) + [999] + Array(111..<155)
        let deleted = Array(100..<110) + Array(111..<155)

        for speculative in [false, true] {
            let (plainEdited, _) = try run(prompt: prompt, continuation: edited, speculative: false)
            let (fastEdited, editedStats) = try run(
                prompt: prompt,
                continuation: edited,
                speculative: speculative,
                verifiedPrefix: prefix
            )
            XCTAssertEqual(fastEdited, plainEdited, "speculative: \(speculative)")
            XCTAssertEqual(editedStats.stop, .endOfGeneration)
            XCTAssertGreaterThan(editedStats.verifiedPrefixTokens, 30, "speculative: \(speculative)")
            XCTAssertLessThan(editedStats.forwardPasses, edited.count / 3, "speculative: \(speculative)")

            let (plainDeleted, _) = try run(prompt: prompt, continuation: deleted, speculative: false)
            let (fastDeleted, deletedStats) = try run(
                prompt: prompt,
                continuation: deleted,
                speculative: speculative,
                verifiedPrefix: prefix
            )
            XCTAssertEqual(fastDeleted, plainDeleted, "speculative: \(speculative)")
            XCTAssertEqual(deletedStats.stop, .endOfGeneration)
            XCTAssertGreaterThan(deletedStats.verifiedPrefixTokens, 30, "speculative: \(speculative)")
            XCTAssertLessThan(deletedStats.forwardPasses, deleted.count / 3, "speculative: \(speculative)")
        }
    }

    func testVerifiedPrefixHandlesEarlyMismatchAndTotalRewrite() throws {
        let prefix = Array(100..<140)
        let rewrite = Array(200..<230)
        let prompt = [1, 2, 3] + rewrite

        for speculative in [false, true] {
            let (output, stats) = try run(
                prompt: prompt,
                continuation: rewrite,
                speculative: speculative,
                verifiedPrefix: prefix
            )
            XCTAssertEqual(output, rewrite, "speculative: \(speculative)")
            XCTAssertEqual(stats.stop, .endOfGeneration)
            XCTAssertEqual(stats.verifiedPrefixTokens, 0)
        }

        // First token matches by coincidence, then the rest is rewritten ("start over").
        let matchingFirstPrefix = [200] + Array(100..<140)
        let (output, stats) = try run(
            prompt: prompt,
            continuation: rewrite,
            speculative: true,
            verifiedPrefix: matchingFirstPrefix
        )
        XCTAssertEqual(output, rewrite)
        XCTAssertEqual(stats.stop, .endOfGeneration)
        XCTAssertEqual(stats.verifiedPrefixTokens, 0)

        // Extra token prepended before the prefix should still re-sync once 4 tokens match.
        let prepended = [5] + prefix
        let (resynced, resyncStats) = try run(
            prompt: [1, 2, 3] + prepended,
            continuation: prepended,
            speculative: false,
            verifiedPrefix: prefix
        )
        XCTAssertEqual(resynced, prepended)
        XCTAssertGreaterThan(resyncStats.verifiedPrefixTokens, 30)
    }

    func testVerifiedPrefixRespectsMaxTokensAtExactEndAndWhenTruncated() throws {
        let prefix = Array(100..<140)
        let prompt = [1, 2, 3] + prefix

        let (exact, exactStats) = try run(
            prompt: prompt,
            continuation: prefix,
            speculative: false,
            verifiedPrefix: prefix,
            maxTokens: prefix.count
        )
        XCTAssertEqual(exact, prefix)
        XCTAssertEqual(exactStats.stop, .endOfGeneration)
        XCTAssertEqual(exactStats.verifiedPrefixTokens, 38)

        let (truncatedMidChunk, midStats) = try run(
            prompt: prompt,
            continuation: prefix,
            speculative: false,
            verifiedPrefix: prefix,
            maxTokens: 10
        )
        XCTAssertEqual(truncatedMidChunk, Array(prefix.prefix(10)))
        XCTAssertEqual(midStats.stop, .tokenLimit)
        XCTAssertEqual(midStats.verifiedPrefixTokens, 9)

        let (truncatedAcrossChunks, acrossStats) = try run(
            prompt: prompt,
            continuation: prefix,
            speculative: false,
            verifiedPrefix: prefix,
            maxTokens: 35
        )
        XCTAssertEqual(truncatedAcrossChunks, Array(prefix.prefix(35)))
        XCTAssertEqual(acrossStats.stop, .tokenLimit)
        XCTAssertEqual(acrossStats.verifiedPrefixTokens, 33)
    }

    func testVerifiedPrefixTruncatesUnconsumedDraftTokensOnMidBatchEnd() throws {
        let prefix = Array(100..<140)
        let shortAnswer = Array(100..<106)
        let prompt = [1, 2, 3] + prefix

        let (output, stats) = try run(
            prompt: prompt,
            continuation: shortAnswer,
            speculative: false,
            verifiedPrefix: prefix
        )
        XCTAssertEqual(output, shortAnswer)
        XCTAssertEqual(stats.stop, .endOfGeneration)
        XCTAssertEqual(stats.forwardPasses, 1)
        XCTAssertEqual(stats.verifiedPrefixTokens, 5)
    }

    func testCooperativeCancellationStopsCleanlyWithPartialPrefix() throws {
        let continuation = Array(100..<160)
        let prompt = [1, 2, 3] + continuation

        let (empty, immediateStats) = try run(
            prompt: prompt,
            continuation: continuation,
            speculative: false,
            verifiedPrefix: continuation,
            isCancelled: { true }
        )
        XCTAssertEqual(empty, [])
        XCTAssertEqual(immediateStats.stop, .cancelled)
        XCTAssertEqual(immediateStats.forwardPasses, 0)

        var checks = 0
        let (partialVerified, verifiedStats) = try run(
            prompt: prompt,
            continuation: continuation,
            speculative: false,
            verifiedPrefix: continuation,
            isCancelled: {
                checks += 1
                return checks > 1
            }
        )
        XCTAssertEqual(partialVerified, Array(continuation.prefix(33)))
        XCTAssertEqual(verifiedStats.stop, .cancelled)
        XCTAssertEqual(verifiedStats.forwardPasses, 1)
        XCTAssertEqual(verifiedStats.verifiedPrefixTokens, 32)

        var greedyChecks = 0
        let (partialGreedy, greedyStats) = try run(
            prompt: prompt,
            continuation: continuation,
            speculative: false,
            isCancelled: {
                greedyChecks += 1
                return greedyChecks > 3
            }
        )
        XCTAssertEqual(partialGreedy, Array(continuation.prefix(3)))
        XCTAssertEqual(greedyStats.stop, .cancelled)
        XCTAssertEqual(greedyStats.forwardPasses, 3)
    }

    func testDraftLimitShrinksOnPartialAcceptanceBelowHalf() throws {
        // Source shares 4-token setup, then diverges after 1 accepted draft token so a long
        // draft gets < 50% acceptance and shrinks draftLimit rather than staying wide.
        let source = Array(100..<120) + Array(200..<220)
        let continuation = Array(100..<110) + [901] + Array(200..<205) + [902] + Array(206..<212)
        let prompt = [1, 2, 3] + source

        let (plain, _) = try run(prompt: prompt, continuation: continuation, speculative: false)
        let (fast, stats) = try run(prompt: prompt, continuation: continuation, speculative: true)
        XCTAssertEqual(fast, plain)
        XCTAssertEqual(stats.stop, .endOfGeneration)

        let (clamped, clampedStats) = try run(
            prompt: prompt,
            continuation: continuation,
            speculative: true,
            drafter: PromptLookupDrafter(maxDraft: 1)
        )
        XCTAssertEqual(clamped, plain)
        XCTAssertEqual(clampedStats.stop, .endOfGeneration)
    }
}
