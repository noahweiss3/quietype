import XCTest

@testable import QuietypeCore

final class DictationProcessorHintsTests: XCTestCase {
    private final class RecordingCleaner: TextCleaner, @unchecked Sendable {
        var calls: [[DictionaryHint]] = []

        func clean(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
        ) async throws -> String {
            XCTFail("Expected the hint-aware cleaner requirement to be called")
            return dictation
        }

        func clean(
            _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
            hints: [DictionaryHint]
        ) async throws -> String {
            calls.append(hints)
            return dictation
        }
    }

    func testSmartModeRoutesDictionarySoundAlikeWithHints() async {
        let cleaner = RecordingCleaner()
        let context = DictationContext(mode: .smart, dictionary: PersonalDictionary(terms: ["Vercel"]))
        let result = await DictationProcessor(cleaner: cleaner).process(
            "Can we host this on Versailles?", context: context)
        XCTAssertEqual(result.path, .llm)
        XCTAssertEqual(cleaner.calls, [[DictionaryHint(heard: "Versailles", term: "Vercel")]])
    }

    func testSmartModeWithoutDictionarySkipsCleaner() async {
        let cleaner = RecordingCleaner()
        let result = await DictationProcessor(cleaner: cleaner).process(
            "Can we host this on Versailles?", context: DictationContext(mode: .smart))
        XCTAssertEqual(result.path, .rules)
        XCTAssertTrue(cleaner.calls.isEmpty)
    }

    func testRulesOnlySkipsCleanerEvenWithHint() async {
        let cleaner = RecordingCleaner()
        let context = DictationContext(mode: .rulesOnly, dictionary: PersonalDictionary(terms: ["Vercel"]))
        let result = await DictationProcessor(cleaner: cleaner).process(
            "Can we host this on Versailles?", context: context)
        XCTAssertEqual(result.path, .rules)
        XCTAssertTrue(cleaner.calls.isEmpty)
    }
}
