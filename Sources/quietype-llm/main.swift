import Darwin
import Foundation
import QuietypeCore
import QuietypeKit
import os

/// Dedicated out-of-process LLM worker for Quietype.
///
/// Hosts `LlamaCleaner` (and `LlamaGenerator` for meeting notes) behind a simple newline-delimited
/// JSON-RPC protocol over stdin/stdout so terminating this process in Deep Idle reclaims 100% of
/// `llama.framework`'s Metal shader libraries and libmalloc arenas back to macOS.
final class WorkerHost: @unchecked Sendable {
    private let responseHandle: FileHandle
    private let writeQueue = DispatchQueue(label: "quietype.llm.reply", qos: .userInitiated)
    private let encoder = JSONEncoder()
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var cleaner: LlamaCleaner?
        var generators: [UUID: LlamaGenerator] = [:]
    }

    init(responseHandle: FileHandle) {
        self.responseHandle = responseHandle
    }

    func run() {
        let decoder = JSONDecoder()
        var buffer = Data()
        var scratch = [UInt8](repeating: 0, count: 65_536)

        while true {
            let count = Darwin.read(STDIN_FILENO, &scratch, scratch.count)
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
                guard let request = try? decoder.decode(LlamaWorkerWire.Request.self, from: line) else {
                    continue
                }
                if case .shutdown = request.method {
                    stateLock.withLock {
                        $0.generators.removeAll()
                        $0.cleaner = nil
                    }
                    send(LlamaWorkerWire.Response(id: request.id, result: .ok))
                    writeQueue.sync {}
                    return
                }
                if case let .preempt(sessionID) = request.method {
                    // Preempt runs immediately off-queue so it interrupts in-flight warmClean passes.
                    let cleaner = stateLock.withLock { $0.cleaner }
                    cleaner?.preempt(sessionID: sessionID)
                    continue
                }
                if case let .setSpeculative(enabled) = request.method {
                    let cleaner = stateLock.withLock { $0.cleaner }
                    cleaner?.speculative = enabled
                    continue
                }
                if case let .warmUp(idleThresholdSeconds) = request.method {
                    let cleaner = stateLock.withLock { $0.cleaner }
                    cleaner?.warmUp(idleThreshold: .seconds(idleThresholdSeconds))
                    continue
                }
                if case let .releaseGenerator(id) = request.method {
                    stateLock.withLock { _ = $0.generators.removeValue(forKey: id) }
                    continue
                }

                Task.detached(priority: .userInitiated) { [self] in
                    await handleAsync(request)
                }
            }
        }

        // Parent closed stdin (or exited); clean up Metal residency sets before exiting.
        stateLock.withLock {
            $0.generators.removeAll()
            $0.cleaner = nil
        }
    }

    private func handleAsync(_ request: LlamaWorkerWire.Request) async {
        do {
            let payload = try await dispatch(request.method)
            if request.id != 0 {
                send(LlamaWorkerWire.Response(id: request.id, result: payload))
            }
        } catch {
            if request.id != 0 {
                send(LlamaWorkerWire.Response(id: request.id, error: error.localizedDescription))
            }
        }
    }

    private func dispatch(_ method: LlamaWorkerWire.Method) async throws -> LlamaWorkerWire.Payload {
        switch method {
        case let .load(modelID, path, gpuLayers, contextLength, kvDtypeRaw, cacheDir, cacheEnabled):
            let model = CleanupModel.with(id: modelID) ?? .qwen3_4B
            let kvDtype = LlamaKVDtype(rawValue: kvDtypeRaw) ?? .f16
            let cache = LlamaPrefixCache(directory: URL(fileURLWithPath: cacheDir), isEnabled: cacheEnabled)
            let cleaner = try await LlamaCleaner.load(
                model,
                path: URL(fileURLWithPath: path),
                gpuLayers: gpuLayers,
                contextLength: contextLength,
                kvDtype: kvDtype,
                prefixCache: cache
            )
            stateLock.withLock { $0.cleaner = cleaner }
            return .loaded(
                LlamaWorkerWire.LoadPayload(
                    loadMetrics: cleaner.loadMetrics,
                    batchCostRatio: cleaner.batchCostRatio,
                    prefixVerifyCostRatio: cleaner.prefixVerifyCostRatio,
                    calibratedMaxDraft: cleaner.calibratedMaxDraft,
                    expectedSpeculativeSpeedup: cleaner.expectedSpeculativeSpeedup
                )
            )

        case .evictContext:
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else { return .ok }
            await cleaner.evictContext()
            return .ok

        case .restoreContext:
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let seconds = try await cleaner.restoreContext()
            return .restored(seconds: seconds)

        case let .clean(dictation, style, vocabulary, removeFillers, hints):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let text = try await cleaner.clean(
                dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, hints: hints
            )
            return .cleaned(text: text, stats: LlamaWorkerWire.StatsPayload(from: cleaner.lastStats))

        case let .complete(userContent, speculative, verifiedPrefixText):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let (text, stats) = try await cleaner.complete(
                userContent: userContent, speculative: speculative, verifiedPrefixText: verifiedPrefixText
            )
            return .cleaned(text: text, stats: LlamaWorkerWire.StatsPayload(from: stats))

        case let .warmPrefill(dictation, style, vocabulary, removeFillers, sessionID):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else { return .ok }
            try await cleaner.warmPrefill(
                dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers, sessionID: sessionID
            )
            return .ok

        case let .warmClean(dictation, style, vocabulary, removeFillers, sessionID, verbatimTail, hints):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let result = try await cleaner.warmClean(
                dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimTail: verbatimTail, hints: hints
            )
            return .warmCleaned(
                text: result.text,
                completed: result.completed,
                stats: LlamaWorkerWire.StatsPayload(from: cleaner.lastStats)
            )

        case let .cleanFinal(
            dictation, style, vocabulary, removeFillers, sessionID, verbatimPrefix, verbatimTail, hints):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let text = try await cleaner.cleanFinal(
                dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail, hints: hints
            )
            return .cleaned(text: text, stats: LlamaWorkerWire.StatsPayload(from: cleaner.lastStats))

        case let .createGenerator(id, contextLength):
            guard let cleaner = stateLock.withLock({ $0.cleaner }) else {
                throw LlamaError.contextFailed
            }
            let generator = try await cleaner.makeGenerator(contextLength: contextLength)
            stateLock.withLock { $0.generators[id] = generator }
            return .ok

        case let .generate(generatorID, messages, maxTokens):
            guard let generator = stateLock.withLock({ $0.generators[generatorID] }) else {
                throw LlamaError.contextFailed
            }
            let text = try await generator.generate(messages, maxTokens: maxTokens)
            return .generated(text: text)

        case .warmUp, .setSpeculative, .preempt, .releaseGenerator, .shutdown:
            return .ok
        }
    }

    private func send(_ response: LlamaWorkerWire.Response) {
        writeQueue.async { [self] in
            guard var data = try? encoder.encode(response) else { return }
            data.append(0x0A)
            try? responseHandle.write(contentsOf: data)
        }
    }
}

// Duplicate stdout onto a private FD for JSON-RPC replies and redirect stdout to stderr so no
// C library log output can ever corrupt the protocol stream.
let replyFD = dup(STDOUT_FILENO)
dup2(STDERR_FILENO, STDOUT_FILENO)
let replyHandle = FileHandle(fileDescriptor: replyFD, closeOnDealloc: true)

let host = WorkerHost(responseHandle: replyHandle)
host.run()
exit(0)
