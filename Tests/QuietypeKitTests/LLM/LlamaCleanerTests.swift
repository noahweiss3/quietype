import QuietypeCore
import QuietypeKit
import XCTest

/// Runs only when QUIETYPE_TEST_MODEL points at a GGUF file (the End-to-end workflow downloads one).
final class LlamaCleanerTests: XCTestCase {
    private func loadCleaner() async throws -> LlamaCleaner {
        guard let path = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL"] else {
            throw XCTSkip("set QUIETYPE_TEST_MODEL to a GGUF model to run")
        }
        let id = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL_ID"] ?? CleanupModel.qwen3_4B.id
        return try await LlamaCleaner.load(CleanupModel.with(id: id) ?? .qwen3_4B, path: URL(fileURLWithPath: path))
    }

    func testSpeculativeDecodingMatchesGreedy() async throws {
        let cleaner = try await loadCleaner()
        let content = CleanupPrompt.userContent(
            dictation:
                "So the plan is, no wait, the new plan is to ship the beta on Thursday and then collect feedback from the first ten customers."
        )
        let fast = try await cleaner.complete(userContent: content, speculative: true)
        let plain = try await cleaner.complete(userContent: content, speculative: false)
        XCTAssertEqual(fast.text, plain.text)
        XCTAssertLessThan(fast.stats.decode.forwardPasses, plain.stats.decode.forwardPasses)
    }

    func testCleansACorrection() async throws {
        let cleaner = try await loadCleaner()
        let output = try await cleaner.clean("Let's meet at 2, no wait, 3 PM.", style: .standard, vocabulary: [])
        XCTAssertTrue(output.contains("3"), output)
        XCTAssertFalse(output.lowercased().contains("no wait"), output)
    }

    func testRepeatedCallsReuseThePrefix() async throws {
        let cleaner = try await loadCleaner()
        let first = try await cleaner.clean(
            "I'll be there at noon. Scratch that. I'll be there at one.", style: .standard, vocabulary: [])
        let second = try await cleaner.clean(
            "I'll be there at noon. Scratch that. I'll be there at one.", style: .standard, vocabulary: [])
        XCTAssertEqual(first, second)
        XCTAssertGreaterThan(cleaner.lastStats.reusedPromptTokens, 0)
    }

    func testPromptKVPrefixReuseAndVerifiedPrefixMatchColdRun() async throws {
        let cleaner = try await loadCleaner()
        let prefix =
            "Hey Sarah, thanks for sending over the Q4 numbers earlier today. I looked through the retention slide and the acquisition funnel, and I think we should highlight enterprise expansion first, no wait, put net dollar retention at the top instead."
        let tail = "Once those tweaks are in, I'm happy to share the deck with the board ahead of Thursday's call."
        let full = "\(prefix) \(tail)"

        let cold = try await cleaner.clean(full, style: .standard, vocabulary: [])

        let sessionID = UUID()
        let warm = try await cleaner.warmClean(
            prefix, style: .standard, vocabulary: [], sessionID: sessionID, verbatimTail: nil
        )
        XCTAssertTrue(warm.completed)

        let streamed = try await cleaner.cleanFinal(
            full, style: .standard, vocabulary: [], sessionID: sessionID, verbatimPrefix: nil, verbatimTail: tail
        )
        XCTAssertEqual(streamed, cold)
        XCTAssertGreaterThan(cleaner.lastStats.reusedPromptTokens, 0)
        if cleaner.prefixVerifyPaysOff {
            XCTAssertGreaterThan(cleaner.lastStats.decode.verifiedPrefixTokens, 0)
        }
    }

    func testDiskKVCacheSaveRestoreAndCorruptFallbackMaintainExactParity() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL"] else {
            throw XCTSkip("set QUIETYPE_TEST_MODEL to a GGUF model to run")
        }
        let id = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL_ID"] ?? CleanupModel.qwen3_4B.id
        let model = CleanupModel.with(id: id) ?? .qwen3_4B
        let modelURL = URL(fileURLWithPath: path)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quietype-kv-parity-\(UUID())", isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheDir) }
        let cache = LlamaPrefixCache(directory: cacheDir, isEnabled: true)

        let prompt =
            "So the plan is, no wait, the new plan is to ship the beta on Thursday and collect feedback from the first ten customers."

        // 1. Cold load: prefills prefix and saves KV state + calibration to disk.
        let cold = try await LlamaCleaner.load(model, path: modelURL, prefixCache: cache)
        XCTAssertFalse(cold.loadMetrics.prefixCacheHit)
        XCTAssertFalse(cold.loadMetrics.calibrationCacheHit)
        let coldOutput = try await cold.clean(prompt, style: .standard, vocabulary: [])

        // 2. Cached load: restores KV state + calibration from disk and produces identical output.
        let cached = try await LlamaCleaner.load(model, path: modelURL, prefixCache: cache)
        XCTAssertTrue(cached.loadMetrics.prefixCacheHit)
        XCTAssertTrue(cached.loadMetrics.calibrationCacheHit)
        let cachedOutput = try await cached.clean(prompt, style: .standard, vocabulary: [])
        XCTAssertEqual(cachedOutput, coldOutput)

        // 3. Warm Standby evict + restore maintains exact parity.
        await cached.evictContext()
        XCTAssertEqual(cached.residency, .warmStandby)
        _ = try await cached.restoreContext()
        XCTAssertEqual(cached.residency, .hot)
        let restoredOutput = try await cached.clean(prompt, style: .standard, vocabulary: [])
        XCTAssertEqual(restoredOutput, coldOutput)

        // 4. Corrupt the on-disk state file: load must recover gracefully and match output.
        let entries = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
        let stateFile = try XCTUnwrap(entries.first { $0.pathExtension == "llama-state" })
        try Data("corrupted-bytes".utf8).write(to: stateFile)

        let recovered = try await LlamaCleaner.load(model, path: modelURL, prefixCache: cache)
        XCTAssertFalse(recovered.loadMetrics.prefixCacheHit)
        let recoveredOutput = try await recovered.clean(prompt, style: .standard, vocabulary: [])
        XCTAssertEqual(recoveredOutput, coldOutput)
    }

    func testWorkerClientParityAndTwoStageLifecycle() async throws {
        guard let path = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL"] else {
            throw XCTSkip("set QUIETYPE_TEST_MODEL to a GGUF model to run")
        }
        guard let workerURL = LlamaCleanupRuntime.workerExecutableURL() else {
            throw XCTSkip("build quietype-llm (or set QUIETYPE_LLM_WORKER) to run worker integration test")
        }
        let id = ProcessInfo.processInfo.environment["QUIETYPE_TEST_MODEL_ID"] ?? CleanupModel.qwen3_4B.id
        let model = CleanupModel.with(id: id) ?? .qwen3_4B
        let modelURL = URL(fileURLWithPath: path)

        let worker = try await LlamaWorkerClient.launch(workerURL: workerURL, model: model, path: modelURL)
        defer { Task { await worker.shutdown() } }

        let prompt = "Let's meet at 2, no wait, 3 PM tomorrow."
        let first = try await worker.clean(prompt, style: .standard, vocabulary: [], removeFillers: true)
        XCTAssertTrue(first.contains("3"), first)
        XCTAssertFalse(first.lowercased().contains("no wait"), first)

        await worker.evictContext()
        XCTAssertEqual(worker.residency, .warmStandby)
        _ = try await worker.restoreContext()
        XCTAssertEqual(worker.residency, .hot)

        let second = try await worker.clean(prompt, style: .standard, vocabulary: [], removeFillers: true)
        XCTAssertEqual(second, first)

        let inProcess = try await LlamaCleaner.load(model, path: modelURL)
        let reference = try await inProcess.clean(prompt, style: .standard, vocabulary: [], removeFillers: true)
        XCTAssertEqual(first, reference)

        await worker.shutdown()
    }
}
