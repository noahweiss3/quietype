import CryptoKit
import Foundation
import Metal
import llama

/// Persistent disk cache for the fixed cleanup prompt's KV cache state and per-GPU batch
/// calibration results.
///
/// Storing the prefilled prefix state lets `LlamaCleaner` restore ~2,000+ prefix tokens in a
/// fraction of a second instead of re-running prefill and ~40 calibration passes on every load,
/// making aggressive idle unloading practical.
public struct LlamaPrefixCache: Sendable {
    /// Bump whenever the llama.cpp xcframework binary version or on-disk metadata layout changes.
    public static let llamaBuildID = "llama-b11351"
    public static let prefixFormatVersion = "\(llamaBuildID)-kv-v1"
    public static let calibrationFormatVersion = "\(llamaBuildID)-cal-v1"

    public struct PrefixKey: Codable, Equatable, Hashable, Sendable {
        public var modelSHA256: String
        public var prefixPromptHash: String
        public var kvDtype: String
        public var formatVersion: String

        public init(
            modelSHA256: String,
            prefixPromptHash: String,
            kvDtype: String,
            formatVersion: String = LlamaPrefixCache.prefixFormatVersion
        ) {
            self.modelSHA256 = modelSHA256
            self.prefixPromptHash = prefixPromptHash
            self.kvDtype = kvDtype
            self.formatVersion = formatVersion
        }

        var fileStem: String {
            let material = [modelSHA256, prefixPromptHash, kvDtype, formatVersion].joined(separator: "|")
            return "prefix-" + String(LlamaPrefixCache.sha256Hex(material).prefix(24))
        }
    }

    public struct CalibrationKey: Codable, Equatable, Hashable, Sendable {
        public var modelID: String
        public var modelSHA256: String
        public var gpuName: String
        public var gpuLayers: Int32
        public var kvDtype: String
        public var formatVersion: String

        public init(
            modelID: String,
            modelSHA256: String,
            gpuName: String,
            gpuLayers: Int32,
            kvDtype: String,
            formatVersion: String = LlamaPrefixCache.calibrationFormatVersion
        ) {
            self.modelID = modelID
            self.modelSHA256 = modelSHA256
            self.gpuName = gpuName
            self.gpuLayers = gpuLayers
            self.kvDtype = kvDtype
            self.formatVersion = formatVersion
        }

        var fileStem: String {
            let material = [
                modelID, modelSHA256, gpuName, String(gpuLayers), kvDtype, formatVersion,
            ].joined(separator: "|")
            return "calibration-" + String(LlamaPrefixCache.sha256Hex(material).prefix(24))
        }
    }

    public struct CalibrationRecord: Codable, Equatable, Sendable {
        public var key: CalibrationKey
        public var batch8Ratio: Double
        public var batch32Ratio: Double
        public var maxDraft: Int
        public var expectedSpeedup: Double

        public init(
            key: CalibrationKey,
            batch8Ratio: Double,
            batch32Ratio: Double,
            maxDraft: Int,
            expectedSpeedup: Double
        ) {
            self.key = key
            self.batch8Ratio = batch8Ratio
            self.batch32Ratio = batch32Ratio
            self.maxDraft = maxDraft
            self.expectedSpeedup = expectedSpeedup
        }

        var isValid: Bool {
            batch8Ratio.isFinite && batch8Ratio > 0
                && batch32Ratio.isFinite && batch32Ratio > 0
                && expectedSpeedup.isFinite && expectedSpeedup >= 0
                && maxDraft >= 2
        }
    }

    struct PrefixMetadata: Codable, Equatable {
        var key: PrefixKey
        var promptMessagesHash: String?
        var tokenCount: Int
        var stateBytes: Int64
    }

    public let directory: URL
    public let isEnabled: Bool

    public init(directory: URL, isEnabled: Bool = true) {
        self.directory = directory
        self.isEnabled = isEnabled
    }

    /// Default cache under `~/Library/Caches/com.noahweiss.quietype/llama-cache`.
    public static var `default`: LlamaPrefixCache {
        let env = ProcessInfo.processInfo.environment
        let enabled = env["QUIETYPE_DISABLE_KV_CACHE"] == nil
        let base: URL
        if let custom = env["QUIETYPE_CACHE_DIR"], !custom.isEmpty {
            base = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            base = caches.appendingPathComponent("com.noahweiss.quietype/llama-cache", isDirectory: true)
        }
        return LlamaPrefixCache(directory: base, isEnabled: enabled)
    }

    public func prefixStateURL(for key: PrefixKey) -> URL {
        directory.appendingPathComponent(key.fileStem + ".llama-state")
    }

    public func prefixMetaURL(for key: PrefixKey) -> URL {
        directory.appendingPathComponent(key.fileStem + ".meta.json")
    }

    public func calibrationURL(for key: CalibrationKey) -> URL {
        directory.appendingPathComponent(key.fileStem + ".json")
    }

    /// True when a validated prefix state file and metadata sidecar exist on disk for the given
    /// model, KV dtype, and raw `CleanupPrompt` messages hash — checked without loading the GGUF.
    public func hasValidPrefix(
        modelSHA256: String,
        promptMessagesHash: String,
        kvDtype: String,
        formatVersion: String = LlamaPrefixCache.prefixFormatVersion
    ) -> Bool {
        guard isEnabled else { return false }
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else {
            return false
        }
        for url in entries
        where url.lastPathComponent.hasPrefix("prefix-") && url.lastPathComponent.hasSuffix(".meta.json") {
            guard let data = try? Data(contentsOf: url),
                let meta = try? JSONDecoder().decode(PrefixMetadata.self, from: data),
                meta.key.modelSHA256 == modelSHA256,
                meta.key.kvDtype == kvDtype,
                meta.key.formatVersion == formatVersion,
                meta.promptMessagesHash == promptMessagesHash,
                meta.tokenCount > 0,
                meta.stateBytes > 0
            else { continue }
            let stateURL = prefixStateURL(for: meta.key)
            if Self.fileSize(at: stateURL) == meta.stateBytes {
                return true
            }
        }
        return false
    }

    /// True when a validated prefix state file and metadata sidecar exist on disk for `key`.
    public func hasValidPrefixMetadata(for key: PrefixKey) -> Bool {
        guard isEnabled else { return false }
        return readValidatedPrefixMetadata(for: key) != nil
    }

    /// True when a valid calibration record exists on disk for `key`.
    public func hasCalibration(for key: CalibrationKey) -> Bool {
        guard isEnabled else { return false }
        return loadCalibration(for: key) != nil
    }

    /// Returns a readable calibration record if present and matching `key`; removes corrupt entries.
    public func loadCalibration(for key: CalibrationKey) -> CalibrationRecord? {
        guard isEnabled else { return nil }
        let url = calibrationURL(for: key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let record = try JSONDecoder().decode(CalibrationRecord.self, from: data)
            guard record.key == key, record.isValid else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
            return record
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    /// Atomically persists a valid calibration record to disk.
    public func saveCalibration(_ record: CalibrationRecord) {
        guard isEnabled, record.isValid else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: calibrationURL(for: record.key), options: .atomic)
        } catch {
            // Non-fatal: calibration is purely an optimization cache.
        }
    }

    /// Removes the cached prefix state and metadata for `key`.
    public func removePrefix(for key: PrefixKey) {
        try? FileManager.default.removeItem(at: prefixMetaURL(for: key))
        try? FileManager.default.removeItem(at: prefixStateURL(for: key))
    }

    /// Attempts to restore sequence 0's KV state from disk and verify exact token equality.
    /// Any corrupt, truncated, or mismatched entry is removed so the caller falls back cleanly.
    func restorePrefix(
        for key: PrefixKey,
        expectedTokens: [llama_token],
        into session: LlamaSession
    ) -> Bool {
        guard isEnabled, !expectedTokens.isEmpty else { return false }
        guard let meta = readValidatedPrefixMetadata(for: key), meta.tokenCount == expectedTokens.count else {
            return false
        }

        let stateURL = prefixStateURL(for: key)
        session.clearMemory()
        if let loaded = session.loadSequenceState(from: stateURL, expectedTokenCount: expectedTokens.count),
            loaded == expectedTokens
        {
            return true
        }

        session.clearMemory()
        removePrefix(for: key)
        return false
    }

    /// Atomically saves sequence 0's KV state and metadata sidecar for `key`, pruning older
    /// prefix files for the same model and KV dtype so prompt revisions don't accumulate on disk.
    @discardableResult
    func savePrefix(
        for key: PrefixKey,
        promptMessagesHash: String? = nil,
        tokens: [llama_token],
        from session: LlamaSession
    ) -> Bool {
        guard isEnabled, !tokens.isEmpty else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let stateURL = prefixStateURL(for: key)
        let tempURL = directory.appendingPathComponent(
            key.fileStem + ".llama-state.tmp." + UUID().uuidString
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let written = session.saveSequenceState(to: tempURL, tokens: tokens)
        guard written > 0 else { return false }

        do {
            let fileSize = Self.fileSize(at: tempURL) ?? Int64(written)
            guard fileSize > 0 else { return false }
            if FileManager.default.fileExists(atPath: stateURL.path) {
                _ = try FileManager.default.replaceItemAt(stateURL, withItemAt: tempURL)
            } else {
                try FileManager.default.moveItem(at: tempURL, to: stateURL)
            }
            let meta = PrefixMetadata(
                key: key,
                promptMessagesHash: promptMessagesHash,
                tokenCount: tokens.count,
                stateBytes: fileSize
            )
            let data = try JSONEncoder().encode(meta)
            try data.write(to: prefixMetaURL(for: key), options: .atomic)
            pruneStalePrefixes(keeping: key)
            return true
        } catch {
            removePrefix(for: key)
            return false
        }
    }

    private func pruneStalePrefixes(keeping current: PrefixKey) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        let keepMetaName = prefixMetaURL(for: current).lastPathComponent
        for url in entries {
            let name = url.lastPathComponent
            if name.contains(".llama-state.tmp.") {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            guard name.hasPrefix("prefix-"), name.hasSuffix(".meta.json"),
                name != keepMetaName,
                let data = try? Data(contentsOf: url),
                let meta = try? JSONDecoder().decode(PrefixMetadata.self, from: data),
                meta.key.modelSHA256 == current.modelSHA256,
                meta.key.kvDtype == current.kvDtype
            else { continue }
            removePrefix(for: meta.key)
        }
    }

    private func readValidatedPrefixMetadata(for key: PrefixKey) -> PrefixMetadata? {
        let metaURL = prefixMetaURL(for: key)
        let stateURL = prefixStateURL(for: key)
        guard FileManager.default.fileExists(atPath: metaURL.path),
            FileManager.default.fileExists(atPath: stateURL.path)
        else {
            return nil
        }
        do {
            let data = try Data(contentsOf: metaURL)
            let meta = try JSONDecoder().decode(PrefixMetadata.self, from: data)
            let actualSize = Self.fileSize(at: stateURL) ?? -1
            guard meta.key == key, meta.tokenCount > 0, meta.stateBytes > 0, actualSize == meta.stateBytes else {
                removePrefix(for: key)
                return nil
            }
            return meta
        } catch {
            removePrefix(for: key)
            return nil
        }
    }

    // MARK: - Key Helpers

    /// Resolves the SHA-256 of the model file without re-hashing a verified 2.5 GB GGUF on every load.
    public static func resolveModelSHA256(model: CleanupModel, path: URL) -> String {
        let actualSize = fileSize(at: path)
        if let actualSize, actualSize == model.bytes, !model.sha256.isEmpty {
            return model.sha256
        }
        if let computed = try? ModelStore.sha256(of: path) {
            return computed
        }
        return model.sha256.isEmpty ? sha256Hex(path.path) : model.sha256
    }

    public static func sha256Hex(_ string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func currentGPUName() -> String {
        MTLCreateSystemDefaultDevice()?.name ?? "cpu"
    }

    private static func fileSize(at url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value
    }
}
