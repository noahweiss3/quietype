import XCTest

@testable import QuietypeCore

final class DictationContextKnownWordsTests: XCTestCase {
    private let realWords: Set<String> = ["deploy", "it", "to", "for", "sale"]

    func testProcessFixesSoundAlikesTheContextSaysAreNotWords() async {
        let context = DictationContext(
            mode: .rulesOnly, dictionary: PersonalDictionary(parsing: "Vercel"), appendTrailingSpace: false,
            isKnownWord: { [realWords] in realWords.contains($0.lowercased()) }
        )
        let processed = await DictationProcessor(cleaner: nil).process("deploy it to versel", context: context)
        XCTAssertEqual(processed.text, "deploy it to Vercel")
        XCTAssertEqual(processed.raw, "deploy it to versel")
    }

    func testDefaultContextTreatsEveryWordAsKnown() async {
        let context = DictationContext(
            mode: .rulesOnly, dictionary: PersonalDictionary(parsing: "Vercel"), appendTrailingSpace: false
        )
        let processed = await DictationProcessor(cleaner: nil).process("deploy it to versel", context: context)
        XCTAssertEqual(processed.text, "deploy it to versel")
    }
}
