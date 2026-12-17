import Foundation

/// 100% local, zero-telemetry dictation usage aggregates.
///
/// Never stores raw or cleaned dictation text — only numeric totals, timing aggregates, per-app and
/// per-day rollups, hourly activity buckets, and snippet trigger counts.
public struct UsageStats: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maxDailyRetentionDays = 365

    public struct AppUsage: Codable, Equatable, Sendable {
        public var dictations: Int
        public var words: Int
        public var audioSeconds: Double

        public init(dictations: Int = 0, words: Int = 0, audioSeconds: Double = 0) {
            self.dictations = dictations
            self.words = words
            self.audioSeconds = audioSeconds
        }
    }

    public struct DailyUsage: Codable, Equatable, Sendable {
        public var dictations: Int
        public var words: Int
        public var audioSeconds: Double
        public var llmCount: Int
        public var rulesCount: Int

        public init(
            dictations: Int = 0,
            words: Int = 0,
            audioSeconds: Double = 0,
            llmCount: Int = 0,
            rulesCount: Int = 0
        ) {
            self.dictations = dictations
            self.words = words
            self.audioSeconds = audioSeconds
            self.llmCount = llmCount
            self.rulesCount = rulesCount
        }
    }

    public struct DayPoint: Equatable, Sendable, Identifiable {
        public var id: String
        public var date: Date
        public var dictations: Int
        public var words: Int
        public var audioSeconds: Double

        public init(id: String, date: Date, dictations: Int, words: Int, audioSeconds: Double) {
            self.id = id
            self.date = date
            self.dictations = dictations
            self.words = words
            self.audioSeconds = audioSeconds
        }
    }

    public struct RankedApp: Equatable, Sendable, Identifiable {
        public var id: String { bundleID }
        public var bundleID: String
        public var usage: AppUsage

        public init(bundleID: String, usage: AppUsage) {
            self.bundleID = bundleID
            self.usage = usage
        }
    }

    public struct RankedSnippet: Equatable, Sendable, Identifiable {
        public var id: String { trigger }
        public var trigger: String
        public var count: Int

        public init(trigger: String, count: Int) {
            self.trigger = trigger
            self.count = count
        }
    }

    public var version: Int
    public var firstRecorded: Date?
    public var lastRecorded: Date?
    public var totalDictations: Int
    public var totalWords: Int
    public var totalCharacters: Int
    public var totalAudioSeconds: Double
    /// Cumulative end-to-end processing time (`HistoryEntry.totalSeconds`).
    public var totalProcessingSeconds: Double
    public var totalTranscribeSeconds: Double
    /// Cumulative time spent in the LLM pass across accepted and rejected attempts.
    public var totalLLMSeconds: Double
    public var rulesCount: Int
    public var llmCount: Int
    public var llmRejectedCount: Int
    /// Estimated spoken fillers removed across recorded dictations.
    public var fillersRemoved: Int
    public var snippetExpansions: Int
    /// Trigger -> expansion count.
    public var snippetUsage: [String: Int]
    /// Bundle ID -> per-app totals (entries without a bundle ID are omitted).
    public var appUsage: [String: AppUsage]
    /// Local calendar day (`yyyy-MM-dd`) -> per-day totals, pruned to `maxDailyRetentionDays`.
    public var daily: [String: DailyUsage]
    /// 24 local-hour dictation counts (`0...23`).
    public var hourly: [Int]

    public init(
        version: Int = Self.currentVersion,
        firstRecorded: Date? = nil,
        lastRecorded: Date? = nil,
        totalDictations: Int = 0,
        totalWords: Int = 0,
        totalCharacters: Int = 0,
        totalAudioSeconds: Double = 0,
        totalProcessingSeconds: Double = 0,
        totalTranscribeSeconds: Double = 0,
        totalLLMSeconds: Double = 0,
        rulesCount: Int = 0,
        llmCount: Int = 0,
        llmRejectedCount: Int = 0,
        fillersRemoved: Int = 0,
        snippetExpansions: Int = 0,
        snippetUsage: [String: Int] = [:],
        appUsage: [String: AppUsage] = [:],
        daily: [String: DailyUsage] = [:],
        hourly: [Int] = Array(repeating: 0, count: 24)
    ) {
        self.version = version
        self.firstRecorded = firstRecorded
        self.lastRecorded = lastRecorded
        self.totalDictations = totalDictations
        self.totalWords = totalWords
        self.totalCharacters = totalCharacters
        self.totalAudioSeconds = totalAudioSeconds
        self.totalProcessingSeconds = totalProcessingSeconds
        self.totalTranscribeSeconds = totalTranscribeSeconds
        self.totalLLMSeconds = totalLLMSeconds
        self.rulesCount = rulesCount
        self.llmCount = llmCount
        self.llmRejectedCount = llmRejectedCount
        self.fillersRemoved = fillersRemoved
        self.snippetExpansions = snippetExpansions
        self.snippetUsage = snippetUsage
        self.appUsage = appUsage
        self.daily = daily
        self.hourly = Self.normalizedHourly(hourly)
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case firstRecorded
        case lastRecorded
        case totalDictations
        case totalWords
        case totalCharacters
        case totalAudioSeconds
        case totalProcessingSeconds
        case totalTranscribeSeconds
        case totalLLMSeconds
        case rulesCount
        case llmCount
        case llmRejectedCount
        case fillersRemoved
        case snippetExpansions
        case snippetUsage
        case appUsage
        case daily
        case hourly
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        firstRecorded = try container.decodeIfPresent(Date.self, forKey: .firstRecorded)
        lastRecorded = try container.decodeIfPresent(Date.self, forKey: .lastRecorded)
        totalDictations = try container.decode(Int.self, forKey: .totalDictations)
        totalWords = try container.decodeIfPresent(Int.self, forKey: .totalWords) ?? 0
        totalCharacters = try container.decodeIfPresent(Int.self, forKey: .totalCharacters) ?? 0
        totalAudioSeconds = try container.decodeIfPresent(Double.self, forKey: .totalAudioSeconds) ?? 0
        totalProcessingSeconds = try container.decodeIfPresent(Double.self, forKey: .totalProcessingSeconds) ?? 0
        totalTranscribeSeconds = try container.decodeIfPresent(Double.self, forKey: .totalTranscribeSeconds) ?? 0
        totalLLMSeconds = try container.decodeIfPresent(Double.self, forKey: .totalLLMSeconds) ?? 0
        rulesCount = try container.decodeIfPresent(Int.self, forKey: .rulesCount) ?? 0
        llmCount = try container.decodeIfPresent(Int.self, forKey: .llmCount) ?? 0
        llmRejectedCount = try container.decodeIfPresent(Int.self, forKey: .llmRejectedCount) ?? 0
        fillersRemoved = try container.decodeIfPresent(Int.self, forKey: .fillersRemoved) ?? 0
        snippetExpansions = try container.decodeIfPresent(Int.self, forKey: .snippetExpansions) ?? 0
        snippetUsage = try container.decodeIfPresent([String: Int].self, forKey: .snippetUsage) ?? [:]
        appUsage = try container.decodeIfPresent([String: AppUsage].self, forKey: .appUsage) ?? [:]
        daily = try container.decodeIfPresent([String: DailyUsage].self, forKey: .daily) ?? [:]
        let decodedHourly = try container.decodeIfPresent([Int].self, forKey: .hourly) ?? []
        hourly = Self.normalizedHourly(decodedHourly)
    }

    // MARK: Recording & Backfill

    /// Folds a single completed dictation into the local aggregates without retaining its text.
    public mutating func record(_ entry: HistoryEntry, calendar: Calendar = .current) {
        let words = entry.result.text.split(whereSeparator: \.isWhitespace).count
        let characters = entry.result.text.trimmingCharacters(in: .whitespacesAndNewlines).count
        let audioSeconds = max(0, entry.audioSeconds)
        let processingSeconds = max(0, entry.totalSeconds)
        let transcribeSeconds = max(0, entry.transcribeSeconds)
        let llmSeconds = max(0, entry.result.llmSeconds ?? 0)

        firstRecorded = firstRecorded.map { min($0, entry.date) } ?? entry.date
        lastRecorded = lastRecorded.map { max($0, entry.date) } ?? entry.date

        totalDictations += 1
        totalWords += words
        totalCharacters += characters
        totalAudioSeconds += audioSeconds
        totalProcessingSeconds += processingSeconds
        totalTranscribeSeconds += transcribeSeconds
        totalLLMSeconds += llmSeconds

        switch entry.result.path {
        case .rules:
            rulesCount += 1
        case .llm:
            llmCount += 1
        case .llmRejected:
            llmRejectedCount += 1
        }

        fillersRemoved += Self.estimatedFillersRemoved(raw: entry.result.raw, cleaned: entry.result.text)

        if let triggers = entry.result.snippets {
            for trigger in triggers where !trigger.isEmpty {
                snippetExpansions += 1
                snippetUsage[trigger, default: 0] += 1
            }
        }

        if let bundleID = entry.appBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleID.isEmpty {
            var usage = appUsage[bundleID] ?? AppUsage()
            usage.dictations += 1
            usage.words += words
            usage.audioSeconds += audioSeconds
            appUsage[bundleID] = usage
        }

        let dayKey = Self.dayKey(for: entry.date, calendar: calendar)
        var dayUsage = daily[dayKey] ?? DailyUsage()
        dayUsage.dictations += 1
        dayUsage.words += words
        dayUsage.audioSeconds += audioSeconds
        switch entry.result.path {
        case .rules:
            dayUsage.rulesCount += 1
        case .llm:
            dayUsage.llmCount += 1
        case .llmRejected:
            break
        }
        daily[dayKey] = dayUsage

        hourly = Self.normalizedHourly(hourly)
        let hour = calendar.component(.hour, from: entry.date)
        if (0..<24).contains(hour) {
            hourly[hour] += 1
        }

        pruneDaily(through: lastRecorded ?? entry.date, calendar: calendar)
    }

    /// Builds initial stats by replaying existing history entries in chronological order.
    public static func seeded(from history: [HistoryEntry], calendar: Calendar = .current) -> UsageStats {
        var stats = UsageStats()
        for entry in history.sorted(by: { $0.date < $1.date }) {
            stats.record(entry, calendar: calendar)
        }
        return stats
    }

    // MARK: Analytics & Insights

    /// Speaking speed across all recorded audio, or nil when no words or audio have been recorded.
    public var averageWordsPerMinute: Double? {
        guard totalAudioSeconds > 0, totalWords > 0 else { return nil }
        return Double(totalWords) / (totalAudioSeconds / 60.0)
    }

    /// Mean end-to-end processing time per dictation.
    public var averageLatencySeconds: Double? {
        guard totalDictations > 0 else { return nil }
        return totalProcessingSeconds / Double(totalDictations)
    }

    /// Mean time spent in the LLM pass across LLM invocations (accepted and rejected).
    public var averageLLMLatencySeconds: Double? {
        let llmRuns = llmCount + llmRejectedCount
        guard llmRuns > 0 else { return nil }
        return totalLLMSeconds / Double(llmRuns)
    }

    /// Fraction of dictations completed on the rules-only fast path (`0...1`).
    public var fastPathShare: Double {
        guard totalDictations > 0 else { return 0 }
        return Double(rulesCount) / Double(totalDictations)
    }

    /// Estimated seconds saved compared to typing `totalWords` at `typingWPM`, floored at zero.
    public func estimatedTimeSavedSeconds(typingWPM: Double = 40.0) -> Double {
        guard typingWPM > 0 else { return 0 }
        let typingSeconds = (Double(totalWords) / typingWPM) * 60.0
        return max(0, typingSeconds - totalAudioSeconds - totalProcessingSeconds)
    }

    /// Exact `count` consecutive calendar days ending at `referenceDate`, oldest first, with zero-filled gaps.
    public func recentDays(
        _ count: Int,
        through referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> [DayPoint] {
        guard count > 0 else { return [] }
        let endDay = calendar.startOfDay(for: referenceDate)
        return (0..<count).reversed().compactMap { daysAgo in
            guard let day = calendar.date(byAdding: .day, value: -daysAgo, to: endDay) else { return nil }
            let key = Self.dayKey(for: day, calendar: calendar)
            let usage = daily[key]
            return DayPoint(
                id: key,
                date: calendar.startOfDay(for: day),
                dictations: usage?.dictations ?? 0,
                words: usage?.words ?? 0,
                audioSeconds: usage?.audioSeconds ?? 0
            )
        }
    }

    /// Consecutive active days ending today or yesterday (so a streak stays alive before today's first dictation).
    public func currentStreakDays(asOf referenceDate: Date = Date(), calendar: Calendar = .current) -> Int {
        let today = calendar.startOfDay(for: referenceDate)
        let startDay: Date
        if isActiveDay(today, calendar: calendar) {
            startDay = today
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
            isActiveDay(yesterday, calendar: calendar)
        {
            startDay = yesterday
        } else {
            return 0
        }

        var streak = 0
        var offset = 0
        while let day = calendar.date(byAdding: .day, value: -offset, to: startDay),
            isActiveDay(day, calendar: calendar)
        {
            streak += 1
            offset += 1
        }
        return streak
    }

    /// Longest consecutive active-day run present in `daily`.
    public func longestStreakDays(calendar: Calendar = .current) -> Int {
        let activeDates = daily.compactMap { key, usage -> Date? in
            guard usage.dictations > 0 else { return nil }
            return Self.date(forDayKey: key, calendar: calendar)
        }.sorted()
        guard !activeDates.isEmpty else { return 0 }

        var longest = 1
        var current = 1
        for index in 1..<activeDates.count {
            let previous = activeDates[index - 1]
            let day = activeDates[index]
            if calendar.isDate(day, inSameDayAs: previous) { continue }
            if let nextDay = calendar.date(byAdding: .day, value: 1, to: previous),
                calendar.isDate(day, inSameDayAs: nextDay)
            {
                current += 1
            } else {
                current = 1
            }
            longest = max(longest, current)
        }
        return longest
    }

    /// Most-used apps sorted by words desc, dictations desc, then bundle ID asc.
    public func topApps(limit: Int = 6) -> [RankedApp] {
        guard limit > 0 else { return [] }
        return Array(
            appUsage
                .map { RankedApp(bundleID: $0.key, usage: $0.value) }
                .sorted { lhs, rhs in
                    if lhs.usage.words != rhs.usage.words { return lhs.usage.words > rhs.usage.words }
                    if lhs.usage.dictations != rhs.usage.dictations {
                        return lhs.usage.dictations > rhs.usage.dictations
                    }
                    return lhs.bundleID < rhs.bundleID
                }
                .prefix(limit)
        )
    }

    /// Most-expanded snippet triggers sorted by count desc, then trigger asc.
    public func topSnippets(limit: Int = 5) -> [RankedSnippet] {
        guard limit > 0 else { return [] }
        return Array(
            snippetUsage
                .filter { $0.value > 0 }
                .map { RankedSnippet(trigger: $0.key, count: $0.value) }
                .sorted { lhs, rhs in
                    if lhs.count != rhs.count { return lhs.count > rhs.count }
                    return lhs.trigger < rhs.trigger
                }
                .prefix(limit)
        )
    }

    /// Local hour (`0...23`) with the most dictations, or nil if nothing has been recorded.
    public var peakHour: Int? {
        guard totalDictations > 0 else { return nil }
        let buckets = Self.normalizedHourly(hourly)
        var bestHour: Int?
        var bestCount = 0
        for (hour, count) in buckets.enumerated() where count > bestCount {
            bestCount = count
            bestHour = hour
        }
        return bestHour
    }

    // MARK: Helpers

    private func isActiveDay(_ date: Date, calendar: Calendar) -> Bool {
        (daily[Self.dayKey(for: date, calendar: calendar)]?.dictations ?? 0) > 0
    }

    private mutating func pruneDaily(through referenceDate: Date, calendar: Calendar) {
        let referenceDay = calendar.startOfDay(for: referenceDate)
        guard let cutoff = calendar.date(byAdding: .day, value: -(Self.maxDailyRetentionDays - 1), to: referenceDay)
        else { return }
        let cutoffKey = Self.dayKey(for: cutoff, calendar: calendar)
        daily = daily.filter { $0.key >= cutoffKey }
    }

    static func normalizedHourly(_ buckets: [Int]) -> [Int] {
        if buckets.count == 24 { return buckets }
        if buckets.count > 24 { return Array(buckets.prefix(24)) }
        return buckets + Array(repeating: 0, count: 24 - buckets.count)
    }

    static func estimatedFillersRemoved(raw: String, cleaned: String) -> Int {
        max(0, fillerCount(in: raw) - fillerCount(in: cleaned))
    }

    static func fillerCount(in text: String) -> Int {
        let words = text.split(whereSeparator: \.isWhitespace).map(Word.init)
        var count = 0
        var index = 0
        while index < words.count {
            let word = words[index]
            let isAllCaps = word.core.count > 1 && word.core == word.core.uppercased()
            if !isAllCaps && (Rules.fillers.contains(word.lower) || word.lower == "like") {
                count += 1
                index += 1
                continue
            }
            if index + 1 < words.count, word.trailing.isEmpty {
                let next = words[index + 1]
                let isPhrase =
                    next.leading.isEmpty
                    && ((word.lower == "you" && next.lower == "know") || (word.lower == "sort" && next.lower == "of"))
                if isPhrase {
                    count += 1
                    index += 2
                    continue
                }
            }
            index += 1
        }
        return count
    }

    static func dayKey(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 1
        let day = components.day ?? 1
        let y = year < 10 ? "000\(year)" : year < 100 ? "00\(year)" : year < 1_000 ? "0\(year)" : "\(year)"
        let m = month < 10 ? "0\(month)" : "\(month)"
        let d = day < 10 ? "0\(day)" : "\(day)"
        return "\(y)-\(m)-\(d)"
    }

    static func date(forDayKey key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
            parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1]), (1...12).contains(month),
            let day = Int(parts[2]), (1...31).contains(day)
        else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: date)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { return nil }
        return calendar.startOfDay(for: date)
    }
}

/// Why the usage stats file couldn't be used.
public enum UsageStatsError: Error, LocalizedError {
    /// The usage stats file exists but couldn't be read or decoded. `movedTo` is where it was kept
    /// instead, or nil if it couldn't be moved and is still in place.
    case unreadable(movedTo: URL?, underlying: any Error)

    public var errorDescription: String? {
        switch self {
        case let .unreadable(movedTo?, underlying):
            return """
                The saved usage stats couldn't be read. It was kept as \(movedTo.path) and fresh stats will be \
                started. (\(underlying.localizedDescription))
                """
        case let .unreadable(nil, underlying):
            return """
                The saved usage stats couldn't be read or moved aside, so new usage data can't be saved to it. \
                (\(underlying.localizedDescription))
                """
        }
    }
}

/// Persists `UsageStats` atomically in a local JSON file.
public struct UsageStatsStore: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Returns `nil` when no stats file exists yet so the caller can backfill once from history.
    /// A file that exists but can't be read or decoded is moved aside and `UsageStatsError.unreadable`
    /// is thrown.
    public func load() throws -> UsageStats? {
        guard exists else { return nil }
        do {
            return try Self.decoder.decode(UsageStats.self, from: Data(contentsOf: url))
        } catch {
            throw UsageStatsError.unreadable(movedTo: try? moveAside(), underlying: error)
        }
    }

    public func save(_ stats: UsageStats) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(stats).write(to: url, options: .atomic)
    }

    /// Removes the stats file and any unreadable copies `load` kept beside it.
    public func clear() throws {
        if exists { try FileManager.default.removeItem(at: url) }
        for copy in try keptCopies() { try FileManager.default.removeItem(at: copy) }
    }

    /// Loads existing stats, or seeds once from `history` when no stats file exists yet.
    ///
    /// When no file exists and `history` is empty, returns empty `UsageStats` without writing a file.
    public func loadOrSeed(from history: [HistoryEntry], calendar: Calendar = .current) throws -> UsageStats {
        if let existing = try load() { return existing }
        guard !history.isEmpty else { return UsageStats() }
        let seeded = UsageStats.seeded(from: history, calendar: calendar)
        try save(seeded)
        return seeded
    }

    private var keptCopyPrefix: String { "\(url.deletingPathExtension().lastPathComponent).unreadable-" }

    private func keptCopies() throws -> [URL] {
        let folder = url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(keptCopyPrefix) && $0.pathExtension == url.pathExtension }
    }

    private func moveAside() throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let base = keptCopyPrefix + formatter.string(from: Date())
        let folder = url.deletingLastPathComponent()
        var destination = folder.appendingPathComponent(base).appendingPathExtension(url.pathExtension)
        var number = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = folder.appendingPathComponent("\(base)-\(number)").appendingPathExtension(url.pathExtension)
            number += 1
        }
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
