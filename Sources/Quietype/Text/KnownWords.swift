import AppKit
import Foundation

/// Whether a word is a real English word, so the personal dictionary only fixes sound-alikes
/// that aren't ("Versel" → "Vercel", never "for sale") and suggestions skip ordinary words.
///
/// Backed by the system spell checker and cached, so it can be called from any thread: only words
/// it hasn't seen hop to the main thread. Words in the user's dictionary terms always count as known.
final class KnownWords: @unchecked Sendable {
    private let lock = NSLock()
    private var cache: [String: Bool] = [:]
    private var userWords: Set<String> = []
    /// Enough for every distinct word in a long history; past it the cache starts over.
    private let cacheLimit = 50_000

    /// The checker to hand to `DictationContext` and `DictionarySuggester`.
    var checker: @Sendable (String) -> Bool { { [self] word in isKnown(word) } }

    /// Replaces the words that count as known because they're in the user's dictionary.
    func setUserTerms(_ terms: [String]) {
        let words = terms.flatMap { Self.words(in: $0) }
        lock.withLock { userWords = Set(words) }
    }

    func isKnown(_ word: String) -> Bool {
        let key = Self.normalized(word)
        guard key.contains(where: \.isLetter) else { return true }
        if let known = lock.withLock({ userWords.contains(key) ? true : cache[key] }) { return known }
        let known = Self.onMain { Self.spellCheck(key) }
        store([key: known])
        return known
    }

    /// Checks every uncached word in `texts` in a few main-thread hops instead of one per word, so
    /// scanning a long history doesn't keep the main thread busy word by word.
    func prefetch(_ texts: [String]) {
        var seen = Set<String>()
        let uncached = lock.withLock {
            texts.flatMap { Self.words(in: $0) }.filter {
                !userWords.contains($0) && cache[$0] == nil && seen.insert($0).inserted
            }
        }
        var start = uncached.startIndex
        while start < uncached.endIndex {
            let end = min(start + 200, uncached.endIndex)
            let batch = Array(uncached[start..<end])
            store(Self.onMain { Dictionary(uniqueKeysWithValues: batch.map { ($0, Self.spellCheck($0)) }) })
            start = end
        }
    }

    private func store(_ results: [String: Bool]) {
        lock.withLock {
            if cache.count + results.count > cacheLimit { cache.removeAll(keepingCapacity: true) }
            cache.merge(results) { _, new in new }
        }
    }

    private static func normalized(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: CharacterSet.letters.union(.decimalDigits).inverted)
    }

    private static func words(in text: String) -> [String] {
        text.split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }
            .map { normalized(String($0)) }
            .filter { $0.contains(where: \.isLetter) }
    }

    private static func onMain<T: Sendable>(_ work: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated(work) }
        return DispatchQueue.main.sync { MainActor.assumeIsolated(work) }
    }

    /// A word is known if the spell checker finds nothing misspelled in it, lowercased or capitalized,
    /// so names count ("paris" is known because "Paris" is).
    @MainActor private static func spellCheck(_ word: String) -> Bool {
        [word, word.capitalized].contains { form in
            NSSpellChecker.shared.checkSpelling(
                of: form, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }
}
