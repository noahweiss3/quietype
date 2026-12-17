import XCTest

@testable import QuietypeCore

final class CleanupPromptHintsTests: XCTestCase {
    func testHintFollowsClosingTagWithoutChangingPrefix() {
        let prefix = CleanupPrompt.userContentPrefix(
            dictationPrefix: "Can we host this on Versailles?", style: .chat,
            vocabulary: ["Vercel"], removeFillers: false)
        let content = CleanupPrompt.userContent(
            dictation: "Can we host this on Versailles?", style: .chat, vocabulary: ["Vercel"],
            removeFillers: false, hints: [DictionaryHint(heard: "Versailles", term: "Vercel")]
        )
        XCTAssertEqual(
            content,
            prefix
                + "</dictation>\nPossible mishearings: \"Versailles\" may be \"Vercel\". Use the term only if the context clearly means it."
        )
        XCTAssertEqual(
            prefix,
            "Context: a chat message. Keep the casual tone.\nVocabulary: Vercel\nFillers: keep filler words (um, uh, like, you know, I mean, sort of) as spoken.\n<dictation>Can we host this on Versailles?"
        )
    }

    func testMultipleHintsAreSeparatedBySemicolons() {
        let content = CleanupPrompt.userContent(
            dictation: "Versailles and for sale",
            hints: [
                DictionaryHint(heard: "Versailles", term: "Vercel"),
                DictionaryHint(heard: "for sale", term: "Vercel"),
            ]
        )
        XCTAssertEqual(
            content,
            "<dictation>Versailles and for sale</dictation>\nPossible mishearings: \"Versailles\" may be \"Vercel\"; \"for sale\" may be \"Vercel\". Use the term only if the context clearly means it."
        )
    }

    func testEmptyAndDefaultHintsPreserveExistingContent() {
        let expected = "Vocabulary: Vercel\n<dictation>Hello.</dictation>"
        XCTAssertEqual(CleanupPrompt.userContent(dictation: "Hello.", vocabulary: ["Vercel"]), expected)
        XCTAssertEqual(CleanupPrompt.userContent(dictation: "Hello.", vocabulary: ["Vercel"], hints: []), expected)
    }
}
