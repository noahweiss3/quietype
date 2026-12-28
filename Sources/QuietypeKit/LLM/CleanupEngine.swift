import Foundation
import QuietypeCore

/// Common lifecycle and streaming-cleanup interface shared by in-process `LlamaCleaner` and
/// out-of-process `LlamaWorkerClient`.
public protocol CleanupEngine: StreamingTextCleaner, AnyObject {
    var model: CleanupModel { get }
    var residency: LlamaCleaner.Residency { get }
    var speculative: Bool { get set }
    var speculationPaysOff: Bool { get }
    var loadMetrics: LlamaCleaner.LoadMetrics { get }
    var lastStats: LlamaCleaner.Stats { get }

    func evictContext() async
    @discardableResult func restoreContext() async throws -> Double
    func warmUp(idleThreshold: Duration)
    func makeTextGenerator(contextLength: Int) async throws -> TextGenerator
    func shutdown() async
}

extension CleanupEngine {
    public func warmUp() {
        warmUp(idleThreshold: .seconds(10))
    }

    public func makeTextGenerator() async throws -> TextGenerator {
        try await makeTextGenerator(contextLength: MeetingNotesPrompt.contextTokens)
    }
}

/// Wire protocol shared between `LlamaWorkerClient` (parent) and `quietype-llm` (child).
public enum LlamaWorkerWire {
    public struct Request: Codable, Sendable {
        public var id: UInt64
        public var method: Method

        public init(id: UInt64, method: Method) {
            self.id = id
            self.method = method
        }
    }

    public enum Method: Codable, Sendable {
        case load(
            modelID: String,
            path: String,
            gpuLayers: Int32?,
            contextLength: Int,
            kvDtype: String,
            cacheDir: String,
            cacheEnabled: Bool
        )
        case evictContext
        case restoreContext
        case warmUp(idleThresholdSeconds: Double)
        case setSpeculative(Bool)
        case clean(
            dictation: String,
            style: WritingStyle,
            vocabulary: [String],
            removeFillers: Bool,
            hints: [DictionaryHint]
        )
        case complete(
            userContent: String,
            speculative: Bool?,
            verifiedPrefixText: String?
        )
        case warmPrefill(
            dictation: String,
            style: WritingStyle,
            vocabulary: [String],
            removeFillers: Bool,
            sessionID: UUID
        )
        case warmClean(
            dictation: String,
            style: WritingStyle,
            vocabulary: [String],
            removeFillers: Bool,
            sessionID: UUID,
            verbatimTail: String?,
            hints: [DictionaryHint]
        )
        case cleanFinal(
            dictation: String,
            style: WritingStyle,
            vocabulary: [String],
            removeFillers: Bool,
            sessionID: UUID,
            verbatimPrefix: String?,
            verbatimTail: String?,
            hints: [DictionaryHint]
        )
        case preempt(sessionID: UUID)
        case createGenerator(id: UUID, contextLength: Int)
        case generate(generatorID: UUID, messages: [ChatMessage], maxTokens: Int)
        case releaseGenerator(id: UUID)
        case shutdown
    }

    public struct Response: Codable, Sendable {
        public var id: UInt64
        public var result: Payload?
        public var error: String?

        public init(id: UInt64, result: Payload? = nil, error: String? = nil) {
            self.id = id
            self.result = result
            self.error = error
        }
    }

    public struct LoadPayload: Codable, Sendable {
        public var loadMetrics: LlamaCleaner.LoadMetrics
        public var batchCostRatio: Double
        public var prefixVerifyCostRatio: Double
        public var calibratedMaxDraft: Int
        public var expectedSpeculativeSpeedup: Double

        public init(
            loadMetrics: LlamaCleaner.LoadMetrics,
            batchCostRatio: Double,
            prefixVerifyCostRatio: Double,
            calibratedMaxDraft: Int,
            expectedSpeculativeSpeedup: Double
        ) {
            self.loadMetrics = loadMetrics
            self.batchCostRatio = batchCostRatio
            self.prefixVerifyCostRatio = prefixVerifyCostRatio
            self.calibratedMaxDraft = calibratedMaxDraft
            self.expectedSpeculativeSpeedup = expectedSpeculativeSpeedup
        }
    }

    public struct StatsPayload: Codable, Sendable {
        public var promptTokens: Int
        public var reusedPromptTokens: Int
        public var outputTokens: Int
        public var prefillSeconds: Double
        public var generateSeconds: Double
        public var forwardPasses: Int
        public var draftedTokens: Int
        public var acceptedTokens: Int
        public var verifiedPrefixTokens: Int
        public var stop: String

        public init(from stats: LlamaCleaner.Stats) {
            promptTokens = stats.promptTokens
            reusedPromptTokens = stats.reusedPromptTokens
            outputTokens = stats.outputTokens
            prefillSeconds = stats.prefillSeconds
            generateSeconds = stats.generateSeconds
            forwardPasses = stats.decode.forwardPasses
            draftedTokens = stats.decode.draftedTokens
            acceptedTokens = stats.decode.acceptedTokens
            verifiedPrefixTokens = stats.decode.verifiedPrefixTokens
            stop = Self.encodeStop(stats.decode.stop)
        }

        public func toStats() -> LlamaCleaner.Stats {
            var stats = LlamaCleaner.Stats()
            stats.promptTokens = promptTokens
            stats.reusedPromptTokens = reusedPromptTokens
            stats.outputTokens = outputTokens
            stats.prefillSeconds = prefillSeconds
            stats.generateSeconds = generateSeconds
            var decode = DecodeStats()
            decode.forwardPasses = forwardPasses
            decode.draftedTokens = draftedTokens
            decode.acceptedTokens = acceptedTokens
            decode.verifiedPrefixTokens = verifiedPrefixTokens
            decode.stop = Self.decodeStop(stop)
            stats.decode = decode
            return stats
        }

        private static func encodeStop(_ stop: GenerationStop) -> String {
            switch stop {
            case .endOfGeneration: return "eog"
            case .tokenLimit: return "limit"
            case .cancelled: return "cancelled"
            }
        }

        private static func decodeStop(_ raw: String) -> GenerationStop {
            switch raw {
            case "limit": return .tokenLimit
            case "cancelled": return .cancelled
            default: return .endOfGeneration
            }
        }
    }

    public enum Payload: Codable, Sendable {
        case ok
        case loaded(LoadPayload)
        case restored(seconds: Double)
        case cleaned(text: String, stats: StatsPayload)
        case warmCleaned(text: String, completed: Bool, stats: StatsPayload)
        case generated(text: String)
    }
}

/// Chooses the out-of-process `quietype-llm` worker when available so Deep Idle terminates the
/// worker and lets the macOS kernel reclaim 100% of Metal shader libraries (~27 MB) and libmalloc
/// heap fragmentation (~15 MB). Falls back seamlessly to in-process `LlamaCleaner` if the worker
/// binary is absent or `QUIETYPE_INPROCESS_LLM=1` is set.
public enum LlamaCleanupRuntime {
    public static func workerExecutableURL() -> URL? {
        if ProcessInfo.processInfo.environment["QUIETYPE_INPROCESS_LLM"] != nil {
            return nil
        }
        if let override = ProcessInfo.processInfo.environment["QUIETYPE_LLM_WORKER"], !override.isEmpty {
            let url = URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = exeDir.appendingPathComponent("quietype-llm")
            if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        }
        if let arg0 = CommandLine.arguments.first {
            let resolved = URL(fileURLWithPath: arg0).resolvingSymlinksInPath().deletingLastPathComponent()
            let sibling = resolved.appendingPathComponent("quietype-llm")
            if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        }
        return nil
    }

    public static func load(
        _ model: CleanupModel,
        path: URL,
        gpuLayers: Int32? = nil,
        contextLength: Int = LlamaCleaner.defaultContextLength,
        kvDtype: LlamaKVDtype = .fromEnvironment(),
        prefixCache: LlamaPrefixCache = .default
    ) async throws -> any CleanupEngine {
        if let workerURL = workerExecutableURL() {
            return try await LlamaWorkerClient.launch(
                workerURL: workerURL,
                model: model,
                path: path,
                gpuLayers: gpuLayers,
                contextLength: contextLength,
                kvDtype: kvDtype,
                prefixCache: prefixCache
            )
        }
        return try await LlamaCleaner.load(
            model,
            path: path,
            gpuLayers: gpuLayers,
            contextLength: contextLength,
            kvDtype: kvDtype,
            prefixCache: prefixCache
        )
    }
}
