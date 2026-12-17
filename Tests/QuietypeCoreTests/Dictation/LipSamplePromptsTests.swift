import Foundation
import XCTest

@testable import QuietypeCore

final class LipSamplePromptsTests: XCTestCase {
    func testPrefersFiveToTwentyFiveWordsThenFallsBackToShorterAndLonger() {
        let preferred = (1...6).map { sentence(words: 5 + $0, tag: "p\($0)") }
        let short = sentence(words: 3, tag: "s")
        let long = sentence(words: 40, tag: "l")
        let history = [short] + preferred + [long]
        var generator = SeededGenerator(seed: 7)

        let picked = LipSamplePrompts.pick(from: entries(history), count: 7, using: &generator)

        XCTAssertEqual(picked.count, 7)
        XCTAssertEqual(Set(picked.prefix(6).map(\.text)), Set(preferred))
        XCTAssertTrue([short, long].contains(picked[6].text), "the seventh comes from the fallback texts")
    }

    func testOnlyPreferredTextsWhenThereAreEnough() {
        let preferred = (1...10).map { sentence(words: 10, tag: "p\($0)") }
        let history = [sentence(words: 3, tag: "s"), sentence(words: 30, tag: "l")] + preferred
        var generator = SeededGenerator(seed: 1)

        let picked = LipSamplePrompts.pick(from: entries(history), count: 5, using: &generator)

        XCTAssertEqual(picked.count, 5)
        XCTAssertTrue(Set(picked.map(\.text)).isSubset(of: Set(preferred)))
    }

    func testSkipsTextsThatDifferOnlyInCasePunctuationOrSpacing() {
        let history = [
            "Let's move the review to Thursday afternoon.",
            "let's move the review to Thursday afternoon",
            "Let's  move the review,\nto Thursday afternoon!",
            "Let’s move the review to Friday afternoon.",
        ]
        var generator = SeededGenerator(seed: 3)

        let picked = LipSamplePrompts.pick(from: entries(history), count: 20, using: &generator)

        XCTAssertEqual(
            Set(picked.map(\.text)),
            ["Let's move the review to Thursday afternoon.", "Let’s move the review to Friday afternoon."])
    }

    func testLeavesOutTooShortTooLongEmptyAndLinkTexts() {
        let history = [
            "",
            "   ",
            "Sounds good.",
            "— — — — — —",
            sentence(words: 41, tag: "x"),
            "Here is the link https://example.com/some/path for the doc",
            "Send it to sam@example.com before the end of the day",
            "Can we push the standup by ten minutes today?",
        ]
        var generator = SeededGenerator(seed: 5)

        let picked = LipSamplePrompts.pick(from: entries(history), count: 20, using: &generator)

        XCTAssertEqual(picked.map(\.text), ["Can we push the standup by ten minutes today?"])
    }

    func testKeepsTheSourceAndPutsTheTextOnOneLine() {
        let date = Date(timeIntervalSince1970: 1_750_000_000)
        let entry = makeEntry(
            text: "First line of the note.\n\nSecond line of the note. ", appBundleID: "com.apple.Notes", date: date)
        var generator = SeededGenerator(seed: 9)

        let picked = LipSamplePrompts.pick(from: [entry], count: 20, using: &generator)

        XCTAssertEqual(
            picked,
            [
                LipSamplePrompt(
                    id: entry.id, text: "First line of the note. Second line of the note.",
                    appBundleID: "com.apple.Notes", date: date)
            ])
    }

    func testExcludesTextsAlreadyUsed() {
        let history = (1...4).map { sentence(words: 8, tag: "t\($0)") }
        var generator = SeededGenerator(seed: 11)

        let picked = LipSamplePrompts.pick(
            from: entries(history), count: 20, excluding: [history[0].uppercased(), history[2]], using: &generator)

        XCTAssertEqual(Set(picked.map(\.text)), [history[1], history[3]])
    }

    func testOrderIsRandom() {
        let history = (1...12).map { sentence(words: 8, tag: "t\($0)") }
        let orders = Set(
            (1...5).map { seed in
                var generator = SeededGenerator(seed: UInt64(seed))
                return LipSamplePrompts.pick(from: entries(history), count: 12, using: &generator).map(\.text)
            })

        XCTAssertGreaterThan(orders.count, 1)
        for order in orders { XCTAssertEqual(Set(order), Set(history)) }
    }

    func testCountOfZeroOrLessPicksNothing() {
        let history = entries([sentence(words: 8, tag: "a")])
        var generator = SeededGenerator(seed: 2)

        XCTAssertEqual(LipSamplePrompts.pick(from: history, count: 0, using: &generator), [])
        XCTAssertEqual(LipSamplePrompts.pick(from: history, count: -3, using: &generator), [])
    }

    // MARK: Helpers

    /// A distinct sentence of exactly `words` words.
    private func sentence(words: Int, tag: String) -> String {
        ([tag] + (1..<words).map { "word\($0)" }).joined(separator: " ") + "."
    }

    private func entries(_ texts: [String]) -> [HistoryEntry] {
        texts.map { makeEntry(text: $0) }
    }

    private func makeEntry(
        text: String, appBundleID: String? = nil, date: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> HistoryEntry {
        HistoryEntry(
            date: date, appBundleID: appBundleID, audioSeconds: 2, transcribeSeconds: 0.1, totalSeconds: 0.2,
            result: ProcessedDictation(
                raw: text, text: text, path: .rules, note: nil, rulesSeconds: 0.01, llmSeconds: nil))
    }
}

/// SplitMix64, so the shuffles are the same on every run.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
