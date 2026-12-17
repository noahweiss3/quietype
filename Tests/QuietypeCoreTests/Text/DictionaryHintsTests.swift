import XCTest

@testable import QuietypeCore

final class DictionaryHintsTests: XCTestCase {
    func testSingleWordSoundAlike() {
        XCTAssertEqual(
            DictionaryHints.find(in: "Can we host this on Versailles?", terms: ["Vercel"]),
            [DictionaryHint(heard: "Versailles", term: "Vercel")])
    }

    func testMultiwordSoundAlikesPreferTheFullSpan() {
        XCTAssertEqual(
            DictionaryHints.find(in: "Spin up a for sale preview deploy", terms: ["Vercel"]),
            [DictionaryHint(heard: "for sale", term: "Vercel")])
        XCTAssertEqual(
            DictionaryHints.find(in: "Deploy it to her sale.", terms: ["Vercel"]),
            [DictionaryHint(heard: "her sale", term: "Vercel")])
    }

    func testExactTermsEmptyVocabularyAndShortKeysAreIgnored() {
        XCTAssertEqual(DictionaryHints.find(in: "Vercel is great", terms: ["Vercel"]), [])
        XCTAssertEqual(DictionaryHints.find(in: "vercel is great", terms: ["Vercel"]), [])
        XCTAssertEqual(DictionaryHints.find(in: "Can we host this on Versailles?", terms: []), [])
        XCTAssertEqual(DictionaryHints.find(in: "can we go", terms: ["Qwen"]), [])
    }

    func testDistinctMatchesAppearOnceInTextOrder() {
        XCTAssertEqual(
            DictionaryHints.find(in: "The house is for sale and Versailles is lovely", terms: ["Vercel"]),
            [
                DictionaryHint(heard: "for sale", term: "Vercel"),
                DictionaryHint(heard: "Versailles", term: "Vercel"),
            ]
        )
    }
}
