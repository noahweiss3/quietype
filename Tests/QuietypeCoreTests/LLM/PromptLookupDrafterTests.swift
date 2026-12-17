import XCTest

@testable import QuietypeCore

final class PromptLookupDrafterTests: XCTestCase {
    func testDraftLooksForwardFromTheCursor() {
        var drafter = PromptLookupDrafter(maxNgram: 2, maxDraft: 3)
        let source = [5, 6, 7, 8, 5, 6, 9, 9]
        XCTAssertEqual(drafter.draft(generated: [5, 6], source: source), [7, 8, 5])
        drafter.accept(3)
        // After copying through index 4, the next "5 6" match should be the later one.
        XCTAssertEqual(drafter.draft(generated: [5, 6], source: source), [9, 9])
        XCTAssertEqual(drafter.draft(generated: [42], source: source), [])
    }

    func testDefaultFourGramDisambiguatesRepeatedThreeGrams() {
        var drafter = PromptLookupDrafter()
        XCTAssertEqual(drafter.maxNgram, 4)
        XCTAssertEqual(drafter.maxDraft, 12)
        XCTAssertEqual(drafter.singleTokenMaxDraft, 3)

        let source = [10, 1, 2, 3, 50, 51, 52, 20, 1, 2, 3, 60, 61, 62]
        XCTAssertEqual(drafter.draft(generated: [20, 1, 2, 3], source: source), [60, 61, 62])
    }

    func testSingleTokenMatchCapsDraftLength() {
        var drafter = PromptLookupDrafter()
        let source = Array(10..<30)
        // Only the trailing `10` matches (n == 1), so the draft is capped at singleTokenMaxDraft.
        XCTAssertEqual(drafter.draft(generated: [99, 10], source: source), [11, 12, 13])
        // A 2-token match uses the full maxDraft window.
        XCTAssertEqual(drafter.draft(generated: [10, 11], source: source), Array(12..<24))

        var tight = PromptLookupDrafter(maxDraft: 2, singleTokenMaxDraft: 5)
        XCTAssertEqual(tight.draft(generated: [99, 10], source: source), [11, 12])

        var disabledSingle = PromptLookupDrafter(singleTokenMaxDraft: 0)
        XCTAssertEqual(disabledSingle.draft(generated: [99, 10], source: source), [])
    }

    func testSingleTokenMatchRefusesToJumpBackwardBehindCursor() {
        var drafter = PromptLookupDrafter()
        let source = [1, 2, 3, 4, 5, 6, 7, 8]
        XCTAssertEqual(drafter.draft(generated: [3, 4], source: source), [5, 6, 7, 8])
        drafter.accept(2)
        // Cursor is now at index 6; a lone match on `1` at index 0 is behind the cursor.
        XCTAssertEqual(drafter.draft(generated: [99, 1], source: source), [])
        // A forward single-token match at index 6 is still accepted and capped.
        XCTAssertEqual(drafter.draft(generated: [99, 7], source: source), [8])
    }
}
