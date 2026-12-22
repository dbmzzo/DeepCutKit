// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// The stretch of time the Listening screen's totals cover.
public enum ListeningPeriod: String, CaseIterable, Identifiable, Sendable {
    case week
    case month
    case year
    case all

    public var id: String { rawValue }

    public var title: LocalizedStringResource {
        // In the package's own catalog, not the app's.
        #if canImport(Darwin)
        let bundle = LocalizedStringResource.BundleDescription.atURL(Bundle.module.bundleURL)
        #else
        // No catalog is read here, so no bundle has to be found beside the program.
        let bundle = LocalizedStringResource.BundleDescription.main
        #endif
        return switch self {
        case .week: LocalizedStringResource("7 Days", bundle: bundle)
        case .month: LocalizedStringResource("30 Days", bundle: bundle)
        // The last twelve months, not the calendar year.
        case .year: LocalizedStringResource("12 Months", bundle: bundle)
        case .all: LocalizedStringResource("All", bundle: bundle)
        }
    }

    /// What one bar of the period's chart covers.
    public var bucketUnit: Calendar.Component {
        switch self {
        case .week, .month: .day
        case .year: .month
        case .all: .year
        }
    }

    /// The first instant the period counts, or nil for all time. Whole days and months, so the
    /// chart's first bar isn't a part of one.
    public func start(now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        switch self {
        case .week:
            return calendar.date(byAdding: .day, value: -6, to: today)
        case .month:
            return calendar.date(byAdding: .day, value: -29, to: today)
        case .year:
            let thisMonth = calendar.dateInterval(of: .month, for: now)?.start ?? today
            return calendar.date(byAdding: .month, value: -11, to: thisMonth)
        case .all:
            return nil
        }
    }
}

/// A saved session, cut down to what totals are counted from.
public struct ListeningSample: Hashable, Sendable {
    public let episodeID: Int64
    public let showID: Int64
    public let startedAt: Date
    let listenedSeconds: TimeInterval
    let wasCompletion: Bool
    /// How much of the episode played in that time: more than the time itself at a speed over
    /// 1×. The time, for a session saved before the stretches that played were kept.
    let contentSeconds: TimeInterval

    public init(
        episodeID: Int64,
        showID: Int64,
        startedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool,
        heardRanges: [HeardRange] = []
    ) {
        self.episodeID = episodeID
        self.showID = showID
        self.startedAt = startedAt
        self.listenedSeconds = listenedSeconds
        self.wasCompletion = wasCompletion
        // Each stretch counted, a part gone back over included: it was heard twice.
        let heard = heardRanges.reduce(0) { $0 + $1.length }
        contentSeconds = heard > 0 ? heard : listenedSeconds
    }
}

/// A period's totals, counted from its sessions.
public struct ListeningSummary: Equatable, Sendable {
    public struct Bucket: Identifiable, Equatable, Sendable {
        public let start: Date
        public var seconds: TimeInterval
        public var id: Date { start }

        public init(start: Date, seconds: TimeInterval) {
            self.start = start
            self.seconds = seconds
        }
    }

    public struct ShowTotal: Identifiable, Equatable, Sendable {
        public let showID: Int64
        public var seconds: TimeInterval
        public var id: Int64 { showID }

        public init(showID: Int64, seconds: TimeInterval) {
            self.showID = showID
            self.seconds = seconds
        }
    }

    public var totalSeconds: TimeInterval = 0
    /// How much of the episodes played in that time (`ListeningSample.contentSeconds`).
    public var totalContentSeconds: TimeInterval = 0
    public var episodeCount = 0
    public var finishedCount = 0
    /// Days with any listening.
    public var activeDayCount = 0
    /// One per day, month or year of the period, the empty ones included.
    public var buckets: [Bucket] = []
    /// Listening by the hour of the day it started in, midnight first.
    public var hours: [TimeInterval] = Array(repeating: 0, count: 24)
    /// Most listened first.
    public var showTotals: [ShowTotal] = []

    public var isEmpty: Bool { totalSeconds <= 0 }

    /// The hour with the most listening, when there is any.
    var busiestHour: Int? {
        guard let most = hours.max(), most > 0 else { return nil }
        return hours.firstIndex(of: most)
    }

    public static func make(
        samples: [ListeningSample],
        period: ListeningPeriod,
        dayTotals: [Date: TimeInterval]? = nil,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> ListeningSummary {
        let start = period.start(now: now, calendar: calendar)
        let counted = samples.filter { sample in
            sample.startedAt <= now && (start.map { sample.startedAt >= $0 } ?? true)
        }

        var summary = ListeningSummary()
        let unit = period.bucketUnit

        func bucketStart(_ date: Date) -> Date {
            calendar.dateInterval(of: unit, for: date)?.start ?? calendar.startOfDay(for: date)
        }

        var bucketSeconds: [Date: TimeInterval] = [:]
        var showSeconds: [Int64: TimeInterval] = [:]
        var episodes = Set<Int64>()
        var finished = Set<Int64>()
        var days = Set<Date>()

        for sample in counted {
            summary.totalSeconds += sample.listenedSeconds
            summary.totalContentSeconds += sample.contentSeconds
            bucketSeconds[bucketStart(sample.startedAt), default: 0] += sample.listenedSeconds
            showSeconds[sample.showID, default: 0] += sample.listenedSeconds
            episodes.insert(sample.episodeID)
            if sample.wasCompletion { finished.insert(sample.episodeID) }
            days.insert(calendar.startOfDay(for: sample.startedAt))
            let hour = calendar.component(.hour, from: sample.startedAt)
            if summary.hours.indices.contains(hour) {
                summary.hours[hour] += sample.listenedSeconds
            }
        }

        // Sync: the time, the days and the chart are every device's, from the day
        // totals; episodes, finishes, hours and Heard stay this device's sessions.
        if let dayTotals {
            let first = start.map { calendar.startOfDay(for: $0) }
            let days = dayTotals.filter { entry in entry.value > 0 && entry.key <= now && (first.map { entry.key >= $0 } ?? true) }
            summary.totalSeconds = days.values.reduce(0, +)
            bucketSeconds = [:]
            for (day, seconds) in days { bucketSeconds[bucketStart(day), default: 0] += seconds }
            summary.activeDayCount = days.count
        } else {
            summary.activeDayCount = days.count
        }
        summary.episodeCount = episodes.count
        summary.finishedCount = finished.count
        summary.showTotals = showSeconds
            .map { ShowTotal(showID: $0.key, seconds: $0.value) }
            .sorted { $0.seconds != $1.seconds ? $0.seconds > $1.seconds : $0.showID < $1.showID }

        // Every bucket from the period's start (or the first listen) to now, so a quiet day is
        // a gap in the chart rather than a missing bar.
        let firstDate = start ?? (counted.map(\.startedAt) + (dayTotals?.filter { $0.value > 0 }.keys.map { $0 } ?? [])).min() ?? now
        var cursor = bucketStart(firstDate)
        let last = bucketStart(now)
        // Bounded: a clock set decades back shouldn't build a chart of thousands of bars.
        var remaining = 400
        while cursor <= last, remaining > 0 {
            summary.buckets.append(Bucket(start: cursor, seconds: bucketSeconds[cursor] ?? 0))
            guard let next = calendar.date(byAdding: unit, value: 1, to: cursor), next > cursor else { break }
            cursor = next
            remaining -= 1
        }

        return summary
    }

    public init(
        totalSeconds: TimeInterval = 0,
        totalContentSeconds: TimeInterval = 0,
        episodeCount: Int = 0,
        finishedCount: Int = 0,
        activeDayCount: Int = 0,
        buckets: [Bucket] = [],
        hours: [TimeInterval] = Array(repeating: 0, count: 24),
        showTotals: [ShowTotal] = []
    ) {
        self.totalSeconds = totalSeconds
        self.totalContentSeconds = totalContentSeconds
        self.episodeCount = episodeCount
        self.finishedCount = finishedCount
        self.activeDayCount = activeDayCount
        self.buckets = buckets
        self.hours = hours
        self.showTotals = showTotals
    }
}

/// A session with its episode's and show's names, for the history.
public struct ListeningJournalRow: Hashable, Sendable {
    public let episodeID: Int64
    public let episodeTitle: String
    public let showTitle: String
    public let startedAt: Date
    let listenedSeconds: TimeInterval
    let wasCompletion: Bool

    public init(
        episodeID: Int64,
        episodeTitle: String,
        showTitle: String,
        startedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool
    ) {
        self.episodeID = episodeID
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.startedAt = startedAt
        self.listenedSeconds = listenedSeconds
        self.wasCompletion = wasCompletion
    }
}

/// One day of the history: the episodes played on it, latest first.
public struct ListeningDay: Identifiable, Equatable, Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let episodeID: Int64
        public let episodeTitle: String
        public let showTitle: String
        public var seconds: TimeInterval
        public var finished: Bool
        var lastStartedAt: Date

        public init(
            id: String,
            episodeID: Int64,
            episodeTitle: String,
            showTitle: String,
            seconds: TimeInterval,
            finished: Bool,
            lastStartedAt: Date
        ) {
            self.id = id
            self.episodeID = episodeID
            self.episodeTitle = episodeTitle
            self.showTitle = showTitle
            self.seconds = seconds
            self.finished = finished
            self.lastStartedAt = lastStartedAt
        }
    }

    public let day: Date
    public var entries: [Entry]
    public var id: Date { day }

    public var totalSeconds: TimeInterval {
        entries.reduce(0) { $0 + $1.seconds }
    }

    /// Groups sessions by the day they started on, and within a day by episode.
    public static func days(from rows: [ListeningJournalRow], calendar: Calendar = .autoupdatingCurrent) -> [ListeningDay] {
        var byDay: [Date: [Int64: Entry]] = [:]
        for row in rows {
            let day = calendar.startOfDay(for: row.startedAt)
            var entry = byDay[day]?[row.episodeID] ?? Entry(
                id: "\(day.timeIntervalSince1970)-\(row.episodeID)",
                episodeID: row.episodeID,
                episodeTitle: row.episodeTitle,
                showTitle: row.showTitle,
                seconds: 0,
                finished: false,
                lastStartedAt: row.startedAt
            )
            entry.seconds += row.listenedSeconds
            entry.finished = entry.finished || row.wasCompletion
            entry.lastStartedAt = max(entry.lastStartedAt, row.startedAt)
            byDay[day, default: [:]][row.episodeID] = entry
        }

        return byDay
            .map { day, entries in
                ListeningDay(
                    day: day,
                    entries: entries.values.sorted {
                        $0.lastStartedAt != $1.lastStartedAt ? $0.lastStartedAt > $1.lastStartedAt : $0.episodeID < $1.episodeID
                    }
                )
            }
            .sorted { $0.day > $1.day }
    }

    public init(day: Date, entries: [Entry]) {
        self.day = day
        self.entries = entries
    }
}

/// How a show in the library has been listened to.
public struct ShowListening: Identifiable, Hashable, Sendable {
    public let showID: Int64
    public let title: String
    public let addedAt: Date
    public var totalSeconds: TimeInterval
    public var lastListenedAt: Date?
    /// Of the show's latest episodes (`recentCount` of them), how many are played or were started.
    public var recentPlayedCount: Int
    public var recentCount: Int
    var latestPublishedAt: Date?

    public var id: Int64 { showID }

    /// After this long without a listen, a show that's still publishing has been drifted from.
    static let driftInterval: TimeInterval = 90 * 24 * 60 * 60

    /// Still publishing, and not listened to (or, never played, not added) in the last 90 days.
    public func hasDrifted(now: Date = Date()) -> Bool {
        let lastTouched = lastListenedAt ?? addedAt
        guard now.timeIntervalSince(lastTouched) >= Self.driftInterval else { return false }
        guard let latestPublishedAt else { return false }
        return latestPublishedAt > lastTouched
    }

    public init(
        showID: Int64,
        title: String,
        addedAt: Date,
        totalSeconds: TimeInterval,
        lastListenedAt: Date? = nil,
        recentPlayedCount: Int,
        recentCount: Int,
        latestPublishedAt: Date? = nil
    ) {
        self.showID = showID
        self.title = title
        self.addedAt = addedAt
        self.totalSeconds = totalSeconds
        self.lastListenedAt = lastListenedAt
        self.recentPlayedCount = recentPlayedCount
        self.recentCount = recentCount
        self.latestPublishedAt = latestPublishedAt
    }
}

extension ListeningSample {
    /// The saved sessions and every device's day totals with the listen under way counted in:
    /// a session is saved when it ends, so Listening opened mid-episode said nothing of it, and
    /// "No Listening Yet" after the first minutes ever played.
    public static func counting(
        _ live: ListeningSample?,
        into samples: [ListeningSample],
        dayTotals: [Date: TimeInterval],
        calendar: Calendar = .autoupdatingCurrent
    ) -> (samples: [ListeningSample], dayTotals: [Date: TimeInterval]) {
        guard let live, live.listenedSeconds > 0 else { return (samples, dayTotals) }
        var totals = dayTotals
        // On the day it started, as a saved session's totals are.
        totals[calendar.startOfDay(for: live.startedAt), default: 0] += live.listenedSeconds
        return (samples + [live], totals)
    }
}
