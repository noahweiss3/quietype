import XCTest

@testable import QuietypeCore

final class SpeechSegmenterTests: XCTestCase {
    private func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
        (0..<Int(seconds * 16_000)).map { amplitude * sin(Float($0) * 0.1) }
    }

    private func silence(_ seconds: Double) -> [Float] { Array(repeating: 0, count: Int(seconds * 16_000)) }

    func testCutsAtPausesAfterMinimumLength() {
        var segmenter = SpeechSegmenter(minPause: 0.5, minSegment: 4)
        var closed: [Range<Int>] = []
        // Short pause inside the first 4 s must not cut; the pause after 5 s should.
        for chunk in [tone(2), silence(0.6), tone(3), silence(0.8), tone(2)] {
            for slice in stride(from: 0, to: chunk.count, by: 1600) {
                closed += segmenter.append(Array(chunk[slice..<min(chunk.count, slice + 1600)]))
            }
        }
        XCTAssertEqual(closed.count, 1)
        let cutSeconds = Double(closed[0].upperBound) / 16_000
        XCTAssertGreaterThan(cutSeconds, 5.6)
        XCTAssertLessThan(cutSeconds, 6.4)
        XCTAssertEqual(segmenter.openSegmentStart, closed[0].upperBound)
    }

    func testSilenceIsNotSpeechButABurstAfterItIs() {
        XCTAssertFalse(SpeechSegmenter.containsSpeech(silence(1)))
        XCTAssertTrue(SpeechSegmenter.containsSpeech(silence(1) + tone(0.2)))
    }

    func testLongSpeechWithoutPausesIsCutAtItsQuietestMoment() {
        var segmenter = SpeechSegmenter(minPause: 0.6, minSegment: 3, maxSegment: 20)
        // A short dip at 19 s is too brief to count as a pause, but it's the best place to cut.
        var closed: [Range<Int>] = []
        for chunk in [tone(19), tone(0.3, amplitude: 0.005), tone(6)] {
            closed += segmenter.append(chunk)
        }
        XCTAssertEqual(closed.count, 1)
        let cut = Double(closed[0].upperBound) / 16_000
        XCTAssertGreaterThanOrEqual(cut, 19.0)
        XCTAssertLessThanOrEqual(cut, 19.3)
    }

    func testMeetingSegmenterClosesAShortPhraseAfterALongSilence() {
        var segmenter = SpeechSegmenter(minPause: 0.6, minSegment: 3, maxSegment: 20)
        var closed: [Range<Int>] = []
        for chunk in [tone(5), silence(0.7), tone(1.5), silence(3)] {
            closed += segmenter.append(chunk)
        }
        XCTAssertEqual(closed.count, 2)
        XCTAssertEqual(
            Double(closed[1].upperBound) / 16_000, 7.5, accuracy: 0.1, "cut in the long silence, not 18 s later")
    }

    func testDictationSegmenterNeverForcesACut() {
        var segmenter = SpeechSegmenter()
        XCTAssertEqual(segmenter.append(tone(45)), [])
    }

    func testAVeryLowSampleRateStillConsumesItsInput() {
        // 10 Hz makes a 30 ms frame shorter than one sample; it must still advance.
        var segmenter = SpeechSegmenter(sampleRate: 10, minPause: 0.5, minSegment: 1)
        let closed = segmenter.append(Array(repeating: 0.2, count: 20) + Array(repeating: 0, count: 30))
        XCTAssertEqual(closed, [0..<28], "cut in the middle of the pause")
        XCTAssertEqual(segmenter.sampleRate, 10)
    }

    func testDictationPresetCutsFourShortSentencesAtBriefPauses() {
        var segmenter = SpeechSegmenter.dictation
        var closed: [Range<Int>] = []
        let chunks = [
            tone(3), silence(0.4),
            tone(3), silence(0.4),
            tone(3), silence(0.4),
            tone(3),
        ]
        for chunk in chunks {
            for slice in stride(from: 0, to: chunk.count, by: 1600) {
                closed += segmenter.append(Array(chunk[slice..<min(chunk.count, slice + 1600)]))
            }
        }
        XCTAssertEqual(closed.count, 3)
        let cuts = closed.map { Double($0.upperBound) / 16_000 }
        XCTAssertGreaterThan(cuts[0], 3.0)
        XCTAssertLessThan(cuts[0], 3.4)
        XCTAssertGreaterThan(cuts[1], 6.4)
        XCTAssertLessThan(cuts[1], 6.8)
        XCTAssertGreaterThan(cuts[2], 9.8)
        XCTAssertLessThan(cuts[2], 10.2)
        XCTAssertEqual(segmenter.openSegmentStart, closed[2].upperBound)
    }

    func testSoftPauseTierCutsBriefBreathAfterThreeQuartersOfMaxSegment() {
        var segmenter = SpeechSegmenter.dictation
        var closed: [Range<Int>] = []
        // A 0.21 s breath at 5 s is shorter than minPause (0.35 s) and before 75% of maxSegment
        // (9 s), so it must not cut. The same 0.21 s breath at 9.7 s is past 75%, so the
        // soft-pause tier cuts cleanly there instead of waiting for a forced cut at 12 s.
        for chunk in [tone(5), silence(0.21), tone(4.5), silence(0.21), tone(2)] {
            for slice in stride(from: 0, to: chunk.count, by: 1600) {
                closed += segmenter.append(Array(chunk[slice..<min(chunk.count, slice + 1600)]))
            }
        }
        XCTAssertEqual(closed.count, 1)
        let cut = Double(closed[0].upperBound) / 16_000
        XCTAssertGreaterThanOrEqual(cut, 9.7)
        XCTAssertLessThanOrEqual(cut, 9.95)
    }
}
