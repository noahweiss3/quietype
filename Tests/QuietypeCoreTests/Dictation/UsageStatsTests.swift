import Foundation
import XCTest

@testable import QuietypeCore

final class UsageStatsTests: XCTestCase {
    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testRecordUpdatesAllAggregatesAcrossPathsSnippetsFillersAndApps() {
        let calendar = Self.utcCalendar
        var stats = UsageStats()

        let morning = makeDate(2026, 6, 10, hour: 9, minute: 15, calendar: calendar)
        let midday = makeDate(2026, 6, 10, hour: 12, minute: 30, calendar: calendar)
        let afternoon = makeDate(2026, 6, 10, hour: 15, minute: 45, calendar: calendar)
        let nextDay = makeDate(2026, 6, 11, hour: 9, minute: 5, calendar: calendar)

        stats.record(
            makeEntry(
                date: morning,
                appBundleID: "com.tinyspeck.slackmacgap",
                audioSeconds: 4.0,
                transcribeSeconds: 0.2,
                totalSeconds: 0.3,
                raw: "Um, uh, see you at noon.",
                text: "See you at noon. ",
                path: .rules,
                snippets: ["my zoom"]
            ),
            calendar: calendar
        )
        stats.record(
            makeEntry(
                date: midday,
                appBundleID: "com.tinyspeck.slackmacgap",
                audioSeconds: 6.0,
                transcribeSeconds: 0.3,
                totalSeconds: 0.9,
                raw: "So, you know, I was, like, sort of thinking we ship today.",
                text: "So, I was thinking we ship today.",
                path: .llm,
                llmSeconds: 0.5,
                snippets: ["my zoom", "my calendar"]
            ),
            calendar: calendar
        )
        stats.record(
            makeEntry(
                date: afternoon,
                appBundleID: "com.apple.mail",
                audioSeconds: 5.0,
                transcribeSeconds: 0.25,
                totalSeconds: 0.85,
                raw: "Erm, send the invoice.",
                text: "Send the invoice.",
                path: .llmRejected,
                llmSeconds: 0.5
            ),
            calendar: calendar
        )
        stats.record(
            makeEntry(
                date: nextDay,
                appBundleID: "   ",
                audioSeconds: 3.0,
                transcribeSeconds: 0.15,
                totalSeconds: 0.25,
                raw: "Done.",
                text: "Done.",
                path: .rules
            ),
            calendar: calendar
        )

        XCTAssertEqual(stats.version, UsageStats.currentVersion)
        XCTAssertEqual(stats.firstRecorded, morning)
        XCTAssertEqual(stats.lastRecorded, nextDay)
        XCTAssertEqual(stats.totalDictations, 4)
        // "See you at noon." (4) + "So, I was thinking we ship today." (7) + "Send the invoice." (3) + "Done." (1)
        XCTAssertEqual(stats.totalWords, 15)
        // 16 + 33 + 17 + 5 (trailing space trimmed on first entry)
        XCTAssertEqual(stats.totalCharacters, 71)
        XCTAssertEqual(stats.totalAudioSeconds, 18.0, accuracy: 0.0001)
        XCTAssertEqual(stats.totalProcessingSeconds, 2.3, accuracy: 0.0001)
        XCTAssertEqual(stats.totalTranscribeSeconds, 0.9, accuracy: 0.0001)
        XCTAssertEqual(stats.totalLLMSeconds, 1.0, accuracy: 0.0001)
        XCTAssertEqual(stats.averageLLMLatencySeconds ?? 0, 0.5, accuracy: 0.0001)

        XCTAssertEqual(stats.rulesCount, 2)
        XCTAssertEqual(stats.llmCount, 1)
        XCTAssertEqual(stats.llmRejectedCount, 1)
        // 2 (um, uh) + 3 (you know, like, sort of) + 1 (erm) + 0
        XCTAssertEqual(stats.fillersRemoved, 6)

        XCTAssertEqual(stats.snippetExpansions, 3)
        XCTAssertEqual(stats.snippetUsage, ["my zoom": 2, "my calendar": 1])

        // Whitespace-only bundle ID is omitted from appUsage.
        XCTAssertEqual(stats.appUsage.count, 2)
        XCTAssertEqual(
            stats.appUsage["com.tinyspeck.slackmacgap"],
            UsageStats.AppUsage(dictations: 2, words: 11, audioSeconds: 10.0)
        )
        XCTAssertEqual(
            stats.appUsage["com.apple.mail"],
            UsageStats.AppUsage(dictations: 1, words: 3, audioSeconds: 5.0)
        )

        XCTAssertEqual(
            stats.daily["2026-06-10"],
            UsageStats.DailyUsage(dictations: 3, words: 14, audioSeconds: 15.0, llmCount: 1, rulesCount: 1)
        )
        XCTAssertEqual(
            stats.daily["2026-06-11"],
            UsageStats.DailyUsage(dictations: 1, words: 1, audioSeconds: 3.0, llmCount: 0, rulesCount: 1)
        )

        XCTAssertEqual(stats.hourly.count, 24)
        XCTAssertEqual(stats.hourly[9], 2)
        XCTAssertEqual(stats.hourly[12], 1)
        XCTAssertEqual(stats.hourly[15], 1)
        XCTAssertEqual(stats.hourly.reduce(0, +), 4)
    }

    func testRecordHandlesOutOfOrderDatesAndShortHourlyBuckets() {
        let calendar = Self.utcCalendar
        let earlier = makeDate(2026, 6, 1, hour: 8, calendar: calendar)
        let later = makeDate(2026, 6, 5, hour: 15, calendar: calendar)

        var stats = UsageStats()
        stats.hourly = [3, 1] // Simulate an older/short array mutated in place.

        stats.record(makeEntry(date: later, raw: "Later.", text: "Later."), calendar: calendar)
        stats.record(makeEntry(date: earlier, raw: "Earlier.", text: "Earlier."), calendar: calendar)

        XCTAssertEqual(stats.firstRecorded, earlier)
        XCTAssertEqual(stats.lastRecorded, later)
        XCTAssertEqual(stats.hourly.count, 24)
        XCTAssertEqual(stats.hourly[0], 3)
        XCTAssertEqual(stats.hourly[1], 1)
        XCTAssertEqual(stats.hourly[8], 1)
        XCTAssertEqual(stats.hourly[15], 1)
    }

    func testEstimatedFillersRemovedPreservesLiteralWordsAndFloorsAtZero() {
        // Explicit rules fillers + LLM fillers removed.
        XCTAssertEqual(
            UsageStats.estimatedFillersRemoved(
                raw: "Um, I was, like, you know, sort of hoping, uh, it works.",
                cleaned: "I was hoping it works."
            ),
            5
        )
        // Legitimate "like" kept in output produces delta 0.
        XCTAssertEqual(
            UsageStats.estimatedFillersRemoved(
                raw: "I like coffee and I like tea.",
                cleaned: "I like coffee and I like tea."
            ),
            0
        )
        // All-caps "ER" is not treated as filler "er".
        XCTAssertEqual(
            UsageStats.estimatedFillersRemoved(
                raw: "He went to the ER.",
                cleaned: "He went to the hospital."
            ),
            0
        )
        // Punctuation between "you" and "know" prevents false phrase match.
        XCTAssertEqual(
            UsageStats.estimatedFillersRemoved(
                raw: "Are you? Know that we care.",
                cleaned: "We care."
            ),
            0
        )
        // If expansion adds filler-like words to output, delta floors at 0.
        XCTAssertEqual(
            UsageStats.estimatedFillersRemoved(
                raw: "Send my template.",
                cleaned: "I would like to share this, you know, sort of soon."
            ),
            0
        )
    }

    func testSeededReplaysChronologicallyAndLoadOrSeedOnlySeedsOnce() throws {
        let calendar = Self.utcCalendar
        let url = makeDirectory().appendingPathComponent("usage.json")
        let store = UsageStatsStore(url: url)

        // Empty history should not write a file.
        let empty = try store.loadOrSeed(from: [], calendar: calendar)
        XCTAssertEqual(empty, UsageStats())
        XCTAssertFalse(store.exists)

        let day1 = makeDate(2026, 6, 1, hour: 10, calendar: calendar)
        let day2 = makeDate(2026, 6, 2, hour: 14, calendar: calendar)
        // HistoryStore returns newest-first; seeded(from:) must replay chronologically.
        let history = [
            makeEntry(date: day2, appBundleID: "com.apple.Notes", raw: "Second entry.", text: "Second entry."),
            makeEntry(date: day1, appBundleID: "com.apple.Notes", raw: "First entry.", text: "First entry."),
        ]

        let seeded = UsageStats.seeded(from: history, calendar: calendar)
        XCTAssertEqual(seeded.firstRecorded, day1)
        XCTAssertEqual(seeded.lastRecorded, day2)
        XCTAssertEqual(seeded.totalDictations, 2)
        XCTAssertEqual(seeded.totalWords, 4)

        let firstLoad = try store.loadOrSeed(from: history, calendar: calendar)
        XCTAssertTrue(store.exists)
        XCTAssertEqual(firstLoad, seeded)

        // Subsequent loadOrSeed calls must read the persisted file without double-counting.
        let extraHistory =
            history + [
                makeEntry(
                    date: makeDate(2026, 6, 3, hour: 9, calendar: calendar),
                    raw: "Should not be re-seeded.",
                    text: "Should not be re-seeded."
                )
            ]
        let secondLoad = try store.loadOrSeed(from: extraHistory, calendar: calendar)
        XCTAssertEqual(secondLoad, seeded)
        XCTAssertEqual(secondLoad.totalDictations, 2)
    }

    func testCurrentStreakDaysAndLongestStreakDays() {
        let calendar = Self.utcCalendar
        let today = makeDate(2026, 6, 15, hour: 10, calendar: calendar)

        // Empty stats.
        let empty = UsageStats()
        XCTAssertEqual(empty.currentStreakDays(asOf: today, calendar: calendar), 0)
        XCTAssertEqual(empty.longestStreakDays(calendar: calendar), 0)

        // Active today only.
        var activeToday = UsageStats()
        activeToday.record(makeEntry(date: today), calendar: calendar)
        XCTAssertEqual(activeToday.currentStreakDays(asOf: today, calendar: calendar), 1)
        XCTAssertEqual(activeToday.longestStreakDays(calendar: calendar), 1)

        // Active today + 2 prior consecutive days -> streak 3.
        var threeDay = UsageStats()
        for offset in [0, -1, -2] {
            let date = calendar.date(byAdding: .day, value: offset, to: today)!
            threeDay.record(makeEntry(date: date), calendar: calendar)
        }
        XCTAssertEqual(threeDay.currentStreakDays(asOf: today, calendar: calendar), 3)
        XCTAssertEqual(threeDay.longestStreakDays(calendar: calendar), 3)

        // Forgiving streak: active yesterday and day before, not yet today -> streak 2.
        var yesterdayOnly = UsageStats()
        for offset in [-1, -2] {
            let date = calendar.date(byAdding: .day, value: offset, to: today)!
            yesterdayOnly.record(makeEntry(date: date), calendar: calendar)
        }
        XCTAssertEqual(yesterdayOnly.currentStreakDays(asOf: today, calendar: calendar), 2)
        XCTAssertEqual(yesterdayOnly.longestStreakDays(calendar: calendar), 2)

        // Broken gap: last active 2 days ago after a 4-day run -> current 0, longest 4.
        var broken = UsageStats()
        for offset in [-2, -3, -4, -5] {
            let date = calendar.date(byAdding: .day, value: offset, to: today)!
            broken.record(makeEntry(date: date), calendar: calendar)
        }
        XCTAssertEqual(broken.currentStreakDays(asOf: today, calendar: calendar), 0)
        XCTAssertEqual(broken.longestStreakDays(calendar: calendar), 4)

        // Active today + broken yesterday + older 3-day streak -> current 1, longest 3.
        var splitRuns = UsageStats()
        for offset in [0, -2, -3, -4] {
            let date = calendar.date(byAdding: .day, value: offset, to: today)!
            splitRuns.record(makeEntry(date: date), calendar: calendar)
        }
        XCTAssertEqual(splitRuns.currentStreakDays(asOf: today, calendar: calendar), 1)
        XCTAssertEqual(splitRuns.longestStreakDays(calendar: calendar), 3)

        // Leap-year boundary (2024-02-28 -> 2024-02-29 -> 2024-03-01).
        var leapYear = UsageStats()
        leapYear.record(makeEntry(date: makeDate(2024, 2, 28, hour: 9, calendar: calendar)), calendar: calendar)
        leapYear.record(makeEntry(date: makeDate(2024, 2, 29, hour: 9, calendar: calendar)), calendar: calendar)
        leapYear.record(makeEntry(date: makeDate(2024, 3, 1, hour: 9, calendar: calendar)), calendar: calendar)
        XCTAssertEqual(leapYear.longestStreakDays(calendar: calendar), 3)
    }

    func testRecentDaysFillsZeroDaysInChronologicalOrder() {
        let calendar = Self.utcCalendar
        let reference = makeDate(2026, 6, 10, hour: 16, minute: 20, calendar: calendar)
        let twoDaysAgo = makeDate(2026, 6, 8, hour: 9, calendar: calendar)

        var stats = UsageStats()
        stats.record(
            makeEntry(date: twoDaysAgo, audioSeconds: 4.0, raw: "Two words.", text: "Two words."),
            calendar: calendar
        )
        stats.record(
            makeEntry(date: reference, audioSeconds: 6.0, raw: "Three short words.", text: "Three short words."),
            calendar: calendar
        )

        let window = stats.recentDays(5, through: reference, calendar: calendar)
        XCTAssertEqual(window.count, 5)
        XCTAssertEqual(window.map(\.id), ["2026-06-06", "2026-06-07", "2026-06-08", "2026-06-09", "2026-06-10"])
        XCTAssertEqual(window.map(\.dictations), [0, 0, 1, 0, 1])
        XCTAssertEqual(window.map(\.words), [0, 0, 2, 0, 3])
        XCTAssertEqual(window.map(\.audioSeconds), [0, 0, 4.0, 0, 6.0])
        XCTAssertEqual(window.last?.date, calendar.startOfDay(for: reference))

        XCTAssertEqual(stats.recentDays(0, through: reference, calendar: calendar), [])
        XCTAssertEqual(stats.recentDays(-2, through: reference, calendar: calendar), [])
    }

    func testComputedMetricsRankingsAndPeakHour() {
        let empty = UsageStats()
        XCTAssertNil(empty.averageWordsPerMinute)
        XCTAssertNil(empty.averageLatencySeconds)
        XCTAssertNil(empty.averageLLMLatencySeconds)
        XCTAssertEqual(empty.fastPathShare, 0)
        XCTAssertEqual(empty.estimatedTimeSavedSeconds(), 0)
        XCTAssertNil(empty.peakHour)
        XCTAssertEqual(empty.topApps(), [])
        XCTAssertEqual(empty.topSnippets(), [])

        let calendar = Self.utcCalendar
        var stats = UsageStats()

        // 40 words total in 15s audio + 1s processing:
        // WPM = 40 / (15/60) = 160 WPM.
        // At 40 typing WPM: typing takes 60s, time saved = 60 - 15 - 1 = 44s.
        let twentyWords = (1...20).map { "word\($0)" }.joined(separator: " ")
        stats.record(
            makeEntry(
                date: makeDate(2026, 6, 10, hour: 14, calendar: calendar),
                appBundleID: "com.beta.app",
                audioSeconds: 7.5,
                totalSeconds: 0.4,
                raw: twentyWords,
                text: twentyWords,
                path: .rules,
                snippets: ["beta", "alpha"]
            ),
            calendar: calendar
        )
        stats.record(
            makeEntry(
                date: makeDate(2026, 6, 10, hour: 14, calendar: calendar),
                appBundleID: "com.alpha.app",
                audioSeconds: 7.5,
                totalSeconds: 0.6,
                raw: twentyWords,
                text: twentyWords,
                path: .llm,
                llmSeconds: 0.5,
                snippets: ["alpha", "gamma"]
            ),
            calendar: calendar
        )

        XCTAssertEqual(stats.averageWordsPerMinute ?? 0, 160.0, accuracy: 0.0001)
        XCTAssertEqual(stats.averageLatencySeconds ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(stats.averageLLMLatencySeconds ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(stats.fastPathShare, 0.5, accuracy: 0.0001)
        XCTAssertEqual(stats.estimatedTimeSavedSeconds(), 44.0, accuracy: 0.0001)
        XCTAssertEqual(stats.estimatedTimeSavedSeconds(typingWPM: 80.0), 14.0, accuracy: 0.0001)
        XCTAssertEqual(stats.estimatedTimeSavedSeconds(typingWPM: 200.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(stats.estimatedTimeSavedSeconds(typingWPM: 0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(stats.peakHour, 14)

        // Add tie-breaking apps: same word count (20), different dictations and bundle IDs.
        stats.record(
            makeEntry(
                date: makeDate(2026, 6, 10, hour: 9, calendar: calendar),
                appBundleID: "com.zeta.app",
                audioSeconds: 2.0,
                totalSeconds: 0.2,
                raw: (1...10).map { "w\($0)" }.joined(separator: " "),
                text: (1...10).map { "w\($0)" }.joined(separator: " "),
                path: .rules
            ),
            calendar: calendar
        )
        stats.record(
            makeEntry(
                date: makeDate(2026, 6, 10, hour: 9, calendar: calendar),
                appBundleID: "com.zeta.app",
                audioSeconds: 2.0,
                totalSeconds: 0.2,
                raw: (1...10).map { "w\($0)" }.joined(separator: " "),
                text: (1...10).map { "w\($0)" }.joined(separator: " "),
                path: .rules
            ),
            calendar: calendar
        )

        // All three apps have 20 words: com.zeta.app has 2 dictations, com.alpha.app < com.beta.app.
        XCTAssertEqual(
            stats.topApps(limit: 3).map(\.bundleID),
            ["com.zeta.app", "com.alpha.app", "com.beta.app"]
        )
        XCTAssertEqual(stats.topApps(limit: 2).map(\.bundleID), ["com.zeta.app", "com.alpha.app"])
        XCTAssertEqual(stats.topApps(limit: 0), [])

        // Snippets: alpha (2), then beta (1) before gamma (1) alphabetically.
        XCTAssertEqual(
            stats.topSnippets(limit: 5),
            [
                UsageStats.RankedSnippet(trigger: "alpha", count: 2),
                UsageStats.RankedSnippet(trigger: "beta", count: 1),
                UsageStats.RankedSnippet(trigger: "gamma", count: 1),
            ]
        )
        XCTAssertEqual(stats.topSnippets(limit: 2).map(\.trigger), ["alpha", "beta"])

        // Peak hour tie between hour 9 (2) and hour 14 (2) picks earliest hour deterministically.
        XCTAssertEqual(stats.peakHour, 9)
    }

    func testDailyPruningKeepsAtMost365DaysWhileCumulativeTotalsStayIntact() {
        let calendar = Self.utcCalendar
        let start = makeDate(2025, 1, 1, hour: 10, calendar: calendar)
        var stats = UsageStats()

        let totalDays = 400
        for dayOffset in 0..<totalDays {
            let date = calendar.date(byAdding: .day, value: dayOffset, to: start)!
            stats.record(
                makeEntry(
                    date: date,
                    appBundleID: "com.apple.Notes",
                    audioSeconds: 2.0,
                    totalSeconds: 0.25,
                    raw: "Hello world.",
                    text: "Hello world."
                ),
                calendar: calendar
            )
        }

        XCTAssertEqual(stats.daily.count, UsageStats.maxDailyRetentionDays)
        XCTAssertEqual(stats.totalDictations, totalDays)
        XCTAssertEqual(stats.totalWords, totalDays * 2)
        XCTAssertEqual(stats.totalAudioSeconds, Double(totalDays) * 2.0, accuracy: 0.0001)
        XCTAssertEqual(stats.appUsage["com.apple.Notes"]?.dictations, totalDays)
        XCTAssertEqual(stats.hourly[10], totalDays)

        let expectedFirst = start
        let expectedLast = calendar.date(byAdding: .day, value: totalDays - 1, to: start)!
        XCTAssertEqual(stats.firstRecorded, expectedFirst)
        XCTAssertEqual(stats.lastRecorded, expectedLast)

        // Day 0 and day 34 were pruned; day 35 (364 days before day 399) and day 399 remain.
        let day0Key = UsageStats.dayKey(for: start, calendar: calendar)
        let day34Key = UsageStats.dayKey(
            for: calendar.date(byAdding: .day, value: 34, to: start)!, calendar: calendar
        )
        let day35Key = UsageStats.dayKey(
            for: calendar.date(byAdding: .day, value: 35, to: start)!, calendar: calendar
        )
        let day399Key = UsageStats.dayKey(for: expectedLast, calendar: calendar)
        XCTAssertNil(stats.daily[day0Key])
        XCTAssertNil(stats.daily[day34Key])
        XCTAssertNotNil(stats.daily[day35Key])
        XCTAssertNotNil(stats.daily[day399Key])
    }

    func testCalendarTimeZoneDeterminesDailyAndHourlyBuckets() {
        let instant = makeDate(2026, 6, 15, hour: 2, minute: 30, calendar: Self.utcCalendar)

        var utcStats = UsageStats()
        utcStats.record(makeEntry(date: instant), calendar: Self.utcCalendar)
        XCTAssertNotNil(utcStats.daily["2026-06-15"])
        XCTAssertEqual(utcStats.hourly[2], 1)

        var estCalendar = Calendar(identifier: .gregorian)
        estCalendar.timeZone = TimeZone(secondsFromGMT: -5 * 3_600)!
        var estStats = UsageStats()
        estStats.record(makeEntry(date: instant), calendar: estCalendar)
        XCTAssertNotNil(estStats.daily["2026-06-14"])
        XCTAssertEqual(estStats.hourly[21], 1)
    }

    func testPersistenceRoundTripStoresZeroRawTextAndNormalizesShortHourlyJSON() throws {
        let calendar = Self.utcCalendar
        let url = makeDirectory().appendingPathComponent("nested/usage.json")
        let store = UsageStatsStore(url: url)

        XCTAssertFalse(store.exists)
        XCTAssertNil(try store.load())

        var stats = UsageStats()
        let secretRaw = "Um, confidential project codename zebra-991."
        let secretCleaned = "Confidential project codename zebra-991."
        stats.record(
            makeEntry(
                date: makeDate(2026, 6, 12, hour: 11, calendar: calendar),
                appBundleID: "com.apple.Notes",
                audioSeconds: 4.5,
                transcribeSeconds: 0.2,
                totalSeconds: 0.7,
                raw: secretRaw,
                text: secretCleaned,
                path: .llm,
                llmSeconds: 0.4,
                snippets: ["my signature"]
            ),
            calendar: calendar
        )

        try store.save(stats)
        XCTAssertTrue(store.exists)
        XCTAssertEqual(try store.load(), stats)

        // Verify zero raw/cleaned dictation text is persisted on disk.
        let jsonString = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(jsonString.contains("confidential"))
        XCTAssertFalse(jsonString.contains("zebra-991"))

        // Short hourly array from older JSON decodes cleanly to 24 buckets.
        let shortHourlyJSON = """
            {
              "version": 1,
              "totalDictations": 4,
              "hourly": [3, 1]
            }
            """
        try Data(shortHourlyJSON.utf8).write(to: url)
        let decoded = try XCTUnwrap(try store.load())
        XCTAssertEqual(decoded.hourly.count, 24)
        XCTAssertEqual(decoded.hourly[0], 3)
        XCTAssertEqual(decoded.hourly[1], 1)
        XCTAssertEqual(decoded.hourly.dropFirst(2).reduce(0, +), 0)
    }

    func testCorruptFileIsMovedAsideAndLoadThrows() throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("usage.json")
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: url)

        let store = UsageStatsStore(url: url)
        do {
            _ = try store.load()
            XCTFail("load should have thrown")
        } catch let error as UsageStatsError {
            guard case let .unreadable(movedTo, _) = error else {
                return XCTFail("unexpected error: \(error)")
            }
            let aside = try movedAside(in: directory)
            XCTAssertEqual(aside.count, 1)
            XCTAssertEqual(movedTo?.lastPathComponent, aside.first?.lastPathComponent)
            XCTAssertEqual(try aside.first.map { try Data(contentsOf: $0) }, corrupt)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertTrue(error.localizedDescription.contains(aside[0].lastPathComponent))
        }
    }

    func testCorruptFileThatCannotBeMovedAsideIsReportedAndUntouched() throws {
        try XCTSkipIf(getuid() == 0, "root can write to a read-only directory")
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("usage.json")
        let corrupt = Data("{ not json".utf8)
        try corrupt.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }

        let store = UsageStatsStore(url: url)
        do {
            _ = try store.load()
            XCTFail("load should have thrown")
        } catch let UsageStatsError.unreadable(movedTo, _) {
            XCTAssertNil(movedTo)
        }
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }

    func testClearRemovesStatsAndUnreadableCopiesAndLeavesOtherFiles() throws {
        let directory = makeDirectory()
        let url = directory.appendingPathComponent("usage.json")
        let store = UsageStatsStore(url: url)

        for _ in 0..<2 {
            try Data("{ not json".utf8).write(to: url)
            XCTAssertThrowsError(try store.load())
        }
        try store.save(UsageStats())
        let unrelated = ["other.json", "usage.unreadable-notes.txt"].map { directory.appendingPathComponent($0) }
        for file in unrelated { try Data("keep".utf8).write(to: file) }
        XCTAssertEqual(try movedAside(in: directory).count, 2)

        try store.clear()

        XCTAssertEqual(try names(in: directory), Set(unrelated.map(\.lastPathComponent)))
        XCTAssertFalse(store.exists)
        XCTAssertNil(try store.load())

        // Clearing when parent directory does not exist succeeds cleanly.
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("quietype-\(UUID())/usage.json")
        XCTAssertNoThrow(try UsageStatsStore(url: missing).clear())
    }

    // MARK: Helpers

    private func makeDirectory() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "quietype-\(UUID())", isDirectory: true
        )
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        hour: Int = 12,
        minute: Int = 0,
        calendar: Calendar
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = 0
        return calendar.date(from: components)!
    }

    private func makeEntry(
        date: Date = Date(timeIntervalSince1970: 1_700_000_000),
        appBundleID: String? = nil,
        audioSeconds: Double = 2.0,
        transcribeSeconds: Double = 0.1,
        totalSeconds: Double = 0.2,
        raw: String = "Hello world.",
        text: String = "Hello world.",
        path: ProcessedDictation.Path = .rules,
        rulesSeconds: Double = 0.01,
        llmSeconds: Double? = nil,
        snippets: [String]? = nil
    ) -> HistoryEntry {
        let result = ProcessedDictation(
            raw: raw,
            text: text,
            path: path,
            note: nil,
            rulesSeconds: rulesSeconds,
            llmSeconds: llmSeconds,
            snippets: snippets
        )
        return HistoryEntry(
            date: date,
            appBundleID: appBundleID,
            audioSeconds: audioSeconds,
            transcribeSeconds: transcribeSeconds,
            totalSeconds: totalSeconds,
            result: result
        )
    }

    private func movedAside(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("usage.unreadable-") && $0.pathExtension == "json" }
    }

    private func names(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }
}
