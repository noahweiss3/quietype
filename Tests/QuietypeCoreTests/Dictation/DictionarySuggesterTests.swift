import Foundation
import XCTest

@testable import QuietypeCore

final class DictionarySuggesterTests: XCTestCase {
    func testEmptyHistoryProducesNoSuggestions() {
        XCTAssertEqual(suggestions(from: []), [])
    }

    func testRetryBurstSortsSamplesByDateAndKeepsVariantsInFirstHeardOrder() {
        let samples = [
            sample("Versailles", at: 35),
            sample("for sale", at: 10),
            sample("Versel.", at: 0),
            sample("Versel", at: 20),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(
                    kind: .retryBurst, variants: ["Versel", "for sale", "Versailles"], term: nil, occurrences: 4)
            ])
    }

    func testRetryBurstTrimsVariantsAndDeduplicatesThemCaseInsensitively() {
        let samples = [sample("  Versel?!  ", at: 0), sample("versel", at: 45)]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .retryBurst, variants: ["Versel"], term: nil, occurrences: 2)
            ])
        XCTAssertEqual(suggestions(from: [sample("Versel", at: 0), sample("versel", at: 46)]), [])
    }

    func testSixtySecondGapEndsRetryBurstAndLeavesNoSuggestionForLoneSample() {
        let samples = [
            sample("Versel.", at: 0),
            sample("for sale", at: 10),
            sample("Versel", at: 20),
            sample("Versailles", at: 80),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .retryBurst, variants: ["Versel", "for sale"], term: nil, occurrences: 3)
            ])
    }

    func testRetryBurstDoesNotSkipAnInterveningSampleFromADifferentApp() {
        let samples = [
            sample("Versel", at: 0),
            sample("for sale", at: 10, app: "com.example.other"),
            sample("Versailles", at: 20),
        ]

        XCTAssertEqual(suggestions(from: samples), [])
    }

    func testUnrelatedShortSamplesDoNotFormARetryBurst() {
        XCTAssertEqual(suggestions(from: [sample("And by", at: 0), sample("Basically", at: 10)]), [])
    }

    func testRetryBurstAllowsAtMostThreeWordsPerSample() {
        let first = sample("for sale", at: 0)

        XCTAssertEqual(
            suggestions(from: [first, sample("for a sale", at: 10)]),
            [
                Suggestion(kind: .retryBurst, variants: ["for sale", "for a sale"], term: nil, occurrences: 2)
            ])
        XCTAssertEqual(suggestions(from: [first, sample("for a ee sale", at: 10)]), [])
        XCTAssertEqual(suggestions(from: [first, sample("for a ee a sale", at: 10)]), [])
    }

    func testRetryBurstRequiresEachKeyToBeCloseToTheFirstKey() {
        let samples = [sample("Prant", at: 0), sample("Plant", at: 10), sample("Blant", at: 20)]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .retryBurst, variants: ["Prant", "Plant"], term: nil, occurrences: 2)
            ])
    }

    func testRetryBurstRequiresKeysOfAtLeastThreeLetters() {
        XCTAssertEqual(suggestions(from: [sample("bat", at: 0), sample("bet", at: 10)]), [])
        XCTAssertEqual(
            suggestions(from: [sample("bent", at: 0), sample("bant", at: 10)]),
            [
                Suggestion(kind: .retryBurst, variants: ["bent", "bant"], term: nil, occurrences: 2)
            ])
    }

    func testSpellingVariantsAccumulateAcrossAppsAndChooseMostFrequentSpelling() {
        let samples = [
            sample("ask Grokbot now", at: 0),
            sample("Grockbot said", at: 120, app: "com.example.other"),
            sample("Grokbot again", at: 240),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .spellingVariants, variants: ["Grokbot", "Grockbot"], term: "Grokbot", occurrences: 3)
            ])
    }

    func testSpellingVariantTiesFavorTheFirstHeardSpelling() {
        let samples = [
            sample("ask Drevnik now", at: 0),
            sample("ask Dravnik now", at: 60),
            sample("ask Dravnik now", at: 120),
            sample("ask Drevnik now", at: 180),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .spellingVariants, variants: ["Drevnik", "Dravnik"], term: "Drevnik", occurrences: 4)
            ])
    }

    func testSpellingVariantsCanRecommendALaterSpelling() {
        let samples = [
            sample("ask Drevnik now", at: 0),
            sample("ask Dravnik now", at: 60),
            sample("ask Dravnik now", at: 120),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .spellingVariants, variants: ["Drevnik", "Dravnik"], term: "Dravnik", occurrences: 3)
            ])
    }

    func testSpellingVariantsRequireDistinctSpellingsAndThreeOccurrences() {
        let first = sample("ask Drevnik now", at: 0)
        let second = sample("ask Dravnik now", at: 60)
        XCTAssertEqual(suggestions(from: [first, second]), [])
        XCTAssertEqual(
            suggestions(from: [
                first, sample("ask DREVNIK now", at: 60), sample("ask Drevnik now", at: 120),
            ]), [])
    }

    func testSpellingVariantsExcludeKnownWordsAndShortKeys() {
        let knownWords = [
            sample("Basically", at: 0),
            sample("Basecally", at: 60),
            sample("Basecally", at: 120),
        ]
        let shortKeys = [sample("batoon", at: 0), sample("betoon", at: 60), sample("batoon", at: 120)]

        XCTAssertEqual(suggestions(from: knownWords), [])
        XCTAssertEqual(suggestions(from: shortKeys), [])
    }

    func testSpelledOutPreservesTheHyphenatedSpanAndCountsSamples() {
        let samples = [sample("ask B-O-T-T-Y now", at: 0), sample("B-O-T-T-Y said", at: 60)]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .spelledOut, variants: ["B-O-T-T-Y"], term: "Botty", occurrences: 2)
            ])
    }

    func testSpelledOutRecognizesSpaceSeparatedLetters() {
        let samples = [sample("ask B O T T Y now", at: 0)]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .spelledOut, variants: ["B O T T Y"], term: "Botty", occurrences: 1)
            ])
    }

    func testSpelledOutRequiresAtLeastThreeSingleLetters() {
        XCTAssertEqual(suggestions(from: [sample("ask A-B now", at: 0), sample("ask A B now", at: 60)]), [])
        XCTAssertEqual(
            suggestions(from: [sample("ask A-B-C now", at: 0)]),
            [
                Suggestion(kind: .spelledOut, variants: ["A-B-C"], term: "Abc", occurrences: 1)
            ])
    }

    func testExistingTermsFilterSuggestionsCaseInsensitively() {
        let samples = [
            sample("Versel", at: 0),
            sample("for sale", at: 10),
            sample("ask Grokbot now", at: 60),
            sample("Grockbot said", at: 120),
            sample("Grokbot again", at: 180),
            sample("ask B-O-T-T-Y now", at: 240),
        ]

        XCTAssertEqual(suggestions(from: samples, existingTerms: ["fOr SaLe", "gROKBOT", "bOTTy"]), [])
    }

    func testResultsAreOrderedByKindThenByDescendingOccurrences() {
        let samples = [
            sample("ask B-O-T-T-Y now", at: 0),
            sample("ask Drevnik now", at: 60),
            sample("ask Dravnik now", at: 120),
            sample("ask Drevnik now", at: 180),
            sample("Prant", at: 240),
            sample("Plant", at: 250),
            sample("Versel", at: 310),
            sample("for sale", at: 320),
            sample("Versel", at: 330),
            sample("ask Grokbot now", at: 390),
            sample("Grockbot said", at: 450),
            sample("Grokbot again", at: 510),
            sample("Grokbot again", at: 570),
            sample("ask C-L-A-R-K now", at: 630),
            sample("ask C-L-A-R-K now", at: 690),
            sample("ask C-L-A-R-K now", at: 750),
            sample("ask C-L-A-R-K now", at: 810),
            sample("ask C-L-A-R-K now", at: 870),
        ]

        XCTAssertEqual(
            suggestions(from: samples),
            [
                Suggestion(kind: .retryBurst, variants: ["Versel", "for sale"], term: nil, occurrences: 3),
                Suggestion(kind: .retryBurst, variants: ["Prant", "Plant"], term: nil, occurrences: 2),
                Suggestion(
                    kind: .spellingVariants, variants: ["Grokbot", "Grockbot"], term: "Grokbot", occurrences: 4),
                Suggestion(kind: .spellingVariants, variants: ["Drevnik", "Dravnik"], term: "Drevnik", occurrences: 3),
                Suggestion(kind: .spelledOut, variants: ["C-L-A-R-K"], term: "Clark", occurrences: 5),
                Suggestion(kind: .spelledOut, variants: ["B-O-T-T-Y"], term: "Botty", occurrences: 1),
            ])
    }

    private let knownWords: Set<String> = [
        "a", "for", "sale", "and", "by", "basically", "ask", "now", "said", "again", "the",
    ]

    private func sample(_ text: String, at seconds: TimeInterval, app: String = "com.example.editor") -> DictationSample
    {
        DictationSample(text: text, date: Date(timeIntervalSince1970: seconds), appBundleID: app)
    }

    private func suggestions(from samples: [DictationSample], existingTerms: [String] = []) -> [Suggestion] {
        DictionarySuggester.suggest(from: samples, existingTerms: existingTerms) { word in
            knownWords.contains(word.lowercased())
        }.map { suggestion in
            Suggestion(
                kind: suggestion.kind, variants: suggestion.variants, term: suggestion.suggestedTerm,
                occurrences: suggestion.occurrences)
        }
    }

    private struct Suggestion: Equatable {
        let kind: DictionarySuggestion.Kind
        let variants: [String]
        let term: String?
        let occurrences: Int
    }
}
