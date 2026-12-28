public struct DictionaryHint: Codable, Equatable, Sendable {
    public var heard: String
    public var term: String

    public init(heard: String, term: String) {
        self.heard = heard
        self.term = term
    }
}

public enum DictionaryHints {
    private struct Candidate {
        var words: Range<Int>
        var distance: Int
        var hint: DictionaryHint
    }

    public static func find(in text: String, terms: [String]) -> [DictionaryHint] {
        let keyedTerms = terms.compactMap { term -> (term: String, spelling: String, key: [Character])? in
            let key = Array(PhoneticKey.key(term))
            return key.count >= 4 ? (term, term.lowercased(), key) : nil
        }
        guard !keyedTerms.isEmpty else { return [] }

        let words = DictionaryTokens.words(in: text)
        var candidates: [Candidate] = []
        var exactWords: [String: Set<Int>] = [:]
        for start in words.indices {
            for end in start..<min(start + 3, words.count) {
                let span = start..<(end + 1)
                let heard = String(text[words[start].startIndex..<words[end].endIndex])
                let key = Array(PhoneticKey.key(heard))
                guard key.count >= 3 else { continue }
                let lowercased = heard.lowercased()
                for (term, spelling, termKey) in keyedTerms {
                    if lowercased == spelling {
                        exactWords[term, default: []].formUnion(span)
                        continue
                    }
                    guard let distance = distanceWithinOne(key, termKey) else { continue }
                    candidates.append(
                        Candidate(words: span, distance: distance, hint: DictionaryHint(heard: heard, term: term))
                    )
                }
            }
        }

        // Resolve overlaps by distance and span length before restoring transcript order.
        let ranked = candidates.sorted {
            ($0.distance, $0.words.count, $0.words.lowerBound) < ($1.distance, $1.words.count, $1.words.lowerBound)
        }
        var usedWords: Set<Int> = []
        let selected = ranked.filter { candidate in
            // A neighboring word can make an exact mention look like a longer sound-alike.
            if let exact = exactWords[candidate.hint.term], !exact.isDisjoint(with: candidate.words) { return false }
            guard usedWords.isDisjoint(with: candidate.words) else { return false }
            usedWords.formUnion(candidate.words)
            return true
        }
        var seen: [String: Set<String>] = [:]
        return selected.sorted { $0.words.lowerBound < $1.words.lowerBound }.compactMap { candidate in
            let hint = candidate.hint
            return seen[hint.heard.lowercased(), default: []].insert(hint.term).inserted ? hint : nil
        }
    }

    private static func distanceWithinOne(_ lhs: [Character], _ rhs: [Character]) -> Int? {
        guard abs(lhs.count - rhs.count) <= 1 else { return nil }
        var shared = 0
        while shared < min(lhs.count, rhs.count), lhs[shared] == rhs[shared] {
            shared += 1
        }
        if shared == lhs.count, shared == rhs.count { return 0 }

        // The first difference consumes the only allowed insertion, deletion, or substitution.
        let lhsStart = lhs.count >= rhs.count ? shared + 1 : shared
        let rhsStart = rhs.count >= lhs.count ? shared + 1 : shared
        return lhs[lhsStart...].elementsEqual(rhs[rhsStart...]) ? 1 : nil
    }
}
