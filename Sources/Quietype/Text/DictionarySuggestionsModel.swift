import Combine
import Foundation
import QuietypeCore

/// A suggestion waiting for the user, with the dictation it came from.
struct PendingSuggestion: Identifiable, Equatable, Sendable {
    let suggestion: DictionarySuggestion
    /// Where it was heard, for the review window. Nil if the history no longer has it.
    let context: SuggestionContext?

    var id: String { suggestion.dismissalKey }
    var kind: DictionarySuggestion.Kind { suggestion.kind }

    /// How the menu names it: the term, or the last thing tried with a question mark for a retry.
    var shortName: String {
        suggestion.suggestedTerm ?? suggestion.variants.last.map { "\($0)?" } ?? ""
    }
}

/// An excerpt of the raw transcript a suggestion was found in.
struct SuggestionContext: Equatable, Sendable {
    let text: String
    /// Spellings to mark in `text`.
    let highlights: [String]
    let appBundleID: String?
    let date: Date
}

/// The dictionary suggestions both the Dictionary tab and the menu bar show, so their counts agree.
///
/// Rescans the history off the main thread whenever it or the dictionary changes (debounced), then
/// hides what the user dismissed for good (persisted) or put off with Not now (this session only).
@MainActor
final class DictionarySuggestionsModel: ObservableObject {
    @Published private(set) var pending: [PendingSuggestion] = []

    let knownWords: KnownWords
    private let settings: AppSettings
    private var found: [PendingSuggestion] = []
    /// Put off with Not now; they come back the next time Quietype starts.
    private var skipped: Set<String> = []
    private var scan: Task<Void, Never>?
    private var generation = 0
    private var hasScanned = false
    private var cancellables: Set<AnyCancellable> = []

    init(settings: AppSettings, knownWords: KnownWords) {
        self.settings = settings
        self.knownWords = knownWords
        // `$dismissedSuggestions` delivers the new value before the property changes, so use the value.
        settings.$dismissedSuggestions.dropFirst().sink { [weak self] dismissed in
            self?.refreshPending(dismissed: dismissed)
        }.store(in: &cancellables)
    }

    /// Starts rescanning whenever the history or the dictionary changes. Waits out typing in the
    /// dictionary editor and bursts of history updates.
    func watch(history: AnyPublisher<[HistoryEntry], Never>) {
        history.combineLatest(settings.$dictionaryText)
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] history, text in
                self?.rescan(history: history, dictionary: PersonalDictionary(parsing: text))
            }.store(in: &cancellables)
    }

    // MARK: Actions

    /// Whether `term` can go in the dictionary as a line of its own.
    static func isValidTerm(_ term: String) -> Bool {
        !term.isEmpty && !term.contains("->") && !term.hasPrefix("#")
    }

    /// Variants a retry burst would also map to `term`: only ones made entirely of unknown words,
    /// so "Versel" can become "Vercel" but "for sale" never does.
    func replacedVariants(of pending: PendingSuggestion, by term: String) -> [String] {
        guard pending.kind == .retryBurst else { return [] }
        return pending.suggestion.unknownVariants(excluding: term, knownWords: knownWords)
    }

    /// The dictionary lines adding a suggestion writes: its term, or for a retry burst the term the
    /// user typed plus a replacement for each variant `replacedVariants` allows.
    func lines(for pending: PendingSuggestion, term: String?) -> [String] {
        if pending.kind == .retryBurst {
            guard let term = term?.trimmingCharacters(in: .whitespacesAndNewlines), Self.isValidTerm(term) else {
                return []
            }
            return [term] + replacedVariants(of: pending, by: term).map { "\($0) -> \(term)" }
        }
        return pending.suggestion.suggestedTerm.map { [$0] } ?? []
    }

    /// Appends the suggestion's lines the dictionary doesn't already have and stops suggesting it.
    /// Returns the lines it appended.
    @discardableResult
    func add(_ pending: PendingSuggestion, term: String? = nil) -> [String] {
        let lines = lines(for: pending, term: term)
        guard !lines.isEmpty else { return [] }
        let dictionary = settings.dictionary
        let terms = Set(dictionary.terms.map { $0.lowercased() })
        let sources = Set(dictionary.replacements.map { $0.from.lowercased() })
        let newLines = lines.filter { line in
            guard let arrow = line.range(of: "->") else { return !terms.contains(line.lowercased()) }
            return !sources.contains(line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces).lowercased())
        }
        if !newLines.isEmpty {
            var text = settings.dictionaryText
            if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
            settings.dictionaryText = text + newLines.joined(separator: "\n")
        }
        // A retry whose variants are all real words leaves nothing for the next scan to match, so
        // remember it was handled.
        settings.dismissedSuggestions.insert(pending.id)
        return newLines
    }

    /// Hides a suggestion until Quietype quits (Not now).
    func notNow(_ pending: PendingSuggestion) {
        skipped.insert(pending.id)
        refreshPending()
    }

    /// Hides a suggestion for good.
    func neverSuggest(_ pending: PendingSuggestion) {
        settings.dismissedSuggestions.insert(pending.id)
    }

    // MARK: Scanning

    private func rescan(history: [HistoryEntry], dictionary: PersonalDictionary) {
        scan?.cancel()
        generation += 1
        let generation = generation
        let knownWords = knownWords
        // The first scan waits a little, so it doesn't compete with loading the models at launch.
        let delay: Duration = hasScanned ? .zero : .seconds(2)
        scan = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
            }
            let found = await Task.detached(priority: .utility) {
                DictionarySuggestions.compute(history: history, dictionary: dictionary, knownWords: knownWords)
            }.value
            guard let self, !Task.isCancelled, generation == self.generation else { return }
            self.found = found
            self.hasScanned = true
            self.refreshPending()
        }
    }

    private func refreshPending(dismissed: Set<String>? = nil) {
        let dismissed = dismissed ?? settings.dismissedSuggestions
        let visible = found.filter { !dismissed.contains($0.id) && !skipped.contains($0.id) }
        if visible != pending { pending = visible }
    }
}

extension DictionarySuggestion {
    /// Identifies a suggestion across launches, so a dismissed one stays hidden: its kind and spellings.
    var dismissalKey: String {
        let kind =
            switch self.kind {
            case .retryBurst: "retryBurst"
            case .spellingVariants: "spellingVariants"
            case .spelledOut: "spelledOut"
            }
        return ([kind] + variants.map { $0.lowercased() }.sorted()).joined(separator: "|")
    }

    /// Variants whose every word isn't a real word, so mapping them to a term can't swallow
    /// something the user meant to say ("Versel" can become "Vercel", "for sale" never does).
    func unknownVariants(excluding term: String, knownWords: KnownWords) -> [String] {
        variants.filter { variant in
            let words = variant.split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }
            return !words.isEmpty && variant.lowercased() != term.lowercased() && !variant.contains("->")
                && !variant.hasPrefix("#") && words.allSatisfy { !knownWords.isKnown(String($0)) }
        }
    }
}

enum DictionarySuggestions {
    /// Scans the history for words worth adding to the dictionary. Slow on a long history, so call
    /// it off the main thread.
    static func compute(
        history: [HistoryEntry], dictionary: PersonalDictionary, knownWords: KnownWords
    ) -> [PendingSuggestion] {
        let samples = history.map {
            DictationSample(text: $0.result.raw, date: $0.date, appBundleID: $0.appBundleID ?? "")
        }
        knownWords.prefetch(samples.map(\.text))
        let found = DictionarySuggester.suggest(
            from: samples, existingTerms: dictionary.terms + dictionary.replacements.map(\.from),
            isKnownWord: knownWords.checker
        )

        // The same retries can come up more than once; show them as one suggestion.
        var merged: [DictionarySuggestion] = []
        var indices: [String: Int] = [:]
        for suggestion in found {
            if let index = indices[suggestion.dismissalKey] {
                let first = merged[index]
                merged[index] = DictionarySuggestion(
                    kind: first.kind, variants: first.variants, suggestedTerm: first.suggestedTerm,
                    occurrences: first.occurrences + suggestion.occurrences
                )
            } else {
                indices[suggestion.dismissalKey] = merged.count
                merged.append(suggestion)
            }
        }
        return merged.enumerated().sorted { lhs, rhs in
            (rank(lhs.element.kind), lhs.offset) < (rank(rhs.element.kind), rhs.offset)
        }.map { PendingSuggestion(suggestion: $0.element, context: context(for: $0.element, in: history)) }
    }

    /// Surest first: repeated misspellings, then spelled-out words, then retries.
    private static func rank(_ kind: DictionarySuggestion.Kind) -> Int {
        switch kind {
        case .spellingVariants: 0
        case .spelledOut: 1
        case .retryBurst: 2
        }
    }

    /// The newest dictation a suggestion came from. For a retry burst, the tries themselves.
    static func context(for suggestion: DictionarySuggestion, in history: [HistoryEntry]) -> SuggestionContext? {
        switch suggestion.kind {
        case .retryBurst:
            let trimming = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
            let variants = Set(suggestion.variants.map { $0.lowercased() })
            let isTry = { (entry: HistoryEntry) in
                variants.contains(entry.result.raw.trimmingCharacters(in: trimming).lowercased())
            }
            // History is newest first, so the burst is the newest try and the ones right before it.
            guard let newest = history.firstIndex(where: isTry) else { return nil }
            var burst = [history[newest]]
            var index = newest + 1
            while index < history.count, burst.count < 4, let previous = burst.last {
                let entry = history[index]
                guard entry.appBundleID == previous.appBundleID, isTry(entry),
                    previous.date.timeIntervalSince(entry.date) <= 45
                else { break }
                burst.append(entry)
                index += 1
            }
            let text = burst.reversed().map { $0.result.raw.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: " … ")
            return SuggestionContext(
                text: text, highlights: suggestion.variants, appBundleID: history[newest].appBundleID,
                date: history[newest].date)
        case .spellingVariants, .spelledOut:
            let variants = suggestion.variants.sorted { $0.count > $1.count }
            for entry in history {
                let raw = entry.result.raw
                for variant in variants {
                    if let range = wordRange(of: variant, in: raw) {
                        return SuggestionContext(
                            text: excerpt(of: raw, around: range), highlights: suggestion.variants,
                            appBundleID: entry.appBundleID, date: entry.date)
                    }
                }
            }
            return nil
        }
    }

    /// The first case-insensitive match of `word` in `text` that isn't part of a longer word.
    private static func wordRange(of word: String, in text: String) -> Range<String.Index>? {
        guard !word.isEmpty else { return nil }
        let isWordCharacter = { (character: Character) in character.isLetter || character.isNumber }
        var searchStart = text.startIndex
        while let range = text.range(of: word, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            if !(before.map(isWordCharacter) ?? false), !(after.map(isWordCharacter) ?? false) { return range }
            searchStart = range.upperBound
        }
        return nil
    }

    /// Up to about `limit` characters of `text` around `range`, cut at spaces and marked with "…".
    static func excerpt(of text: String, around range: Range<String.Index>, limit: Int = 150) -> String {
        guard text.count > limit else { return flattened(text) }
        var start = text.index(range.lowerBound, offsetBy: -50, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(start, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        if end < range.upperBound { end = range.upperBound }
        if start > text.startIndex, let space = text[start..<range.lowerBound].firstIndex(where: \.isWhitespace) {
            start = text.index(after: space)
        }
        if end < text.endIndex, let space = text[range.upperBound..<end].lastIndex(where: \.isWhitespace) {
            end = space
        }
        var excerpt = flattened(String(text[start..<end]))
        if start > text.startIndex { excerpt = "…" + excerpt }
        if end < text.endIndex { excerpt += "…" }
        return excerpt
    }

    private static func flattened(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }
}
