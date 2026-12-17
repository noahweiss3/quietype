import Foundation

/// A sentence for the lip-reading session to show, taken from one of the user's past dictations.
public struct LipSamplePrompt: Equatable, Sendable, Identifiable {
    /// The history entry it came from.
    public var id: UUID
    /// The cleaned text, on one line.
    public var text: String
    public var appBundleID: String?
    public var date: Date
}

/// Picks sentences to mouth in the lip-reading session from the history, so the labeled clips
/// sound like what the user really dictates.
public enum LipSamplePrompts {
    /// Long enough to show the lips moving, short enough to mouth in one go.
    public static let preferredWords = 5...25
    /// Used only when there aren't enough texts in `preferredWords`.
    public static let acceptableWords = 3...40

    /// Up to `count` distinct texts in random order, those in `preferredWords` first. Texts that
    /// differ from one in `excluding` only in case, punctuation or spacing are left out.
    public static func pick(
        from history: [HistoryEntry], count: Int, excluding: Set<String> = []
    ) -> [LipSamplePrompt] {
        var generator = SystemRandomNumberGenerator()
        return pick(from: history, count: count, excluding: excluding, using: &generator)
    }

    public static func pick(
        from history: [HistoryEntry], count: Int, excluding: Set<String> = [],
        using generator: inout some RandomNumberGenerator
    ) -> [LipSamplePrompt] {
        var seen = Set(excluding.map(key))
        var preferred: [LipSamplePrompt] = []
        var fallback: [LipSamplePrompt] = []
        for entry in history {
            let text = entry.result.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            // Links and addresses aren't sentences anyone mouths.
            guard !text.contains("://"), !text.contains("@") else { continue }
            let key = key(text)
            let words = key.split(separator: " ").count
            guard acceptableWords.contains(words), seen.insert(key).inserted else { continue }
            let prompt = LipSamplePrompt(id: entry.id, text: text, appBundleID: entry.appBundleID, date: entry.date)
            if preferredWords.contains(words) {
                preferred.append(prompt)
            } else {
                fallback.append(prompt)
            }
        }
        let picked = preferred.shuffled(using: &generator) + fallback.shuffled(using: &generator)
        return Array(picked.prefix(max(count, 0)))
    }

    /// The words alone, lowercased: texts that differ only in case, punctuation or spacing look
    /// the same on the lips.
    static func key(_ text: String) -> String {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’") }
            .joined(separator: " ")
    }
}
