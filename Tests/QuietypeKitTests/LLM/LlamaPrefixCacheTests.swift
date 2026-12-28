import Foundation
import XCTest

@testable import QuietypeKit

final class LlamaPrefixCacheTests: XCTestCase {
    private func makeCache(enabled: Bool = true) throws -> LlamaPrefixCache {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quietype-cache-test-\(UUID())", isDirectory: true
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return LlamaPrefixCache(directory: dir, isEnabled: enabled)
    }

    func testCalibrationRoundTripAndKeyInvalidation() throws {
        let cache = try makeCache()
        let key = LlamaPrefixCache.CalibrationKey(
            modelID: "qwen3-4b-instruct-2507",
            modelSHA256: String(repeating: "a", count: 64),
            gpuName: "Apple M2",
            gpuLayers: 999,
            kvDtype: "f16"
        )
        let record = LlamaPrefixCache.CalibrationRecord(
            key: key,
            batch8Ratio: 4.5,
            batch32Ratio: 4.2,
            maxDraft: 3,
            expectedSpeedup: 1.35
        )
        cache.saveCalibration(record)

        XCTAssertEqual(cache.loadCalibration(for: key), record)
        XCTAssertTrue(cache.hasCalibration(for: key))

        // Changing any dimension of the key misses the cache.
        var differentGPU = key
        differentGPU.gpuName = "Apple M4"
        XCTAssertNil(cache.loadCalibration(for: differentGPU))

        var differentModel = key
        differentModel.modelSHA256 = String(repeating: "b", count: 64)
        XCTAssertNil(cache.loadCalibration(for: differentModel))

        var differentKV = key
        differentKV.kvDtype = "q8_0"
        XCTAssertNil(cache.loadCalibration(for: differentKV))

        var differentFormat = key
        differentFormat.formatVersion = "llama-b99999-cal-v2"
        XCTAssertNil(cache.loadCalibration(for: differentFormat))
    }

    func testCorruptCalibrationFileIsRemovedAndReturnsNil() throws {
        let cache = try makeCache()
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let key = LlamaPrefixCache.CalibrationKey(
            modelID: "qwen3-4b",
            modelSHA256: "abc",
            gpuName: "Apple M2",
            gpuLayers: 999,
            kvDtype: "f16"
        )
        let url = cache.calibrationURL(for: key)
        try Data("{not valid json".utf8).write(to: url)

        XCTAssertNil(cache.loadCalibration(for: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidCalibrationValuesAreNotPersisted() throws {
        let cache = try makeCache()
        let key = LlamaPrefixCache.CalibrationKey(
            modelID: "qwen3-4b",
            modelSHA256: "abc",
            gpuName: "Apple M2",
            gpuLayers: 999,
            kvDtype: "f16"
        )
        let invalid = LlamaPrefixCache.CalibrationRecord(
            key: key, batch8Ratio: .infinity, batch32Ratio: 4.0, maxDraft: 3, expectedSpeedup: 1.2
        )
        cache.saveCalibration(invalid)
        XCTAssertNil(cache.loadCalibration(for: key))
    }

    func testDisabledCacheNeverReadsOrWrites() throws {
        let cache = try makeCache(enabled: false)
        let key = LlamaPrefixCache.CalibrationKey(
            modelID: "qwen3-4b",
            modelSHA256: "abc",
            gpuName: "Apple M2",
            gpuLayers: 999,
            kvDtype: "f16"
        )
        cache.saveCalibration(
            LlamaPrefixCache.CalibrationRecord(
                key: key, batch8Ratio: 4.5, batch32Ratio: 4.2, maxDraft: 3, expectedSpeedup: 1.35
            )
        )
        XCTAssertNil(cache.loadCalibration(for: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.calibrationURL(for: key).path))
    }

    func testPrefixMetadataValidationDetectsTruncationAndKeyMismatch() throws {
        let cache = try makeCache()
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)

        let key = LlamaPrefixCache.PrefixKey(
            modelSHA256: String(repeating: "c", count: 64),
            prefixPromptHash: LlamaPrefixCache.sha256Hex("system prompt v1"),
            kvDtype: "f16"
        )
        let stateURL = cache.prefixStateURL(for: key)
        let metaURL = cache.prefixMetaURL(for: key)

        let stateBytes = Data(repeating: 0x42, count: 128)
        try stateBytes.write(to: stateURL)
        let meta = LlamaPrefixCache.PrefixMetadata(
            key: key, promptMessagesHash: "prompt-hash-1", tokenCount: 2048, stateBytes: 128
        )
        try JSONEncoder().encode(meta).write(to: metaURL)

        XCTAssertTrue(cache.hasValidPrefixMetadata(for: key))
        XCTAssertTrue(
            cache.hasValidPrefix(
                modelSHA256: key.modelSHA256,
                promptMessagesHash: "prompt-hash-1",
                kvDtype: "f16"
            )
        )
        XCTAssertFalse(
            cache.hasValidPrefix(
                modelSHA256: key.modelSHA256,
                promptMessagesHash: "prompt-hash-2",
                kvDtype: "f16"
            )
        )

        // Truncating the state file invalidates and cleans up the corrupt pair.
        try Data(repeating: 0x42, count: 64).write(to: stateURL)
        XCTAssertFalse(cache.hasValidPrefixMetadata(for: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: metaURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
    }

    func testResolveModelSHA256FastPathVsFallbackHash() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quietype-modelhash-\(UUID())", isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("custom.gguf")
        try Data("abc".utf8).write(to: file)

        let matching = CleanupModel(
            id: "test", name: "Test", detail: "", repository: "r", revision: "rev",
            fileName: "custom.gguf", bytes: 3, sha256: "pinned-sha-value", assistantPrefill: ""
        )
        XCTAssertEqual(LlamaPrefixCache.resolveModelSHA256(model: matching, path: file), "pinned-sha-value")

        let mismatchedSize = CleanupModel(
            id: "test", name: "Test", detail: "", repository: "r", revision: "rev",
            fileName: "custom.gguf", bytes: 999, sha256: "pinned-sha-value", assistantPrefill: ""
        )
        XCTAssertEqual(
            LlamaPrefixCache.resolveModelSHA256(model: mismatchedSize, path: file),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }
}
