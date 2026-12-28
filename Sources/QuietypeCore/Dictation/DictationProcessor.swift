import Foundation

public enum CleanupMode: String, Codable, Sendable, CaseIterable {
    /// Rules only: fillers, stutters, "start over", basic "scratch that". No LLM.
    case rulesOnly
    /// Rules, plus the LLM when the transcript has cleanup cues or possible dictionary mishearings.
    case smart
    /// Rules, then the LLM on every dictation.
    case always
}

/// Rewrites a dictation with an LLM. Implemented on macOS by the llama.cpp runner.
public protocol TextCleaner: Sendable {
    /// `removeFillers` off asks the model to keep "um", "you know" and the like as spoken.
    func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool
    ) async throws -> String
    func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        hints: [DictionaryHint]
    ) async throws -> String
}

extension TextCleaner {
    public func clean(
        _ dictation: String, style: WritingStyle, vocabulary: [String], removeFillers: Bool,
        hints: [DictionaryHint]
    ) async throws -> String {
        try await clean(dictation, style: style, vocabulary: vocabulary, removeFillers: removeFillers)
    }

    public func clean(_ dictation: String, style: WritingStyle, vocabulary: [String]) async throws -> String {
        try await clean(dictation, style: style, vocabulary: vocabulary, removeFillers: true)
    }
}

public struct DictationContext: Sendable {
    public var style: WritingStyle
    public var mode: CleanupMode
    public var dictionary: PersonalDictionary
    public var snippets: Snippets
    public var appendTrailingSpace: Bool
    /// Off keeps filler words as spoken, in both the rules pass and the LLM's instructions.
    public var removeFillers: Bool
    /// Whether a word is a real word, so the dictionary only fixes sound-alikes that aren't
    /// ("Versel" → "Vercel", never "for sale"). The default treats every word as real, which turns
    /// that fuzzy matching off.
    public var isKnownWord: @Sendable (String) -> Bool

    public init(
        style: WritingStyle = .standard, mode: CleanupMode = .smart,
        dictionary: PersonalDictionary = PersonalDictionary(),
        snippets: Snippets = Snippets(), appendTrailingSpace: Bool = true,
        removeFillers: Bool = true,
        isKnownWord: @escaping @Sendable (String) -> Bool = { _ in true }
    ) {
        self.style = style
        self.mode = mode
        self.dictionary = dictionary
        self.snippets = snippets
        self.appendTrailingSpace = appendTrailingSpace
        self.removeFillers = removeFillers
        self.isKnownWord = isKnownWord
    }
}

public struct ProcessedDictation: Codable, Equatable, Sendable {
    public enum Path: String, Codable, Sendable {
        case rules
        case llm
        /// The LLM ran but its answer failed the guard or errored.
        case llmRejected
    }

    public var raw: String
    public var text: String
    public var path: Path
    public var note: String?
    public var rulesSeconds: Double
    public var llmSeconds: Double?
    /// Snippet triggers that were expanded.
    public var snippets: [String]? = nil
}

/// Everything between the transcript and the text that gets pasted.
public struct DictationProcessor: Sendable {
    public var cleaner: TextCleaner?

    public init(cleaner: TextCleaner?) {
        self.cleaner = cleaner
    }

    public func process(_ raw: String, context: DictationContext) async -> ProcessedDictation {
        let started = Date()
        let rules = Rules.apply(raw, removeFillers: context.removeFillers)
        let rulesSeconds = Date().timeIntervalSince(started)

        var cleanedText: String?
        var path = ProcessedDictation.Path.rules
        var note: String?
        var llmSeconds: Double?

        if let cleaner, context.mode != .rulesOnly, !rules.text.isEmpty {
            let hints = DictionaryHints.find(in: rules.text, terms: context.dictionary.terms)
            if Self.shouldClean(rules, mode: context.mode, hints: hints) {
                let llmStarted = Date()
                do {
                    let vocabulary = Self.cleanupVocabulary(for: rules.text, context: context)
                    let output = try await cleaner.clean(
                        rules.text, style: context.style, vocabulary: vocabulary, removeFillers: context.removeFillers,
                        hints: hints
                    )
                    switch OutputGuard.check(input: rules.text, output: output, cues: rules.cues) {
                    case let .accepted(cleaned):
                        cleanedText = cleaned
                        path = .llm
                    case let .rejected(reason):
                        path = .llmRejected
                        note = "\(reason): \(output.prefix(200))"
                    }
                } catch {
                    path = .llmRejected
                    note = "cleanup failed: \(error)"
                }
                llmSeconds = Date().timeIntervalSince(llmStarted)
            }
        }

        return Self.postProcess(
            raw: raw, rulesText: rules.text, rulesSeconds: rulesSeconds, cleanedText: cleanedText,
            path: path, note: note, llmSeconds: llmSeconds, context: context
        )
    }

    public static func shouldClean(_ rules: RulesResult, mode: CleanupMode, hints: [DictionaryHint]) -> Bool {
        mode == .always || (mode == .smart && (rules.needsLLM || !hints.isEmpty))
    }

    /// True when `raw` will require the cleanup LLM under `context` (always in `.always` mode for
    /// non-empty text, or when a cleanup cue / dictionary hint is present in `.smart` mode).
    public static func needsLLM(_ raw: String, context: DictationContext) -> Bool {
        guard context.mode != .rulesOnly else { return false }
        let rules = Rules.apply(raw, removeFillers: context.removeFillers)
        guard !rules.text.isEmpty else { return false }
        let hints = DictionaryHints.find(in: rules.text, terms: context.dictionary.terms)
        return shouldClean(rules, mode: context.mode, hints: hints)
    }

    static func postProcess(
        raw: String,
        rulesText: String,
        rulesSeconds: Double,
        cleanedText: String?,
        path: ProcessedDictation.Path,
        note: String?,
        llmSeconds: Double?,
        context: DictationContext
    ) -> ProcessedDictation {
        var text = path == .llm ? (cleanedText ?? rulesText) : rulesText
        if path != .llm { text = Rules.applyFallbackCorrections(text) }
        text = context.dictionary.apply(to: text, isKnownWord: context.isKnownWord)
        text = Self.finalize(text, style: context.style)
        // Last, so neither the LLM nor the dictionary touches the stored text, and the code-style
        // period is decided on what was said rather than on the dots inside a URL.
        let expansion = context.snippets.expand(text)
        text = expansion.text
        if context.appendTrailingSpace {
            text = Self.appendingTrailingSpace(to: text, style: context.style, expandedSnippet: !expansion.used.isEmpty)
        }

        return ProcessedDictation(
            raw: raw, text: text, path: path, note: note, rulesSeconds: rulesSeconds, llmSeconds: llmSeconds,
            snippets: expansion.used.isEmpty ? nil : expansion.used
        )
    }

    /// What the LLM is told to spell exactly: the dictionary's terms plus the snippet triggers said
    /// in this dictation, so a trigger isn't reworded ("first my GitHub" → "1. GitHub") before it
    /// can expand. Only triggers go to the LLM, never the stored text.
    public static func cleanupVocabulary(for text: String, context: DictationContext) -> [String] {
        context.dictionary.terms + context.snippets.expand(text).used
    }

    /// Trims, and drops the period after a single phrase in a terminal or editor.
    static func finalize(_ text: String, style: WritingStyle) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if style == .code, !result.contains("\n"), result.hasSuffix("."), !result.dropLast().contains(".") {
            result.removeLast()
        }
        return result
    }

    /// Adds a space after a finished sentence so back-to-back dictations don't run together. An
    /// expanded snippet counts as finished: it may have swallowed the period ("My calendly link."
    /// is just the URL), and the next dictation would otherwise run into it.
    static func appendingTrailingSpace(to text: String, style: WritingStyle, expandedSnippet: Bool) -> String {
        guard style != .code, !text.isEmpty, !text.contains("\n"), let last = text.last else { return text }
        return expandedSnippet || ".!?,;:".contains(last) ? text + " " : text
    }
}
