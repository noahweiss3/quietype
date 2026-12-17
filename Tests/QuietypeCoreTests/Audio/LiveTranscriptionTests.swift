import Foundation
import XCTest

@testable import QuietypeCore

final class LiveTranscriptionTests: XCTestCase {
    /// Reports each segment's duration, so the joined text shows how audio was split.
    private actor FakeTranscriber: SpeechTranscriber {
        var calls = 0
        func transcribe(_ samples: [Float]) async throws -> String {
            calls += 1
            return "seg\(calls)(\(Int((Double(samples.count) / 16_000).rounded()))s)"
        }
    }

    private actor ScriptedTranscriber: SpeechTranscriber {
        private var responses: [String]
        init(_ responses: [String]) { self.responses = responses }
        func transcribe(_ samples: [Float]) async throws -> String {
            responses.isEmpty ? "" : responses.removeFirst()
        }
    }

    private final class SegmentCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [LiveTranscription.Segment] = []

        func record(_ segment: LiveTranscription.Segment) {
            lock.lock()
            items.append(segment)
            lock.unlock()
        }

        var segments: [LiveTranscription.Segment] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    private func tone(_ seconds: Double) -> [Float] { (0..<Int(seconds * 16_000)).map { 0.2 * sin(Float($0) * 0.1) } }
    private func silence(_ seconds: Double) -> [Float] { Array(repeating: 0, count: Int(seconds * 16_000)) }

    func testTranscribesClosedSegmentsThenTheTail() async throws {
        let fake = FakeTranscriber()
        let live = LiveTranscription(transcriber: fake)
        for chunk in [tone(5), silence(1), tone(3)] {
            for start in stride(from: 0, to: chunk.count, by: 4800) {
                await live.append(Array(chunk[start..<min(chunk.count, start + 4800)]))
            }
        }
        let result = try await live.finish()
        XCTAssertEqual(result.segments, 2)
        XCTAssertEqual(result.text, "seg1(5s) seg2(4s)")
        XCTAssertEqual(result.audioSeconds, 9, accuracy: 0.01)
    }

    func testSilentRecordingProducesNoText() async throws {
        let fake = FakeTranscriber()
        let live = LiveTranscription(transcriber: fake)
        await live.append(silence(2))
        let result = try await live.finish()
        XCTAssertEqual(result.text, "")
        let calls = await fake.calls
        XCTAssertEqual(calls, 0)
    }

    func testOnSegmentEmitsCompletedSegmentsInOrderAndOmitsFinalTail() async throws {
        let transcriber = ScriptedTranscriber(["first", "second", "tail"])
        let collector = SegmentCollector()
        let live = LiveTranscription(transcriber: transcriber) { segment in
            collector.record(segment)
        }

        for chunk in [tone(5), silence(1), tone(5), silence(1), tone(3)] {
            for start in stride(from: 0, to: chunk.count, by: 4800) {
                await live.append(Array(chunk[start..<min(chunk.count, start + 4800)]))
            }
        }

        let result = try await live.finish()
        XCTAssertEqual(result.segments, 3)
        XCTAssertEqual(result.text, "first second tail")
        XCTAssertEqual(
            collector.segments,
            [
                LiveTranscription.Segment(index: 0, text: "first"),
                LiveTranscription.Segment(index: 1, text: "second"),
            ]
        )
    }

    func testOnSegmentSkipsEmptyTranscripts() async throws {
        let transcriber = ScriptedTranscriber(["", "second", "tail"])
        let collector = SegmentCollector()
        let live = LiveTranscription(transcriber: transcriber) { segment in
            collector.record(segment)
        }

        for chunk in [tone(5), silence(1), tone(5), silence(1), tone(2)] {
            for start in stride(from: 0, to: chunk.count, by: 4800) {
                await live.append(Array(chunk[start..<min(chunk.count, start + 4800)]))
            }
        }

        let result = try await live.finish()
        XCTAssertEqual(result.text, "second tail")
        XCTAssertEqual(collector.segments, [LiveTranscription.Segment(index: 1, text: "second")])
    }

    func testJoinSegmentsStripsStrayMidSentencePeriods() {
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "going to be a decent length.",
                "uh transcription and I'm...",
            ]),
            "going to be a decent length uh transcription and I'm..."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "the Ren companion.",
                "uh features, it's...",
            ]),
            "the Ren companion uh features, it's..."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "where the two lines.",
                "drop below the speech bubble",
            ]),
            "where the two lines drop below the speech bubble"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "tried out a couple times.",
                "to do the feature",
            ]),
            "tried out a couple times to do the feature"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "We talked about it.",
                "Um, yesterday afternoon.",
            ]),
            "We talked about it Um, yesterday afternoon."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "We talked about it.",
                "Uh. um, and decided yes.",
            ]),
            "We talked about it Uh. um, and decided yes."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments([
                "  first part.  ",
                "   ",
                "",
                "  second part. ",
                "  third part. ",
            ]),
            "first part second part third part."
        )
        XCTAssertEqual(LiveTranscription.joinSegments(["", "   "]), "")
    }

    func testJoinSegmentsPreservesRealSentenceBreaksEllipsesAndAbbreviations() {
        XCTAssertEqual(
            LiveTranscription.joinSegments(["First sentence.", "Next sentence."]),
            "First sentence. Next sentence."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Check out the.", "uh UI thing"]),
            "Check out the. uh UI thing"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["That makes sense.", "Um, Okay then."]),
            "That makes sense. Um, Okay then."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["That makes sense.", "uh"]),
            "That makes sense. uh"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Wait...", "actually never mind"]),
            "Wait... actually never mind"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Hold on..", "let me check"]),
            "Hold on.. let me check"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Really?", "yes indeed"]),
            "Really? yes indeed"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Nice!", "let's ship it"]),
            "Nice! let's ship it"
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Talk to Dr.", "smith tomorrow."]),
            "Talk to Dr. smith tomorrow."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Meet at 3 p.m.", "in the lobby."]),
            "Meet at 3 p.m. in the lobby."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Meet at 3p.m.", "in the lobby."]),
            "Meet at 3p.m. in the lobby."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Fruits, e.g.", "apples and pears."]),
            "Fruits, e.g. apples and pears."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["The U.S.", "market opened."]),
            "The U.S. market opened."
        )
        XCTAssertEqual(
            LiveTranscription.joinSegments(["Ask John J.", "about the plan."]),
            "Ask John J. about the plan."
        )
    }

    func testFinishJoinsSegmentsWithoutStrayMidSentencePeriods() async throws {
        let transcriber = ScriptedTranscriber([
            "where the two lines.",
            "uh drop below the speech bubble.",
            "Next sentence stays separate.",
        ])
        let live = LiveTranscription(transcriber: transcriber)

        for chunk in [tone(5), silence(1), tone(5), silence(1), tone(3)] {
            for start in stride(from: 0, to: chunk.count, by: 4800) {
                await live.append(Array(chunk[start..<min(chunk.count, start + 4800)]))
            }
        }

        let result = try await live.finish()
        XCTAssertEqual(result.segments, 3)
        XCTAssertEqual(
            result.text,
            "where the two lines uh drop below the speech bubble. Next sentence stays separate."
        )
    }
}
