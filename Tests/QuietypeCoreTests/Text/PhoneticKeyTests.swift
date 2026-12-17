import XCTest

@testable import QuietypeCore

final class PhoneticKeyTests: XCTestCase {
    func testPhoneticKeys() {
        let examples: [(String, String)] = [
            ("Vercel", "vrsl"),
            ("Versel", "vrsl"),
            ("Versell", "vrsl"),
            ("Vercell", "vrsl"),
            ("Versale", "vrsl"),
            ("Versailles", "vrsls"),
            ("Kubernetes", "kbrnts"),
            ("Qwen", "kn"),
            ("phone", "fn"),
            ("PHone!", "fn"),
        ]
        for (word, expected) in examples {
            XCTAssertEqual(PhoneticKey.key(word), expected, word)
        }
    }
}

final class PersonalDictionaryPhoneticTests: XCTestCase {
    private let known: Set<String> = [
        "for", "sale", "her", "sell", "versailles", "can", "the", "deploy",
        "to", "on", "it", "we", "host",
    ]

    func testUnknownSoundAlikeIsCorrectedWithPunctuationPreserved() {
        let dictionary = PersonalDictionary(parsing: "Vercel")
        let isKnown: (String) -> Bool = { self.known.contains($0.lowercased()) }
        XCTAssertEqual(
            dictionary.apply(to: "Deploy it to Versel.", isKnownWord: isKnown),
            "Deploy it to Vercel.")
        XCTAssertEqual(
            dictionary.apply(to: "Versell, Vercell and Versale", isKnownWord: isKnown),
            "Vercel, Vercel and Vercel")
    }

    func testKnownWordsAndPhrasesAreUnchanged() {
        let dictionary = PersonalDictionary(parsing: "Vercel")
        let isKnown: (String) -> Bool = { self.known.contains($0.lowercased()) }
        for text in ["The Palace of Versailles", "for sale", "her sell"] {
            XCTAssertEqual(dictionary.apply(to: text, isKnownWord: isKnown), text)
        }
    }

    func testShortKeyDoesNotMatch() {
        let dictionary = PersonalDictionary(parsing: "Qwen")
        let isKnown: (String) -> Bool = { self.known.contains($0.lowercased()) }
        XCTAssertEqual(dictionary.apply(to: "can we host it", isKnownWord: isKnown), "can we host it")
        XCTAssertEqual(dictionary.apply(to: "can", isKnownWord: { _ in false }), "can")
    }

    func testDefaultCheckerLeavesUnknownSoundAlikeUnchanged() {
        let dictionary = PersonalDictionary(parsing: "Vercel")
        XCTAssertEqual(dictionary.apply(to: "Versel"), "Versel")
    }

    func testExactTermIsUnchanged() {
        let dictionary = PersonalDictionary(parsing: "Vercel")
        XCTAssertEqual(dictionary.apply(to: "Vercel", isKnownWord: { _ in false }), "Vercel")
    }

    func testExactReplacementStillWinsAlongsideFuzzyMatching() {
        let dictionary = PersonalDictionary(
            parsing: """
                Vercel
                cooper netties -> Kubernetes
                """)
        let isKnown: (String) -> Bool = { self.known.contains($0.lowercased()) }
        XCTAssertEqual(
            dictionary.apply(to: "cooper netties on Versel", isKnownWord: isKnown),
            "Kubernetes on Vercel"
        )
    }
}
