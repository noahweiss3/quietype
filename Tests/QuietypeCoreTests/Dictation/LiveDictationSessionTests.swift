import Foundation
import XCTest

@testable import QuietypeCore

final class LiveDictationSessionTests: XCTestCase {
    private struct SampleError: Error, LocalizedError {
        var errorDescription: String? { "boom" }
    }

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                enqueue(continuation)
            }
        }

        func open() {
            let toResume: [CheckedContinuation<Void, Never>]
            lock.lock()
            opened = true
            toResume = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in toResume { waiter.resume() }
        }

        private func enqueue(_ continuation: CheckedContinuation<Void, Never>) {
            var resumeNow = false
            lock.lock()
            if opened {
                resumeNow = true
            } else {
                waiters.append(continuation)
            }
            lock.unlock()
            if resumeNow { continuation.resume() }
        }
    }

    private final class MockStreamingCleaner: StreamingTextCleaner, @unchecked Sendable {
        struct PrefillCall: Equatable, Sendable {
            var dictation: String
            var style: WritingStyle
            var vocabulary: [String]
            var removeFillers: Bool
            var sessionID: UUID
        }

        struct WarmCleanCall: Equatable, Sendable {
            var dictation: String
            var style: WritingStyle
            var vocabulary: [String]
            var removeFillers: Bool
            var sessionID: UUID
            var verbatimTail: String?
        }

        struct CleanFinalCall: Equatable, Sendable {
            var dictation: String
            var style: WritingStyle
            var vocabulary: [String]
            var removeFillers: Bool
            var sessionID: UUID
            var verbatimPrefix: String?
            var verbatimTail: String?
        }

        private let lock = NSLock()
        private var _prefillCalls: [PrefillCall] = []
        private var _warmCleanCalls: [WarmCleanCall] = []
        private var _cleanFinalCalls: [CleanFinalCall] = []
        private var _plainCleanCalls: [String] = []
        private var _preemptedSessions: [UUID] = []

        private let onWarmPrefill: (@Sendable (PrefillCall) async throws -> Void)?
        private let onWarmClean: (@Sendable (WarmCleanCall) async throws -> WarmCleanResult)?
        private let onCleanFinal: (@Sendable (CleanFinalCall) async throws -> String)?
        private let onPreempt: (@Sendable (UUID) -> Void)?

        init(
            onWarmPrefill: (@Sendable (PrefillCall) async throws -> Void)? = nil,
            onWarmClean: (@Sendable (WarmCleanCall) async throws -> WarmCleanResult)? = nil,
            onCleanFinal: (@Sendable (CleanFinalCall) async throws -> String)? = nil,
            onPreempt: (@Sendable (UUID) -> Void)? = nil
        ) {
            self.onWarmPrefill = onWarmPrefill
            self.onWarmClean = onWarmClean
            self.onCleanFinal = onCleanFinal
            self.onPreempt = onPreempt
        }

        var prefillCalls: [PrefillCall] { withLock { _prefillCalls } }
        var warmCleanCalls: [WarmCleanCall] { withLock { _warmCleanCalls } }
        var cleanFinalCalls: [CleanFinalCall] { withLock { _cleanFinalCalls } }
        var plainCleanCalls: [String] { withLock { _plainCleanCalls } }
        var preemptedSessions: [UUID] { withLock { _preemptedSessions } }

        func clean(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
        ) async throws -> String {
            recordPlainClean(dictation)
            if let onCleanFinal {
                return try await onCleanFinal(
                    CleanFinalCall(
                        dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                        sessionID: UUID(), verbatimPrefix: nil, verbatimTail: nil
                    )
                )
            }
            return dictation
        }

        func warmPrefill(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool, sessionID: UUID
        ) async throws {
            let call = PrefillCall(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID
            )
            recordPrefill(call)
            if let onWarmPrefill { try await onWarmPrefill(call) }
        }

        func warmClean(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
            sessionID: UUID, verbatimTail: String?
        ) async throws -> WarmCleanResult {
            let call = WarmCleanCall(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimTail: verbatimTail
            )
            recordWarmClean(call)
            if let onWarmClean { return try await onWarmClean(call) }
            return WarmCleanResult(text: dictation, completed: true)
        }

        func cleanFinal(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
            sessionID: UUID, verbatimPrefix: String?, verbatimTail: String?
        ) async throws -> String {
            let call = CleanFinalCall(
                dictation: dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers,
                sessionID: sessionID, verbatimPrefix: verbatimPrefix, verbatimTail: verbatimTail
            )
            recordCleanFinal(call)
            if let onCleanFinal { return try await onCleanFinal(call) }
            return dictation
        }

        func preempt(sessionID: UUID) {
            recordPreempt(sessionID)
            onPreempt?(sessionID)
        }

        private func recordPrefill(_ call: PrefillCall) {
            lock.lock()
            _prefillCalls.append(call)
            lock.unlock()
        }

        private func recordWarmClean(_ call: WarmCleanCall) {
            lock.lock()
            _warmCleanCalls.append(call)
            lock.unlock()
        }

        private func recordCleanFinal(_ call: CleanFinalCall) {
            lock.lock()
            _cleanFinalCalls.append(call)
            lock.unlock()
        }

        private func recordPlainClean(_ dictation: String) {
            lock.lock()
            _plainCleanCalls.append(dictation)
            lock.unlock()
        }

        private func recordPreempt(_ sessionID: UUID) {
            lock.lock()
            _preemptedSessions.append(sessionID)
            lock.unlock()
        }

        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    private struct PlainCleaner: TextCleaner {
        let output: String
        func clean(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
        ) async throws -> String { output }
    }

    // MARK: - Keeping fillers

    func testKeepingFillersStaysOnTheRulesPathWhenFillersAreTheOnlyCue() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(
            cleaner: cleaner, context: DictationContext(mode: .smart, removeFillers: false)
        )
        session.enqueue(LiveTranscription.Segment(index: 0, text: "Um, I like it, you know."))
        await session.waitUntilIdle()
        let result = await session.finish(finalRaw: "Um, I like it, you know. Uh, see you at noon.")

        XCTAssertEqual(result.path, .rules)
        XCTAssertEqual(result.text, "Um, I like it, you know. Uh, see you at noon. ")
        XCTAssertEqual(cleaner.prefillCalls.map(\.dictation), ["Um, I like it, you know."])
        XCTAssertEqual(cleaner.prefillCalls.map(\.removeFillers), [false])
        XCTAssertTrue(cleaner.warmCleanCalls.isEmpty)
        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
    }

    func testKeepingFillersReachesTheWarmAndFinalCleanups() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(
            cleaner: cleaner, context: DictationContext(mode: .smart, removeFillers: false), warmCleanMinNewWords: 0
        )
        session.enqueue(LiveTranscription.Segment(index: 0, text: "Um, let's meet at 3, no wait, 4."))
        await session.waitUntilIdle()
        _ = await session.finish(finalRaw: "Um, let's meet at 3, no wait, 4. Uh, it is nice, you know.")

        XCTAssertEqual(cleaner.warmCleanCalls.map(\.dictation), ["Um, let's meet at 3, no wait, 4."])
        XCTAssertEqual(cleaner.warmCleanCalls.map(\.removeFillers), [false])
        XCTAssertEqual(cleaner.cleanFinalCalls.map(\.removeFillers), [false])
        // "you know" is no cue here, so the new words count as a tail to copy as is.
        XCTAssertEqual(cleaner.cleanFinalCalls.map(\.verbatimTail), ["Uh, it is nice, you know."])
    }

    func testAWarmCleanupWithTheOtherFillerSettingIsNotReused() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))
        // No "um" in it, so the rules text is the same either way and only the setting differs.
        let raw = "Let's meet at 3, no wait, 4, you know."
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await session.waitUntilIdle()
        _ = await session.finish(finalRaw: raw, context: DictationContext(mode: .smart, removeFillers: false))

        XCTAssertEqual(cleaner.warmCleanCalls.map(\.removeFillers), [true])
        XCTAssertEqual(cleaner.cleanFinalCalls.map(\.removeFillers), [false])
    }

    func testKeepingFillersIsPassedToAPlainCleaner() async {
        final class Recorder: TextCleaner, @unchecked Sendable {
            var removeFillers: [Bool] = []
            func clean(
                _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
            ) async throws -> String {
                self.removeFillers.append(removeFillers)
                return dictation
            }
        }
        let cleaner = Recorder()
        let session = LiveDictationSession(
            cleaner: cleaner, context: DictationContext(mode: .always, removeFillers: false)
        )
        _ = await session.finish(finalRaw: "Um, hello.")
        XCTAssertEqual(cleaner.removeFillers, [false])
    }

    func testTheShorterStreamingSignaturesRemoveFillers() async throws {
        let cleaner = MockStreamingCleaner()
        let id = UUID()
        try await cleaner.warmPrefill("Hi.", style: .standard, vocabulary: [], sessionID: id)
        _ = try await cleaner.warmClean("Hi.", style: .standard, vocabulary: [], sessionID: id, verbatimTail: nil)
        _ = try await cleaner.cleanFinal(
            "Hi.", style: .standard, vocabulary: [], sessionID: id, verbatimPrefix: nil, verbatimTail: nil
        )
        XCTAssertEqual(cleaner.prefillCalls.map(\.removeFillers), [true])
        XCTAssertEqual(cleaner.warmCleanCalls.map(\.removeFillers), [true])
        XCTAssertEqual(cleaner.cleanFinalCalls.map(\.removeFillers), [true])
    }

    // MARK: - Smart mode cue-free prefill

    func testSmartCueFreeSegmentsOnlyRunWarmPrefillAndReturnRulesResult() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is nice today."))
        await session.waitUntilIdle()

        session.enqueue(LiveTranscription.Segment(index: 1, text: "Bring the slides to the room."))
        await session.waitUntilIdle()

        let result = await session.finish(
            finalRaw: "The weather is nice today. Bring the slides to the room. Check the logs before lunch."
        )

        XCTAssertEqual(result.path, .rules)
        XCTAssertNil(result.llmSeconds)
        XCTAssertEqual(
            result.text,
            "The weather is nice today. Bring the slides to the room. Check the logs before lunch. "
        )
        XCTAssertEqual(
            cleaner.prefillCalls.map(\.dictation),
            [
                "The weather is nice today.",
                "The weather is nice today. Bring the slides to the room.",
            ])
        XCTAssertTrue(cleaner.warmCleanCalls.isEmpty)
        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
    }

    // MARK: - Early cue + plain tail

    func testEarlyCueFollowedByPlainTailPassesVerbatimTailToWarmCleanAndCleanFinal() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { call in
                let cleaned = call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
                return WarmCleanResult(text: cleaned, completed: true)
            },
            onCleanFinal: { call in
                call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
            }
        )
        let session = LiveDictationSession(
            cleaner: cleaner, context: DictationContext(mode: .smart), warmCleanMinNewWords: 0
        )

        session.enqueue(LiveTranscription.Segment(index: 0, text: "Let's meet at 3, no wait, 4 o'clock at the cafe."))
        await session.waitUntilIdle()

        session.enqueue(LiveTranscription.Segment(index: 1, text: "Bring the slides to the room."))
        await session.waitUntilIdle()

        let finalRaw =
            "Let's meet at 3, no wait, 4 o'clock at the cafe. "
            + "Bring the slides to the room. Check the logs before lunch."
        let result = await session.finish(finalRaw: finalRaw)

        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(
            result.text,
            "Let's meet at 4 o'clock at the cafe. Bring the slides to the room. Check the logs before lunch. "
        )
        XCTAssertTrue(cleaner.prefillCalls.isEmpty)
        XCTAssertEqual(cleaner.warmCleanCalls.count, 2)
        XCTAssertNil(cleaner.warmCleanCalls[0].verbatimTail)
        XCTAssertEqual(cleaner.warmCleanCalls[1].verbatimTail, "Bring the slides to the room.")

        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertNil(cleaner.cleanFinalCalls[0].verbatimPrefix)
        XCTAssertEqual(cleaner.cleanFinalCalls[0].verbatimTail, "Check the logs before lunch.")
    }

    // MARK: - Plain prefix + late cue

    func testPlainPrefixFollowedByLateCueRunsWarmPrefillThenPassesVerbatimPrefix() async {
        let cleaner = MockStreamingCleaner(
            onCleanFinal: { call in
                call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is nice today."))
        await session.waitUntilIdle()

        let finalRaw = "The weather is nice today. Let's meet at 3, no wait, 4 o'clock at the cafe."
        let result = await session.finish(finalRaw: finalRaw)

        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "The weather is nice today. Let's meet at 4 o'clock at the cafe. ")
        XCTAssertEqual(cleaner.prefillCalls.map(\.dictation), ["The weather is nice today."])
        XCTAssertTrue(cleaner.warmCleanCalls.isEmpty)
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertEqual(cleaner.cleanFinalCalls[0].verbatimPrefix, "The weather is nice today.")
        XCTAssertNil(cleaner.cleanFinalCalls[0].verbatimTail)
    }

    func testLateListCueSuppressesVerbatimPrefix() async {
        let cleaner = MockStreamingCleaner(
            onCleanFinal: { _ in
                "The weather is nice today.\nPacking list:\n- Passport\n- Charger"
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is nice today."))
        await session.waitUntilIdle()

        let finalRaw = "The weather is nice today. Packing list bullet point passport bullet point charger."
        let result = await session.finish(finalRaw: finalRaw)

        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertNil(cleaner.cleanFinalCalls[0].verbatimPrefix)
        XCTAssertNil(cleaner.cleanFinalCalls[0].verbatimTail)
    }

    // MARK: - Exact-match cache reuse & invalidation

    func testPauseBeforeReleaseReusesCompletedWarmOutputWithoutCallingCleanFinal() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                WarmCleanResult(text: "Let's meet at 4 o'clock at the cafe.", completed: true)
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        let raw = "Let's meet at 3, no wait, 4 o'clock at the cafe."
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await session.waitUntilIdle()

        let result = await session.finish(finalRaw: raw)

        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock at the cafe. ")
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
    }

    func testIncompleteWarmCleanIsNotReusedAsExactMatch() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                WarmCleanResult(text: "Let's meet at 4", completed: false)
            },
            onCleanFinal: { _ in
                "Let's meet at 4 o'clock at the cafe."
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        let raw = "Let's meet at 3, no wait, 4 o'clock at the cafe."
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await session.waitUntilIdle()

        let result = await session.finish(finalRaw: raw)

        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock at the cafe. ")
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
    }

    func testLateSnippetTriggerInvalidatesCachedWarmOutput() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                WarmCleanResult(text: "Let's meet at 4 o'clock, check my calendly", completed: true)
            },
            onCleanFinal: { _ in
                "Let's meet at 4 o'clock, check my calendly"
            }
        )
        let initialContext = DictationContext(mode: .smart)
        let session = LiveDictationSession(cleaner: cleaner, context: initialContext)

        let raw = "Let's meet at 3, no wait, 4 o'clock, check my calendly"
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await session.waitUntilIdle()

        let finalContext = DictationContext(
            mode: .smart,
            snippets: Snippets([Snippet(trigger: "my calendly", text: "https://cal.example/me")])
        )
        let result = await session.finish(finalRaw: raw, context: finalContext)

        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertEqual(cleaner.warmCleanCalls[0].vocabulary, [])
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertEqual(cleaner.cleanFinalCalls[0].vocabulary, ["my calendly"])
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.snippets, ["my calendly"])
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock, check https://cal.example/me ")
    }

    func testSnippetTriggerSpanningFinalTailPassesTriggerVocabularyToCleanFinal() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                WarmCleanResult(text: "Let's meet at 4 o'clock, send my", completed: true)
            },
            onCleanFinal: { _ in
                "Let's meet at 4 o'clock, send my calendly"
            }
        )
        let context = DictationContext(
            mode: .smart,
            snippets: Snippets([Snippet(trigger: "my calendly", text: "https://cal.example/me")])
        )
        let session = LiveDictationSession(cleaner: cleaner, context: context)

        session.enqueue(LiveTranscription.Segment(index: 0, text: "Let's meet at 3, no wait, 4 o'clock, send my"))
        await session.waitUntilIdle()

        let result = await session.finish(finalRaw: "Let's meet at 3, no wait, 4 o'clock, send my calendly")

        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertEqual(cleaner.warmCleanCalls[0].vocabulary, [])
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertEqual(cleaner.cleanFinalCalls[0].vocabulary, ["my calendly"])
        XCTAssertEqual(result.snippets, ["my calendly"])
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock, send https://cal.example/me ")
    }

    // MARK: - Preemption, cancel, and coalescing

    func testFinishPreemptsInFlightWarmCleanThenRunsCleanFinal() async {
        let started = AsyncGate()
        let release = AsyncGate()
        let sessionID = UUID()

        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                started.open()
                await release.wait()
                return WarmCleanResult(text: "Let's meet at", completed: false)
            },
            onCleanFinal: { _ in
                "Let's meet at 4 o'clock at the cafe. Bring the slides to the room."
            },
            onPreempt: { _ in
                release.open()
            }
        )
        let session = LiveDictationSession(id: sessionID, cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "Let's meet at 3, no wait, 4 o'clock at the cafe."))
        await started.wait()

        let result = await session.finish(
            finalRaw: "Let's meet at 3, no wait, 4 o'clock at the cafe. Bring the slides to the room."
        )

        XCTAssertEqual(cleaner.preemptedSessions, [sessionID])
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock at the cafe. Bring the slides to the room. ")
    }

    func testFinishReusesWarmCleanThatCompletesWhileDrainingConsumer() async {
        let started = AsyncGate()
        let release = AsyncGate()
        let sessionID = UUID()

        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                started.open()
                await release.wait()
                return WarmCleanResult(text: "Let's meet at 4 o'clock at the cafe.", completed: true)
            },
            onPreempt: { _ in
                release.open()
            }
        )
        let session = LiveDictationSession(id: sessionID, cleaner: cleaner, context: DictationContext(mode: .smart))

        let raw = "Let's meet at 3, no wait, 4 o'clock at the cafe."
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await started.wait()

        let result = await session.finish(finalRaw: raw)

        XCTAssertEqual(cleaner.preemptedSessions, [sessionID])
        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock at the cafe. ")
    }

    func testRulesFinishReturnsImmediatelyWithoutWaitingForStuckWarmPrefill() async {
        let started = AsyncGate()
        let release = AsyncGate()
        defer { release.open() }
        let sessionID = UUID()

        let cleaner = MockStreamingCleaner(
            onWarmPrefill: { _ in
                started.open()
                await release.wait()
            }
        )
        let session = LiveDictationSession(id: sessionID, cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is nice today."))
        await started.wait()

        // `release` stays closed; `!wantsLLM` must preempt fire-and-forget without blocking.
        let result = await session.finish(finalRaw: "The weather is nice today.")

        XCTAssertEqual(result.path, .rules)
        XCTAssertEqual(result.text, "The weather is nice today. ")
        XCTAssertEqual(cleaner.preemptedSessions, [sessionID])
    }

    func testCancelPreemptsInFlightWarmWork() async {
        let started = AsyncGate()
        let release = AsyncGate()
        let sessionID = UUID()

        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                started.open()
                await release.wait()
                return WarmCleanResult(text: "partial", completed: false)
            },
            onPreempt: { _ in
                release.open()
            }
        )
        let session = LiveDictationSession(id: sessionID, cleaner: cleaner, context: DictationContext(mode: .always))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The sun is out."))
        await started.wait()

        await session.cancel()
        XCTAssertEqual(cleaner.preemptedSessions, [sessionID])
    }

    func testBufferedSegmentsCoalesceWhileWarmPassIsBusy() async {
        let started = AsyncGate()
        let release = AsyncGate()

        let cleaner = MockStreamingCleaner(
            onWarmClean: { call in
                if call.dictation == "The sun is out." {
                    started.open()
                    await release.wait()
                }
                return WarmCleanResult(text: call.dictation, completed: true)
            }
        )
        let session = LiveDictationSession(
            cleaner: cleaner, context: DictationContext(mode: .always), warmCleanMinNewWords: 0
        )

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The sun is out."))
        await started.wait()

        session.enqueue(LiveTranscription.Segment(index: 1, text: "The breeze feels warm."))
        session.enqueue(LiveTranscription.Segment(index: 2, text: "The park looks quiet."))
        release.open()
        await session.waitUntilIdle()

        XCTAssertEqual(cleaner.warmCleanCalls.count, 2)
        XCTAssertEqual(cleaner.warmCleanCalls[0].dictation, "The sun is out.")
        XCTAssertEqual(
            cleaner.warmCleanCalls[1].dictation,
            "The sun is out. The breeze feels warm. The park looks quiet."
        )
        XCTAssertEqual(
            cleaner.warmCleanCalls[1].verbatimTail,
            "The breeze feels warm. The park looks quiet."
        )
    }

    // MARK: - Fallback and guard parity with DictationProcessor

    func testGuardRejectionAndFallbackMatchDictationProcessor() async {
        let raw = "I'll be late. Scratch that. I'll be on time."
        let rejectedOutput = "Sure! Here's a poem about the sea and the sky and everything in between."
        let context = DictationContext(
            style: .standard,
            mode: .smart,
            dictionary: PersonalDictionary(parsing: "Kubernetes\ncooper netties -> Kubernetes"),
            snippets: Snippets([Snippet(trigger: "my link", text: "https://example.com")])
        )

        let processor = DictationProcessor(cleaner: PlainCleaner(output: rejectedOutput))
        let expected = await processor.process(raw, context: context)

        let streamingCleaner = MockStreamingCleaner(onCleanFinal: { _ in rejectedOutput })
        let session = LiveDictationSession(cleaner: streamingCleaner, context: context)
        let actual = await session.finish(finalRaw: raw)

        XCTAssertEqual(actual.path, .llmRejected)
        XCTAssertEqual(actual.text, "I'll be on time. ")
        XCTAssertEqual(actual.raw, expected.raw)
        XCTAssertEqual(actual.text, expected.text)
        XCTAssertEqual(actual.path, expected.path)
        XCTAssertEqual(actual.note, expected.note)
        XCTAssertEqual(actual.snippets, expected.snippets)
    }

    func testCachedWarmOutputStillPassesThroughOutputGuardAndFallback() async {
        let raw = "I'll be late. Scratch that. I'll be on time."
        let rejectedOutput = "Sure! Here's a poem about the sea and the sky and everything in between."
        let cleaner = MockStreamingCleaner(
            onWarmClean: { _ in
                WarmCleanResult(text: rejectedOutput, completed: true)
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))
        session.enqueue(LiveTranscription.Segment(index: 0, text: raw))
        await session.waitUntilIdle()

        let result = await session.finish(finalRaw: raw)

        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
        XCTAssertEqual(result.path, .llmRejected)
        XCTAssertEqual(result.text, "I'll be on time. ")
    }

    func testCleanerErrorFallbackMatchesDictationProcessor() async {
        let raw = "I'll be late. Scratch that. I'll be on time."
        let context = DictationContext(mode: .smart, appendTrailingSpace: false)

        let processorCleaner = MockStreamingCleaner(onCleanFinal: { _ in throw SampleError() })
        let expected = await DictationProcessor(cleaner: processorCleaner).process(raw, context: context)

        let sessionCleaner = MockStreamingCleaner(onCleanFinal: { _ in throw SampleError() })
        let session = LiveDictationSession(cleaner: sessionCleaner, context: context)
        let actual = await session.finish(finalRaw: raw)

        XCTAssertEqual(actual.path, .llmRejected)
        XCTAssertEqual(actual.text, "I'll be on time.")
        XCTAssertEqual(actual.text, expected.text)
        XCTAssertEqual(actual.note, expected.note)
    }

    func testPlainTextCleanerFallbackMatchesDictationProcessor() async {
        let raw = "Let's check cooper netties at 3, no wait, 4 o'clock."
        let cleaned = "Let's check cooper netties at 4 o'clock."
        let context = DictationContext(
            style: .code,
            mode: .smart,
            dictionary: PersonalDictionary(parsing: "Kubernetes\ncooper netties -> Kubernetes")
        )

        let expected = await DictationProcessor(cleaner: PlainCleaner(output: cleaned)).process(raw, context: context)
        let session = LiveDictationSession(cleaner: PlainCleaner(output: cleaned), context: context)
        let actual = await session.finish(finalRaw: raw)

        XCTAssertEqual(actual.path, .llm)
        XCTAssertEqual(actual.text, "Let's check Kubernetes at 4 o'clock")
        XCTAssertEqual(actual.text, expected.text)
        XCTAssertEqual(actual.path, expected.path)
    }

    // MARK: - Warm-clean throttling and segment joining

    func testWarmCleanThrottlesSmallFollowUpSegmentsToWarmPrefillAndRefreshesAtThreshold() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { call in
                let cleaned = call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
                return WarmCleanResult(text: cleaned, completed: true)
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        let seg0 = "Let's meet at 3, no wait, 4 o'clock at the cafe."
        let seg1 = "Bring the slides to the room."
        let seg2 =
            "Check the logs before lunch and share the notes with everyone on the design team "
            + "before the afternoon review session starts."

        session.enqueue(LiveTranscription.Segment(index: 0, text: seg0))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertTrue(cleaner.prefillCalls.isEmpty)

        session.enqueue(LiveTranscription.Segment(index: 1, text: seg1))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertEqual(cleaner.prefillCalls.map(\.dictation), ["\(seg0) \(seg1)"])

        session.enqueue(LiveTranscription.Segment(index: 2, text: seg2))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 2)
        XCTAssertEqual(cleaner.warmCleanCalls[1].dictation, "\(seg0) \(seg1) \(seg2)")
        XCTAssertEqual(cleaner.warmCleanCalls[1].verbatimTail, "\(seg1) \(seg2)")
        XCTAssertEqual(cleaner.prefillCalls.count, 1)

        let result = await session.finish(finalRaw: "\(seg0) \(seg1) \(seg2)")
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(result.text, "Let's meet at 4 o'clock at the cafe. \(seg1) \(seg2) ")
        XCTAssertTrue(cleaner.cleanFinalCalls.isEmpty)
    }

    func testThrottledFollowUpKeepsCompletedWarmStateForFinishVerbatimTail() async {
        let cleaner = MockStreamingCleaner(
            onWarmClean: { call in
                let cleaned = call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
                return WarmCleanResult(text: cleaned, completed: true)
            },
            onCleanFinal: { call in
                call.dictation.replacingOccurrences(of: "3, no wait, 4", with: "4")
            }
        )
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        let seg0 = "Let's meet at 3, no wait, 4 o'clock at the cafe."
        let seg1 = "Bring the slides to the room."
        let seg2 = "Check the logs before lunch."

        session.enqueue(LiveTranscription.Segment(index: 0, text: seg0))
        await session.waitUntilIdle()

        session.enqueue(LiveTranscription.Segment(index: 1, text: seg1))
        await session.waitUntilIdle()

        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertEqual(cleaner.prefillCalls.map(\.dictation), ["\(seg0) \(seg1)"])

        let result = await session.finish(finalRaw: "\(seg0) \(seg1) \(seg2)")
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(cleaner.cleanFinalCalls.count, 1)
        XCTAssertNil(cleaner.cleanFinalCalls[0].verbatimPrefix)
        XCTAssertEqual(cleaner.cleanFinalCalls[0].verbatimTail, "\(seg1) \(seg2)")
    }

    func testWarmCleanIncreasesThresholdToFortyAtOneHundredWords() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .always))

        session.enqueue(LiveTranscription.Segment(index: 0, text: plainSentence(wordCount: 100)))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertTrue(cleaner.prefillCalls.isEmpty)

        session.enqueue(LiveTranscription.Segment(index: 1, text: plainSentence(wordCount: 30)))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)
        XCTAssertEqual(cleaner.prefillCalls.count, 1)

        session.enqueue(LiveTranscription.Segment(index: 2, text: plainSentence(wordCount: 10)))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 2)
        XCTAssertEqual(cleaner.prefillCalls.count, 1)
    }

    func testWarmCleanRunsImmediatelyWhenRetractionShortensText() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .always))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "I'll be late."))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 1)

        session.enqueue(LiveTranscription.Segment(index: 1, text: "Start over. Ready."))
        await session.waitUntilIdle()
        XCTAssertEqual(cleaner.warmCleanCalls.count, 2)
        XCTAssertEqual(cleaner.warmCleanCalls[1].dictation, "Ready.")
        XCTAssertTrue(cleaner.prefillCalls.isEmpty)
    }

    func testProcessBatchJoinsSegmentsWithoutStrayMidSentencePeriods() async {
        let cleaner = MockStreamingCleaner()
        let session = LiveDictationSession(cleaner: cleaner, context: DictationContext(mode: .smart))

        session.enqueue(LiveTranscription.Segment(index: 0, text: "Where the two lines."))
        await session.waitUntilIdle()

        session.enqueue(LiveTranscription.Segment(index: 1, text: "drop below the speech bubble."))
        await session.waitUntilIdle()

        session.enqueue(LiveTranscription.Segment(index: 2, text: "Next sentence stays separate."))
        await session.waitUntilIdle()

        XCTAssertEqual(
            cleaner.prefillCalls.map(\.dictation),
            [
                "Where the two lines.",
                "Where the two lines drop below the speech bubble.",
                "Where the two lines drop below the speech bubble. Next sentence stays separate.",
            ]
        )
    }

    private func plainSentence(wordCount: Int) -> String {
        let pool = ["green", "river", "stone", "cloud", "cedar", "glass", "paper", "trail", "maple", "harbor"]
        var words = (0..<wordCount).map { pool[$0 % pool.count] }
        if let first = words.first {
            words[0] = first.prefix(1).uppercased() + String(first.dropFirst())
        }
        return words.joined(separator: " ") + "."
    }

    // MARK: - CleanupPrompt.userContentPrefix

    func testUserContentPrefixMatchesOpeningOfUserContent() {
        for style in WritingStyle.allCases {
            for vocab in [[], ["Kubernetes", "Quietype"]] {
                let prefix = CleanupPrompt.userContentPrefix(
                    dictationPrefix: "Hello world", style: style, vocabulary: vocab
                )
                let full = CleanupPrompt.userContent(
                    dictation: "Hello world and more.", style: style, vocabulary: vocab
                )
                XCTAssertTrue(full.hasPrefix(prefix), "style=\(style) vocab=\(vocab)")
                XCTAssertEqual(
                    prefix + "</dictation>",
                    CleanupPrompt.userContent(dictation: "Hello world", style: style, vocabulary: vocab)
                )
            }
        }
    }

    // MARK: - Cue-driven lazy LLM wake-up

    func testCueDrivenWakeupDoesNotFireOnCleanSmartDictationWhenCleanerIsNil() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func increment() { lock.withLock { _count += 1 } }
        }
        let wakeups = Counter()
        let session = LiveDictationSession(
            cleaner: nil,
            context: DictationContext(mode: .smart, appendTrailingSpace: false),
            onNeedsLLM: { wakeups.increment() }
        )

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is sunny today."))
        session.enqueue(LiveTranscription.Segment(index: 1, text: "Let's walk to the park."))
        await session.waitUntilIdle()

        let result = await session.finish(finalRaw: "The weather is sunny today. Let's walk to the park.")
        XCTAssertEqual(result.path, .rules)
        XCTAssertEqual(wakeups.count, 0)
    }

    func testCueDrivenWakeupFiresOnceOnCueWhenCleanerIsNil() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func increment() { lock.withLock { _count += 1 } }
        }
        let wakeups = Counter()
        let session = LiveDictationSession(
            cleaner: nil,
            context: DictationContext(mode: .smart, appendTrailingSpace: false),
            onNeedsLLM: { wakeups.increment() }
        )

        session.enqueue(LiveTranscription.Segment(index: 0, text: "The weather is sunny today."))
        await session.waitUntilIdle()
        XCTAssertEqual(wakeups.count, 0)

        session.enqueue(LiveTranscription.Segment(index: 1, text: "Meet at 2, no wait, 3 PM."))
        await session.waitUntilIdle()
        XCTAssertEqual(wakeups.count, 1)

        // Subsequent cued segments don't double-fire the wake callback.
        session.enqueue(LiveTranscription.Segment(index: 2, text: "Actually make that 4 PM."))
        await session.waitUntilIdle()
        XCTAssertEqual(wakeups.count, 1)
    }

    func testCueDrivenWakeupFiresOnDictionaryHintWhenCleanerIsNil() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func increment() { lock.withLock { _count += 1 } }
        }
        let wakeups = Counter()
        let context = DictationContext(
            mode: .smart,
            dictionary: PersonalDictionary(terms: ["Kubernetes"]),
            appendTrailingSpace: false
        )
        let session = LiveDictationSession(
            cleaner: nil,
            context: context,
            onNeedsLLM: { wakeups.increment() }
        )

        session.enqueue(LiveTranscription.Segment(index: 0, text: "Deploy the service to Cooper netties."))
        await session.waitUntilIdle()
        XCTAssertEqual(wakeups.count, 1)
    }

    func testDictationProcessorNeedsLLMMatchesModesAndCues() {
        let smart = DictationContext(mode: .smart, dictionary: PersonalDictionary(terms: ["Kubernetes"]))
        XCTAssertFalse(DictationProcessor.needsLLM("The sky is clear today.", context: smart))
        XCTAssertTrue(DictationProcessor.needsLLM("Meet at 2, no wait, 3 PM.", context: smart))
        XCTAssertTrue(DictationProcessor.needsLLM("Deploy to Cooper netties.", context: smart))
        XCTAssertFalse(DictationProcessor.needsLLM("   ", context: smart))

        let always = DictationContext(mode: .always)
        XCTAssertTrue(DictationProcessor.needsLLM("The sky is clear today.", context: always))
        XCTAssertFalse(DictationProcessor.needsLLM("", context: always))

        let rulesOnly = DictationContext(mode: .rulesOnly)
        XCTAssertFalse(DictationProcessor.needsLLM("Meet at 2, no wait, 3 PM.", context: rulesOnly))
    }
}
