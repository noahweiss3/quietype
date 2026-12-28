import Accelerate
import Darwin
import Foundation
import QuietypeCore
import llama

/// Descriptions are phrased to follow a colon in the app's messages ("Cleanup failed: …").
public enum LlamaError: Error, LocalizedError, CustomStringConvertible {
    case modelLoadFailed(String)
    case contextFailed
    case tokenizeFailed
    case templateFailed
    case decodeFailed(Int32)
    case missingLogits(Int32)
    case cacheTrimFailed
    case promptTooLong(Int)
    case outputTruncated(Int)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case let .modelLoadFailed(path):
            return "couldn't load the model file at \(path); it may be damaged or incomplete"
        case .contextFailed: return "couldn't set up the model, possibly for lack of memory"
        case .tokenizeFailed: return "the model couldn't read the text"
        case .templateFailed: return "couldn't build the prompt with the model's chat template"
        case let .decodeFailed(code): return "the model stopped with an error (llama_decode returned \(code))"
        case let .missingLogits(index): return "the model produced no logits at batch index \(index)"
        case .cacheTrimFailed: return "couldn't reset the model's context"
        case let .promptTooLong(tokens): return "the text is too long for the model's context (\(tokens) tokens)"
        case let .outputTruncated(tokens): return "the model's answer hit the \(tokens)-token limit before it finished"
        }
    }
}

private let backendInit: Void = {
    llama_backend_init()
    if ProcessInfo.processInfo.environment["QUIETYPE_LLAMA_LOG"] == nil {
        llama_log_set({ _, _, _ in }, nil)
    }
}()

/// KV cache storage precision. F16 is the default on Apple Silicon Metal because Q8_0 KV
/// dequantization slows batched Flash Attention (`fa_q8_0`) by ~2-3x.
public enum LlamaKVDtype: String, Sendable {
    case f16
    case q8_0

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> LlamaKVDtype {
        env["QUIETYPE_KV_Q8"] != nil ? .q8_0 : .f16
    }

    var ggmlType: ggml_type {
        switch self {
        case .f16: return GGML_TYPE_F16
        case .q8_0: return GGML_TYPE_Q8_0
        }
    }
}

/// Loaded llama.cpp model weights (mmap'd) and vocabulary. Kept alive separately from
/// `LlamaSession` so Warm Standby can evict the ~466 MB `llama_context` while keeping the model
/// loaded for fast restoration.
final class LlamaModel {
    let pointer: OpaquePointer
    let vocab: OpaquePointer
    let vocabSize: Int
    let gpuLayers: Int32

    init(modelPath: String, gpuLayers: Int32 = 999) throws {
        _ = backendInit

        var modelParams = llama_model_default_params()
        modelParams.n_gpu_layers = gpuLayers
        guard let model = llama_model_load_from_file(modelPath, modelParams) else {
            throw LlamaError.modelLoadFailed(modelPath)
        }
        self.pointer = model
        self.gpuLayers = gpuLayers
        vocab = llama_model_get_vocab(model)
        vocabSize = Int(llama_vocab_n_tokens(vocab))
    }

    deinit {
        llama_model_free(pointer)
        malloc_zone_pressure_relief(nil, 0)
    }

    func tokenize(_ text: String, addSpecial: Bool) throws -> [llama_token] {
        let byteCount = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(byteCount) + 16)
        var count = llama_tokenize(vocab, text, byteCount, &tokens, Int32(tokens.count), addSpecial, true)
        if count < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-count))
            count = llama_tokenize(vocab, text, byteCount, &tokens, Int32(tokens.count), addSpecial, true)
        }
        guard count >= 0 else { throw LlamaError.tokenizeFailed }
        return Array(tokens.prefix(Int(count)))
    }

    func detokenize(_ tokens: [llama_token]) -> String {
        var bytes: [UInt8] = []
        var buffer = [CChar](repeating: 0, count: 64)
        for token in tokens {
            var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
            if count < 0 {
                buffer = [CChar](repeating: 0, count: Int(-count))
                count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
            }
            bytes += buffer.prefix(Int(max(0, count))).map { UInt8(bitPattern: $0) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Renders messages with the model's chat template (falls back to ChatML).
    func applyTemplate(_ messages: [ChatMessage], addAssistant: Bool) throws -> String {
        let template = llama_model_chat_template(pointer, nil)
        let roles = messages.map { strdup($0.role) }
        let contents = messages.map { strdup($0.content) }
        defer {
            roles.forEach { free($0) }
            contents.forEach { free($0) }
        }
        var chat = zip(roles, contents).map { llama_chat_message(role: UnsafePointer($0), content: UnsafePointer($1)) }
        var capacity = messages.reduce(0) { $0 + $1.content.utf8.count + $1.role.utf8.count } * 2 + 1024

        for _ in 0..<2 {
            var buffer = [CChar](repeating: 0, count: capacity)
            let written =
                template.map {
                    llama_chat_apply_template($0, &chat, chat.count, addAssistant, &buffer, Int32(capacity))
                } ?? llama_chat_apply_template("chatml", &chat, chat.count, addAssistant, &buffer, Int32(capacity))
            guard written >= 0 else { throw LlamaError.templateFailed }
            if Int(written) <= capacity {
                return String(decoding: buffer.prefix(Int(written)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            capacity = Int(written) + 1
        }
        throw LlamaError.templateFailed
    }

    func isEndOfGeneration(_ token: llama_token) -> Bool {
        llama_vocab_is_eog(vocab, token)
    }
}

/// One llama.cpp evaluation context bound to a `LlamaModel`. Not thread-safe: `LlamaCleaner` and
/// `LlamaGenerator` only use it on their shared serial queue.
final class LlamaSession {
    let modelRef: LlamaModel
    let context: OpaquePointer
    let contextLength: Int
    let kvDtype: LlamaKVDtype
    private var batch: llama_batch
    /// Logical batch size (llama.cpp splits into `ubatchCapacity` chunks internally).
    private let batchCapacity: Int32 = 1024
    private let ubatchCapacity: Int32 = 512
    /// Maximum number of simultaneous logit rows requested in one verification batch.
    /// Pre-sized so `output_reserve` never reallocates mid-decode (33 × 608 KB ≈ 20 MB, matching
    /// M2 Metal's 32-row GEMM tile while keeping dirty RAM lean on 16 GB Macs).
    static let maxLogitBatch: Int = 33
    static let defaultCleanupContextLength: Int = 3072

    convenience init(
        modelPath: String,
        contextLength: Int = defaultCleanupContextLength,
        gpuLayers: Int32 = 999,
        kvDtype: LlamaKVDtype = .fromEnvironment()
    ) throws {
        let model = try LlamaModel(modelPath: modelPath, gpuLayers: gpuLayers)
        try self.init(model: model, contextLength: contextLength, kvDtype: kvDtype)
    }

    /// A second context on the same weights, so another job (meeting notes) gets its own KV cache
    /// without loading the model twice or evicting the cleanup session's cached prompt.
    convenience init(sharingModelOf owner: LlamaSession, contextLength: Int) throws {
        try self.init(model: owner.modelRef, contextLength: contextLength, kvDtype: owner.kvDtype)
    }

    init(
        model: LlamaModel,
        contextLength: Int = defaultCleanupContextLength,
        kvDtype: LlamaKVDtype = .fromEnvironment()
    ) throws {
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = UInt32(contextLength)
        contextParams.n_batch = UInt32(batchCapacity)
        contextParams.n_ubatch = UInt32(ubatchCapacity)
        contextParams.n_outputs_max = UInt32(Self.maxLogitBatch)
        contextParams.n_outputs_max_per_seq = UInt32(Self.maxLogitBatch)
        contextParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
        if kvDtype == .q8_0 {
            contextParams.type_k = kvDtype.ggmlType
            contextParams.type_v = kvDtype.ggmlType
        }
        let threads = Self.performanceCoreCount()
        contextParams.n_threads = threads
        contextParams.n_threads_batch = threads
        contextParams.no_perf = true
        guard let context = llama_init_from_model(model.pointer, contextParams) else {
            throw LlamaError.contextFailed
        }

        self.modelRef = model
        self.context = context
        self.contextLength = contextLength
        self.kvDtype = kvDtype
        batch = llama_batch_init(batchCapacity, 0, 1)
    }

    /// Uses Apple Silicon performance cores so CPU ops don't spill onto slow efficiency cores.
    private static func performanceCoreCount() -> Int32 {
        var perfCores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &perfCores, &size, nil, 0) == 0, perfCores > 0 {
            return min(8, max(2, perfCores))
        }
        return Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
    }

    deinit {
        llama_batch_free(batch)
        llama_free(context)
        malloc_zone_pressure_relief(nil, 0)
    }

    // MARK: Text

    func tokenize(_ text: String, addSpecial: Bool) throws -> [llama_token] {
        try modelRef.tokenize(text, addSpecial: addSpecial)
    }

    func detokenize(_ tokens: [llama_token]) -> String {
        modelRef.detokenize(tokens)
    }

    func applyTemplate(_ messages: [ChatMessage], addAssistant: Bool) throws -> String {
        try modelRef.applyTemplate(messages, addAssistant: addAssistant)
    }

    // MARK: Evaluation

    /// Evaluates `tokens` starting at `position` in sequence 0. Logits are kept for every token
    /// when `allLogits` is set (verification, capped at `maxLogitBatch` so one `llama_decode`
    /// keeps all output logits alive), otherwise only for the last token.
    func decode(_ tokens: [llama_token], at position: Int, allLogits: Bool) throws {
        guard !tokens.isEmpty else { return }
        if allLogits {
            precondition(
                tokens.count <= Self.maxLogitBatch,
                "allLogits batch \(tokens.count) exceeds maxLogitBatch \(Self.maxLogitBatch)"
            )
        }
        var offset = 0
        while offset < tokens.count {
            let count = min(Int(batchCapacity), tokens.count - offset)
            batch.n_tokens = Int32(count)
            for i in 0..<count {
                batch.token[i] = tokens[offset + i]
                batch.pos[i] = llama_pos(position + offset + i)
                batch.n_seq_id[i] = 1
                batch.seq_id[i]![0] = 0
                batch.logits[i] = (allLogits || offset + i == tokens.count - 1) ? 1 : 0
            }
            let result = llama_decode(context, batch)
            guard result == 0 else { throw LlamaError.decodeFailed(result) }
            offset += count
        }
    }

    /// Most likely next token after the `index`-th output of the last decode (-1 = last).
    /// Throws if logits are missing rather than silently returning EOS.
    func argmax(at index: Int32) throws -> llama_token {
        guard let logits = llama_get_logits_ith(context, index) else {
            throw LlamaError.missingLogits(index)
        }
        var maxValue: Float = 0
        var maxIndex: vDSP_Length = 0
        vDSP_maxvi(logits, 1, &maxValue, &maxIndex, vDSP_Length(modelRef.vocabSize))
        return llama_token(maxIndex)
    }

    func removeTokens(from position: Int) throws {
        guard llama_memory_seq_rm(llama_get_memory(context), 0, llama_pos(position), -1) else {
            throw LlamaError.cacheTrimFailed
        }
    }

    func clearMemory() {
        llama_memory_clear(llama_get_memory(context), false)
    }

    func isEndOfGeneration(_ token: llama_token) -> Bool {
        modelRef.isEndOfGeneration(token)
    }

    // MARK: Sequence KV State Serialization

    /// Saves sequence 0's KV state and associated tokens to `url`. Returns bytes written, or 0 on failure.
    func saveSequenceState(to url: URL, tokens: [llama_token]) -> Int {
        tokens.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            return Int(llama_state_seq_save_file(context, url.path, 0, base, buffer.count))
        }
    }

    /// Restores sequence 0's KV state from `url` and returns the stored tokens on success.
    func loadSequenceState(from url: URL, expectedTokenCount: Int) -> [llama_token]? {
        guard expectedTokenCount > 0 else { return nil }
        var loaded = [llama_token](repeating: 0, count: expectedTokenCount)
        var actualCount: Int = 0
        let bytesRead = loaded.withUnsafeMutableBufferPointer { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return Int(
                llama_state_seq_load_file(
                    context, url.path, 0, base, buffer.count, &actualCount
                )
            )
        }
        guard bytesRead > 0, actualCount == expectedTokenCount else { return nil }
        return loaded
    }
}

extension LlamaSession {
    /// Generates after a prompt already in the cache, whose last token predicted `first`.
    func generate(
        first: llama_token,
        position: Int,
        source: [llama_token],
        verifiedPrefix: [llama_token] = [],
        prefixChunkSize: Int = 32,
        maxTokens: Int,
        speculative: Bool,
        drafter: PromptLookupDrafter = PromptLookupDrafter(),
        isCancelled: () -> Bool = { false }
    ) throws -> (tokens: [llama_token], stats: DecodeStats) {
        var greedy = LlamaGreedyModel(session: self)
        return try SpeculativeDecoder.generate(
            model: &greedy,
            next: first,
            position: position,
            source: source,
            verifiedPrefix: verifiedPrefix,
            prefixChunkSize: min(prefixChunkSize, Self.maxLogitBatch - 1),
            maxTokens: maxTokens,
            speculative: speculative,
            drafter: drafter,
            isCancelled: isCancelled
        )
    }
}

/// Adapts a session to the decoder in QuietypeCore.
struct LlamaGreedyModel: GreedyLanguageModel {
    let session: LlamaSession

    mutating func evaluate(_ tokens: [llama_token], at position: Int) throws -> [llama_token] {
        try session.decode(tokens, at: position, allLogits: true)
        return try (0..<tokens.count).map { try session.argmax(at: Int32($0)) }
    }

    mutating func truncate(from position: Int) throws {
        try session.removeTokens(from: position)
    }

    func isEndOfGeneration(_ token: llama_token) -> Bool {
        session.isEndOfGeneration(token)
    }
}
