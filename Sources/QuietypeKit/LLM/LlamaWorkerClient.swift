import Darwin
import Foundation
import QuietypeCore
import os

public enum LlamaWorkerError: Error, LocalizedError, CustomStringConvertible {
    case workerExited(Int32)
    case protocolError(String)
    case remoteError(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case let .workerExited(code):
            return "cleanup worker exited unexpectedly (status \(code))"
        case let .protocolError(detail):
            return "cleanup worker communication failed (\(detail))"
        case let .remoteError(message):
            return message
        }
    }
}

/// Out-of-process client driving `quietype-llm` over private stdin/stdout JSON-lines pipes.
///
/// Running `llama.framework` in a child process means `evictContext()` reclaims ~466 MB in Warm
/// Standby while `shutdown()` terminates the worker completely in Deep Idle, returning 100% of
/// Metal shader libraries and heap fragmentation to macOS.
public final class LlamaWorkerClient: CleanupEngine, @unchecked Sendable {
    public let model: CleanupModel
    public let loadMetrics: LlamaCleaner.LoadMetrics
    public let batchCostRatio: Double
    public let prefixVerifyCostRatio: Double
    public let calibratedMaxDraft: Int
    public let expectedSpeculativeSpeedup: Double
    public var speculationPaysOff: Bool { expectedSpeculativeSpeedup > 1.15 }
    public var workerPID: Int32 { process.processIdentifier }

    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let writeQueue = DispatchQueue(label: "quietype.llm.worker.write", qos: .userInitiated)
    private let encoder = JSONEncoder()

    private struct State {
        var nextID: UInt64 = 1
        var pending: [UInt64: CheckedContinuation<LlamaWorkerWire.Payload, Error>] = [:]
        var closed = false
        var terminationStatus: Int32 = 0
        var speculative = true
        var residency: LlamaCleaner.Residency = .hot
        var lastStats = LlamaCleaner.Stats()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public var speculative: Bool {
        get { state.withLock { $0.speculative } }
        set {
            state.withLock { $0.speculative = newValue }
            fireAndForget(.setSpeculative(newValue))
        }
    }

    public var residency: LlamaCleaner.Residency {
        state.withLock { $0.residency }
    }

    public var lastStats: LlamaCleaner.Stats {
        state.withLock { $0.lastStats }
    }

    public static func launch(
        workerURL: URL,
        model: CleanupModel,
        path: URL,
        gpuLayers: Int32? = nil,
        contextLength: Int = LlamaCleaner.defaultContextLength,
        kvDtype: LlamaKVDtype = .fromEnvironment(),
        prefixCache: LlamaPrefixCache = .default
    ) async throws -> LlamaWorkerClient {
        let process = Process()
        process.executableURL = workerURL
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        if ProcessInfo.processInfo.environment["QUIETYPE_LLAMA_LOG"] == nil {
            process.standardError = FileHandle.nullDevice
        }
        try process.run()

        let transport = WorkerTransport(
            process: process,
            stdinHandle: stdinPipe.fileHandleForWriting,
            stdoutHandle: stdoutPipe.fileHandleForReading
        )
        do {
            let payload = try await transport.call(
                .load(
                    modelID: model.id,
                    path: path.path,
                    gpuLayers: gpuLayers,
                    contextLength: contextLength,
                    kvDtype: kvDtype.rawValue,
                    cacheDir: prefixCache.directory.path,
                    cacheEnabled: prefixCache.isEnabled
                )
            )
            guard case let .loaded(info) = payload else {
                transport.terminateNow()
                throw LlamaWorkerError.protocolError("unexpected load response")
            }
            return LlamaWorkerClient(model: model, transport: transport, info: info)
        } catch {
            transport.terminateNow()
            throw error
        }
    }

    private init(model: CleanupModel, transport: WorkerTransport, info: LlamaWorkerWire.LoadPayload) {
        self.model = model
        self.process = transport.process
        self.stdinHandle = transport.stdinHandle
        self.stdoutHandle = transport.stdoutHandle
        self.loadMetrics = info.loadMetrics
        self.batchCostRatio = info.batchCostRatio
        self.prefixVerifyCostRatio = info.prefixVerifyCostRatio
        self.calibratedMaxDraft = info.calibratedMaxDraft
        self.expectedSpeculativeSpeedup = info.expectedSpeculativeSpeedup
        transport.handOff(to: self)
    }

    deinit {
        terminateSync()
    }

    // MARK: - Lifecycle

    public func evictContext() async {
        do {
            _ = try await call(.evictContext)
            state.withLock { $0.residency = .warmStandby }
        } catch {
            // Worker already exited or failed.
        }
    }

    @discardableResult
    public func restoreContext() async throws -> Double {
        let payload = try await call(.restoreContext)
        guard case let .restored(seconds) = payload else {
            throw LlamaWorkerError.protocolError("unexpected restore response")
        }
        state.withLock { $0.residency = .hot }
        return seconds
    }

    public func warmUp(idleThreshold: Duration = .seconds(10)) {
        let parts = idleThreshold.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
        fireAndForget(.warmUp(idleThresholdSeconds: seconds))
    }

    public func makeTextGenerator(contextLength: Int = MeetingNotesPrompt.contextTokens) async throws -> TextGenerator {
        let id = UUID()
        _ = try await call(.createGenerator(id: id, contextLength: contextLength))
        return RemoteLlamaGenerator(client: self, id: id)
    }

    public func shutdown() async {
        if !state.withLock({ $0.closed }) {
            _ = try? await call(.shutdown)
        }
        terminateSync()
    }

    // MARK: - TextCleaner & StreamingTextCleaner

    public func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
    ) async throws -> String {
        try await clean(dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, hints: [])
    }

    public func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        hints: [DictionaryHint]
    ) async throws -> String {
        let payload = try await call(
            .clean(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, hints: hints
            )
        )
        guard case let .cleaned(text, stats) = payload else {
            throw LlamaWorkerError.protocolError("unexpected clean response")
        }
        state.withLock {
            $0.residency = .hot
            $0.lastStats = stats.toStats()
        }
        return text
    }

    public func complete(
        userContent: String,
        speculative: Bool? = nil,
        verifiedPrefixText: String? = nil
    ) async throws -> (text: String, stats: LlamaCleaner.Stats) {
        let payload = try await call(
            .complete(userContent: userContent, speculative: speculative, verifiedPrefixText: verifiedPrefixText)
        )
        guard case let .cleaned(text, statsPayload) = payload else {
            throw LlamaWorkerError.protocolError("unexpected complete response")
        }
        let stats = statsPayload.toStats()
        state.withLock {
            $0.residency = .hot
            $0.lastStats = stats
        }
        return (text, stats)
    }

    public func warmPrefill(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool, sessionID: UUID
    ) async throws {
        _ = try await call(
            .warmPrefill(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID
            )
        )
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
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> WarmCleanResult {
        let payload = try await call(
            .warmClean(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimTail: verbatimTail, hints: hints
            )
        )
        guard case let .warmCleaned(text, completed, stats) = payload else {
            throw LlamaWorkerError.protocolError("unexpected warmClean response")
        }
        state.withLock {
            $0.residency = .hot
            $0.lastStats = stats.toStats()
        }
        return WarmCleanResult(text: text, completed: completed)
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
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?, hints: [DictionaryHint]
    ) async throws -> String {
        let payload = try await call(
            .cleanFinal(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail, hints: hints
            )
        )
        guard case let .cleaned(text, stats) = payload else {
            throw LlamaWorkerError.protocolError("unexpected cleanFinal response")
        }
        state.withLock {
            $0.residency = .hot
            $0.lastStats = stats.toStats()
        }
        return text
    }

    public func preempt(sessionID: UUID) {
        fireAndForget(.preempt(sessionID: sessionID))
    }

    // MARK: - Internal RPC

    fileprivate func generate(generatorID: UUID, messages: [ChatMessage], maxTokens: Int) async throws -> String {
        let payload = try await call(.generate(generatorID: generatorID, messages: messages, maxTokens: maxTokens))
        guard case let .generated(text) = payload else {
            throw LlamaWorkerError.protocolError("unexpected generate response")
        }
        return text
    }

    fileprivate func releaseGenerator(id: UUID) {
        fireAndForget(.releaseGenerator(id: id))
    }

    private func call(_ method: LlamaWorkerWire.Method) async throws -> LlamaWorkerWire.Payload {
        try await withCheckedThrowingContinuation { continuation in
            let requestID: UInt64? = state.withLock { st in
                if st.closed {
                    return nil
                }
                let id = st.nextID
                st.nextID &+= 1
                st.pending[id] = continuation
                return id
            }
            guard let requestID else {
                let status = state.withLock { $0.terminationStatus }
                continuation.resume(throwing: LlamaWorkerError.workerExited(status))
                return
            }
            sendRequest(LlamaWorkerWire.Request(id: requestID, method: method))
        }
    }

    private func fireAndForget(_ method: LlamaWorkerWire.Method) {
        guard !state.withLock({ $0.closed }) else { return }
        sendRequest(LlamaWorkerWire.Request(id: 0, method: method))
    }

    private func sendRequest(_ request: LlamaWorkerWire.Request) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            do {
                var data = try self.encoder.encode(request)
                data.append(0x0A)
                try self.stdinHandle.write(contentsOf: data)
            } catch {
                self.failAllPending(with: error)
            }
        }
    }

    fileprivate func handleResponse(_ response: LlamaWorkerWire.Response) {
        guard response.id != 0 else { return }
        let continuation: CheckedContinuation<LlamaWorkerWire.Payload, Error>? = state.withLock { st in
            st.pending.removeValue(forKey: response.id)
        }
        guard let continuation else { return }
        if let error = response.error {
            continuation.resume(throwing: LlamaWorkerError.remoteError(error))
        } else if let result = response.result {
            continuation.resume(returning: result)
        } else {
            continuation.resume(throwing: LlamaWorkerError.protocolError("empty response"))
        }
    }

    fileprivate func handleEOF() {
        if process.isRunning {
            process.waitUntilExit()
        }
        let status = process.isRunning ? -1 : process.terminationStatus
        failAllPending(with: LlamaWorkerError.workerExited(status), status: status)
    }

    private func failAllPending(with error: Error, status: Int32 = -1) {
        let continuations: [CheckedContinuation<LlamaWorkerWire.Payload, Error>] = state.withLock { st in
            st.closed = true
            st.terminationStatus = status
            let values = Array(st.pending.values)
            st.pending.removeAll()
            return values
        }
        for continuation in continuations {
            continuation.resume(throwing: error)
        }
    }

    private func terminateSync() {
        let wasClosed = state.withLock { st -> Bool in
            let prev = st.closed
            st.closed = true
            return prev
        }
        if !wasClosed {
            try? stdinHandle.close()
        }
        if process.isRunning {
            process.terminate()
        }
        failAllPending(with: LlamaWorkerError.workerExited(0), status: 0)
    }
}

/// Meeting-notes generator backed by the active `LlamaWorkerClient`.
private final class RemoteLlamaGenerator: TextGenerator, @unchecked Sendable {
    private let client: LlamaWorkerClient
    private let id: UUID

    init(client: LlamaWorkerClient, id: UUID) {
        self.client = client
        self.id = id
    }

    deinit {
        client.releaseGenerator(id: id)
    }

    func generate(_ messages: [ChatMessage], maxTokens: Int) async throws -> String {
        try await client.generate(generatorID: id, messages: messages, maxTokens: maxTokens)
    }
}

/// Bootstraps the initial `load` handshake on a freshly spawned worker and then hands the reader
/// loop over to `LlamaWorkerClient`.
private final class WorkerTransport: @unchecked Sendable {
    let process: Process
    let stdinHandle: FileHandle
    let stdoutHandle: FileHandle

    private let lock = NSLock()
    private var client: LlamaWorkerClient?
    private var handshakeContinuation: CheckedContinuation<LlamaWorkerWire.Payload, Error>?
    private var handshakeDone = false
    private var readerThread: Thread?

    init(process: Process, stdinHandle: FileHandle, stdoutHandle: FileHandle) {
        self.process = process
        self.stdinHandle = stdinHandle
        self.stdoutHandle = stdoutHandle
        startReader()
    }

    func call(_ method: LlamaWorkerWire.Method) async throws -> LlamaWorkerWire.Payload {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            handshakeContinuation = continuation
            lock.unlock()

            do {
                var data = try JSONEncoder().encode(LlamaWorkerWire.Request(id: 1, method: method))
                data.append(0x0A)
                try stdinHandle.write(contentsOf: data)
            } catch {
                finishHandshake(.failure(error))
            }
        }
    }

    func handOff(to client: LlamaWorkerClient) {
        lock.lock()
        self.client = client
        lock.unlock()
    }

    func terminateNow() {
        try? stdinHandle.close()
        if process.isRunning { process.terminate() }
    }

    private func finishHandshake(_ result: Result<LlamaWorkerWire.Payload, Error>) {
        lock.lock()
        handshakeDone = true
        let continuation = handshakeContinuation
        handshakeContinuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }

    private func startReader() {
        let fd = stdoutHandle.fileDescriptor
        let thread = Thread { [self] in
            let decoder = JSONDecoder()
            var buffer = Data()
            var scratch = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = Darwin.read(fd, &scratch, scratch.count)
                if count < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if count == 0 { break }
                buffer.append(scratch, count: count)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    guard !line.isEmpty else { continue }
                    guard let response = try? decoder.decode(LlamaWorkerWire.Response.self, from: line) else {
                        continue
                    }
                    lock.lock()
                    let currentClient = client
                    let isHandshake = !handshakeDone
                    lock.unlock()
                    if isHandshake {
                        if let error = response.error {
                            finishHandshake(.failure(LlamaWorkerError.remoteError(error)))
                        } else if let result = response.result {
                            finishHandshake(.success(result))
                        } else {
                            finishHandshake(.failure(LlamaWorkerError.protocolError("empty handshake")))
                        }
                    } else {
                        currentClient?.handleResponse(response)
                    }
                }
            }
            lock.lock()
            let currentClient = client
            let isHandshake = !handshakeDone
            lock.unlock()
            if isHandshake {
                let status = process.isRunning ? -1 : process.terminationStatus
                finishHandshake(.failure(LlamaWorkerError.workerExited(status)))
            } else {
                currentClient?.handleEOF()
            }
        }
        thread.name = "quietype.llm.worker.read"
        thread.qualityOfService = .userInitiated
        readerThread = thread
        thread.start()
    }
}
