import Foundation

public struct DictationSample: Sendable, Equatable {
    public let text: String
    public let date: Date
    public let appBundleID: String

    public init(text: String, date: Date, appBundleID: String) {
        self.text = text
        self.date = date
        self.appBundleID = appBundleID
    }
}

public struct DictionarySuggestion: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case retryBurst
        case spellingVariants
        case spelledOut
    }

    public let kind: Kind
    public let variants: [String]
    public let suggestedTerm: String?
    public let occurrences: Int

    public init(kind: Kind, variants: [String], suggestedTerm: String?, occurrences: Int) {
        self.kind = kind
        self.variants = variants
        self.suggestedTerm = suggestedTerm
        self.occurrences = occurrences
    }
}

public enum DictionarySuggester: Sendable, Equatable {
    public static func suggest(
        from samples: [DictationSample], existingTerms: [String], isKnownWord: (String) -> Bool
    ) -> [DictionarySuggestion] {
        let samples = samples.sorted { $0.date < $1.date }
        let words = samples.map { DictionaryTokens.words(in: $0.text) }
        let existing = Set(existingTerms.map { $0.lowercased() })
        let groups = [
            retryBursts(in: samples),
            spellingVariants(in: words, isKnownWord: isKnownWord),
            // Spelling out a real word ("B-O-D-Y") is emphasis, not a missing term.
            spelledOut(in: words).filter { !isKnownWord($0.suggestedTerm ?? "") },
        ]
        return groups.flatMap { suggestions in
            suggestions.filter { suggestion in
                if let term = suggestion.suggestedTerm, existing.contains(term.lowercased()) { return false }
                return !suggestion.variants.contains { existing.contains($0.lowercased()) }
            }.sorted { $0.occurrences > $1.occurrences }
        }
    }

    private static func retryBursts(in samples: [DictationSample]) -> [DictionarySuggestion] {
        let trimming = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var suggestions: [DictionarySuggestion] = []
        var variants = Variants()
        var firstKey = ""
        var previous: DictationSample?

        func finishBurst() {
            if variants.occurrences >= 2 {
                suggestions.append(
                    DictionarySuggestion(
                        kind: .retryBurst, variants: variants.spellings, suggestedTerm: nil,
                        occurrences: variants.occurrences
                    ))
            }
            variants = Variants()
        }

        for sample in samples {
            let key = PhoneticKey.key(sample.text)
            guard key.count >= 3, sample.text.split(whereSeparator: \.isWhitespace).count <= 3 else {
                finishBurst()
                previous = nil
                continue
            }
            if previous?.appBundleID != sample.appBundleID
                || previous.map({ sample.date.timeIntervalSince($0.date) > 45 }) == true
                || !withinOneEdit(key, firstKey)
            {
                finishBurst()
                firstKey = key
            }
            variants.add(sample.text.trimmingCharacters(in: trimming))
            previous = sample
        }
        finishBurst()
        return suggestions
    }

    private static func withinOneEdit(_ lhs: String, _ rhs: String) -> Bool {
        var left = lhs[...]
        var right = rhs[...]
        while let first = left.first, first == right.first {
            left = left.dropFirst()
            right = right.dropFirst()
        }

        // After the common prefix, the only edit can be at the first differing character.
        switch left.count - right.count {
        case 0: return left.dropFirst() == right.dropFirst()
        case 1: return left.dropFirst() == right
        case -1: return left == right.dropFirst()
        default: return false
        }
    }

    private static func spellingVariants(
        in samples: [[Substring]], isKnownWord: (String) -> Bool
    ) -> [DictionarySuggestion] {
        var groups = VariantGroups()
        for words in samples {
            for word in words where word.count >= 4 {
                let spelling = String(word)
                let key = PhoneticKey.key(spelling)
                if key.count >= 4, !isKnownWord(spelling) {
                    groups.add(spelling, for: key)
                }
            }
        }
        return groups.ordered.compactMap { group in
            guard group.variants.spellings.count >= 2, group.variants.occurrences >= 3 else { return nil }
            return DictionarySuggestion(
                kind: .spellingVariants, variants: group.variants.spellings, suggestedTerm: group.variants.preferred,
                occurrences: group.variants.occurrences
            )
        }
    }

    private static func spelledOut(in samples: [[Substring]]) -> [DictionarySuggestion] {
        var groups = VariantGroups()
        for words in samples {
            var start = 0
            while start < words.count {
                let first = words[start]
                var end = start + 1
                if first.count == 1, first.first?.isLetter == true {
                    let text = first.base
                    while end < words.count, words[end].count == 1, words[end].first?.isLetter == true {
                        let separator = text[words[end - 1].endIndex..<words[end].startIndex]
                        guard separator == " " || separator == "-" else { break }
                        end += 1
                    }
                    if end - start >= 3 {
                        let key = words[start..<end].joined().lowercased()
                        let span = text[first.startIndex..<words[end - 1].endIndex]
                        groups.add(String(span), for: key)
                    }
                }
                start = end
            }
        }
        return groups.ordered.map { group in
            DictionarySuggestion(
                kind: .spelledOut, variants: group.variants.spellings, suggestedTerm: group.key.capitalized,
                occurrences: group.variants.occurrences
            )
        }
    }

    private struct Variants {
        private(set) var spellings: [String] = []
        private(set) var occurrences = 0
        private var counts: [String: Int] = [:]

        var preferred: String? {
            spellings.max { counts[$0.lowercased(), default: 0] < counts[$1.lowercased(), default: 0] }
        }

        mutating func add(_ spelling: String) {
            let lowercased = spelling.lowercased()
            if counts[lowercased] == nil { spellings.append(spelling) }
            counts[lowercased, default: 0] += 1
            occurrences += 1
        }
    }

    private struct VariantGroups {
        private(set) var ordered: [(key: String, variants: Variants)] = []
        private var indices: [String: Int] = [:]

        mutating func add(_ spelling: String, for key: String) {
            let index = indices[key, default: ordered.count]
            if index == ordered.count {
                indices[key] = index
                ordered.append((key, Variants()))
            }
            ordered[index].variants.add(spelling)
        }
    }
}
