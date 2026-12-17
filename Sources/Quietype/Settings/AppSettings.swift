import Combine
import Foundation
import QuietypeCore
import QuietypeKit

/// User preferences, persisted in UserDefaults.
final class AppSettings: ObservableObject {
    private enum Key {
        static let dictationKey = "dictationKey"
        static let holdToTalkEnabled = "holdToTalkEnabled"
        static let doubleTapEnabled = "doubleTapEnabled"
        static let speechModel = "speechModel"
        static let cleanupMode = "cleanupMode"
        static let cleanupModelID = "cleanupModelID"
        static let dictionaryText = "dictionaryText"
        static let snippets = "snippets"
        static let appendTrailingSpace = "appendTrailingSpace"
        static let playSounds = "playSounds"
        static let keepHistory = "keepHistory"
        static let removeFillerWords = "removeFillerWords"
        static let trackUsageStats = "trackUsageStats"
        static let speculativeDecoding = "speculativeDecoding"
        static let hasCompletedSetup = "hasCompletedSetup"
        static let dismissedSuggestions = "dismissedDictionarySuggestions"
    }

    private let defaults = UserDefaults.standard

    @Published var dictationKey: DictationKey {
        didSet { defaults.set(dictationKey.rawValue, forKey: Key.dictationKey) }
    }
    @Published var holdToTalkEnabled: Bool {
        didSet { defaults.set(holdToTalkEnabled, forKey: Key.holdToTalkEnabled) }
    }
    @Published var doubleTapEnabled: Bool {
        didSet { defaults.set(doubleTapEnabled, forKey: Key.doubleTapEnabled) }
    }
    @Published var speechModel: ParakeetTranscriber.Variant {
        didSet { defaults.set(speechModel.rawValue, forKey: Key.speechModel) }
    }
    @Published var cleanupMode: CleanupMode { didSet { defaults.set(cleanupMode.rawValue, forKey: Key.cleanupMode) } }
    @Published var cleanupModelID: String { didSet { defaults.set(cleanupModelID, forKey: Key.cleanupModelID) } }
    @Published var dictionaryText: String { didSet { defaults.set(dictionaryText, forKey: Key.dictionaryText) } }
    @Published var snippets: [Snippet] {
        didSet { defaults.set(try? JSONEncoder().encode(snippets), forKey: Key.snippets) }
    }
    @Published var appendTrailingSpace: Bool {
        didSet { defaults.set(appendTrailingSpace, forKey: Key.appendTrailingSpace) }
    }
    @Published var playSounds: Bool { didSet { defaults.set(playSounds, forKey: Key.playSounds) } }
    /// Off: new dictations aren't written to the history file. Entries already there stay until cleared.
    @Published var keepHistory: Bool { didSet { defaults.set(keepHistory, forKey: Key.keepHistory) } }
    /// On: filler words ("um", "uh", "like", "you know", "sort of") are stripped during cleanup.
    @Published var removeFillerWords: Bool {
        didSet { defaults.set(removeFillerWords, forKey: Key.removeFillerWords) }
    }
    /// On: aggregate numeric stats (word counts, pace, top apps — never transcript text) are saved locally.
    @Published var trackUsageStats: Bool {
        didSet { defaults.set(trackUsageStats, forKey: Key.trackUsageStats) }
    }
    @Published var speculativeDecoding: Bool {
        didSet { defaults.set(speculativeDecoding, forKey: Key.speculativeDecoding) }
    }
    @Published var hasCompletedSetup: Bool { didSet { defaults.set(hasCompletedSetup, forKey: Key.hasCompletedSetup) } }
    /// Dictionary suggestions the user dismissed, by `DictionarySuggestion.dismissalKey`, so they stay hidden.
    @Published var dismissedSuggestions: Set<String> {
        didSet { defaults.set(dismissedSuggestions.sorted(), forKey: Key.dismissedSuggestions) }
    }

    init() {
        dictationKey = DictationKey(rawValue: defaults.string(forKey: Key.dictationKey) ?? "") ?? .rightOption
        holdToTalkEnabled = defaults.object(forKey: Key.holdToTalkEnabled) as? Bool ?? true
        doubleTapEnabled = defaults.object(forKey: Key.doubleTapEnabled) as? Bool ?? true
        speechModel = ParakeetTranscriber.Variant(rawValue: defaults.string(forKey: Key.speechModel) ?? "") ?? .ultra
        cleanupMode = CleanupMode(rawValue: defaults.string(forKey: Key.cleanupMode) ?? "") ?? .smart
        cleanupModelID = defaults.string(forKey: Key.cleanupModelID) ?? CleanupModel.qwen3_4B.id
        dictionaryText = defaults.string(forKey: Key.dictionaryText) ?? ""
        snippets =
            defaults.data(forKey: Key.snippets).flatMap { try? JSONDecoder().decode([Snippet].self, from: $0) } ?? []
        appendTrailingSpace = defaults.object(forKey: Key.appendTrailingSpace) as? Bool ?? true
        playSounds = defaults.object(forKey: Key.playSounds) as? Bool ?? true
        keepHistory = defaults.object(forKey: Key.keepHistory) as? Bool ?? true
        removeFillerWords = defaults.object(forKey: Key.removeFillerWords) as? Bool ?? true
        trackUsageStats = defaults.object(forKey: Key.trackUsageStats) as? Bool ?? true
        speculativeDecoding = defaults.object(forKey: Key.speculativeDecoding) as? Bool ?? true
        hasCompletedSetup = defaults.bool(forKey: Key.hasCompletedSetup)
        dismissedSuggestions = Set(defaults.stringArray(forKey: Key.dismissedSuggestions) ?? [])
    }

    var cleanupModel: CleanupModel { CleanupModel.with(id: cleanupModelID) ?? .qwen3_4B }
    var dictionary: PersonalDictionary { PersonalDictionary(parsing: dictionaryText) }

    var dictationHint: String {
        let key = dictationKey.displayName
        switch (holdToTalkEnabled, doubleTapEnabled) {
        case (true, true):
            return "Hold \(key) and release to finish. Double-tap for hands-free, tap again to finish. Esc cancels."
        case (true, false):
            return "Hold \(key) to dictate, release to finish. Esc cancels."
        case (false, true):
            return "Double-tap \(key) to dictate hands-free, tap again to finish. Esc cancels."
        case (false, false):
            return "The dictation hotkey is off."
        }
    }
}
