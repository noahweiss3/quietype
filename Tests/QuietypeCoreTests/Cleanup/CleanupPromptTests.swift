import XCTest

@testable import QuietypeCore

final class CleanupPromptTests: XCTestCase {
    /// Stands in for a chat template: any rendering that keeps message contents in order.
    private func render(_ messages: [ChatMessage]) -> String {
        messages.map { "<\($0.role)>\($0.content)</\($0.role)>" }.joined()
    }

    private func occurrences(of needle: String, in haystack: String) -> Int {
        haystack.components(separatedBy: needle).count - 1
    }

    func testTheContentMarkerAppearsOnlyWhereTheDictationGoes() {
        let rendered = render(
            CleanupPrompt.prefixMessages + [ChatMessage(role: "user", content: CleanupPrompt.contentMarker)])
        XCTAssertEqual(occurrences(of: CleanupPrompt.contentMarker, in: rendered), 1)
        XCTAssertFalse(render(CleanupPrompt.prefixMessages).contains(CleanupPrompt.contentMarker))
    }

    func testThePrefixIsTheSameForEveryDictation() {
        let messages = CleanupPrompt.messages(dictation: "Ship it Friday.", style: .email, vocabulary: ["Kestrel"])
        XCTAssertEqual(Array(messages.dropLast()), CleanupPrompt.prefixMessages)
        XCTAssertEqual(messages.last?.role, "user")
        XCTAssertEqual(
            messages.last?.content,
            "Context: \(WritingStyle.email.promptHint!)\nVocabulary: Kestrel\n<dictation>Ship it Friday.</dictation>")
    }

    func testSplittingAtTheMarkerGivesACacheablePrefixAndAPerDictationSuffix() throws {
        let template = render(
            CleanupPrompt.prefixMessages + [ChatMessage(role: "user", content: CleanupPrompt.contentMarker)])
        let marker = try XCTUnwrap(template.range(of: CleanupPrompt.contentMarker))
        let prefix = String(template[..<marker.lowerBound])
        let suffix = String(template[marker.upperBound...])
        let content = CleanupPrompt.userContent(dictation: "Ship it Friday.", style: .chat, vocabulary: ["Kestrel"])
        XCTAssertEqual(
            prefix + content + suffix,
            render(CleanupPrompt.messages(dictation: "Ship it Friday.", style: .chat, vocabulary: ["Kestrel"])))
    }

    func testStyleAndVocabularyOnlyReachTheFinalMessage() {
        let prefix = render(CleanupPrompt.prefixMessages)
        XCTAssertFalse(prefix.contains("Context:"))
        XCTAssertFalse(prefix.contains("Vocabulary:"))
        XCTAssertEqual(CleanupPrompt.userContent(dictation: "Hi."), "<dictation>Hi.</dictation>")
        for style in WritingStyle.allCases where style != .standard {
            let content = CleanupPrompt.userContent(dictation: "Hi.", style: style)
            XCTAssertTrue(content.hasPrefix("Context: "), "\(style)")
        }
    }

    func testEveryExampleIsAUserAssistantPair() {
        let prefix = CleanupPrompt.prefixMessages
        XCTAssertEqual(prefix.count, 1 + 2 * CleanupPrompt.examples.count)
        XCTAssertEqual(prefix.first?.role, "system")
        for (index, example) in CleanupPrompt.examples.enumerated() {
            XCTAssertEqual(
                prefix[1 + 2 * index], ChatMessage(role: "user", content: "<dictation>\(example.input)</dictation>"))
            XCTAssertEqual(prefix[2 + 2 * index], ChatMessage(role: "assistant", content: example.output))
        }
    }

    /// The answer to the one example whose dictation contains `phrase`.
    private func exampleOutput(containing phrase: String) throws -> String {
        let matches = CleanupPrompt.examples.filter { $0.input.contains(phrase) }
        XCTAssertEqual(matches.count, 1, phrase)
        return try XCTUnwrap(matches.first).output
    }

    func testExamplesTakeItemsBackFromSpokenLists() throws {
        XCTAssertEqual(
            try exampleOutput(containing: "no box too"),
            "Three things to pack:\n- Box one\n- Box three\n\nAnd yeah, the van comes at nine.")
        XCTAssertEqual(
            try exampleOutput(containing: "remove the carrots"),
            "Can you put these on my grocery list?\n- Spinach\n- Rice\n- Lentils\n- Yogurt")
        XCTAssertEqual(
            try exampleOutput(containing: "Take the lawn off"),
            "Errands for Saturday:\n- Wash the car\n- Return the library books")
    }

    func testAnExampleLaysOutAnEmailWithParagraphsAndNumbers() throws {
        XCTAssertEqual(
            try exampleOutput(containing: "Best, Leo"),
            "Hi Nina,\n\nThanks for sending the brochure draft. The cover looks great and the photos are sharp.\n\n"
                + "On pricing, the print run is $25 over budget, so we should trim two pages.\n\n"
                + "Can you talk at 3 PM tomorrow?\n\nBest,\nLeo")
    }

    func testThePrefixStaysShortEnoughToPrefillQuickly() {
        // About 4 characters a token, so this is roughly 2,400 tokens before the chat template.
        let characters = CleanupPrompt.prefixMessages.reduce(0) { $0 + $1.content.count }
        XCTAssertLessThan(characters, 9600)
    }

    func testKeepingFillersAddsOneLineRightBeforeTheDictation() {
        let line = "Fillers: keep filler words (um, uh, like, you know, I mean, sort of) as spoken."
        XCTAssertEqual(
            CleanupPrompt.userContent(dictation: "Um, hi.", removeFillers: false),
            "\(line)\n<dictation>Um, hi.</dictation>")
        XCTAssertEqual(
            CleanupPrompt.userContent(
                dictation: "Um, hi.", style: .email, vocabulary: ["Kestrel"], removeFillers: false),
            "Context: \(WritingStyle.email.promptHint!)\nVocabulary: Kestrel\n\(line)\n<dictation>Um, hi.</dictation>")
        XCTAssertEqual(
            CleanupPrompt.userContentPrefix(dictationPrefix: "Um, hi", removeFillers: false),
            "\(line)\n<dictation>Um, hi")
    }

    func testRemovingFillersIsTheDefaultAndAddsNothing() {
        XCTAssertEqual(
            CleanupPrompt.userContent(dictation: "Hi.", style: .chat, vocabulary: ["Kestrel"], removeFillers: true),
            "Context: \(WritingStyle.chat.promptHint!)\nVocabulary: Kestrel\n<dictation>Hi.</dictation>")
        XCTAssertEqual(
            CleanupPrompt.messages(dictation: "Hi.", removeFillers: true), CleanupPrompt.messages(dictation: "Hi."))
    }

    func testKeepingFillersLeavesTheCachedPrefixAlone() {
        let keeping = CleanupPrompt.messages(dictation: "Um, hi.", removeFillers: false)
        XCTAssertEqual(Array(keeping.dropLast()), CleanupPrompt.prefixMessages)
        XCTAssertEqual(
            keeping.last,
            ChatMessage(role: "user", content: CleanupPrompt.userContent(dictation: "Um, hi.", removeFillers: false)))
        XCTAssertFalse(render(CleanupPrompt.prefixMessages).contains("Fillers:"))
    }

    func testTheOutputBudgetIsTwiceTheInputPlusRoomForMarkup() {
        XCTAssertEqual(CleanupPrompt.maxOutputTokens(forInputTokens: 0), 48)
        XCTAssertEqual(CleanupPrompt.maxOutputTokens(forInputTokens: 10), 68)
        XCTAssertEqual(CleanupPrompt.maxOutputTokens(forInputTokens: 250), 548)
    }
}
