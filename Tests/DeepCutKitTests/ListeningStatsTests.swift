// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

#if DEBUG
final class ListeningStatsTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Noon UTC on a Wednesday.
    private let now = Date(timeIntervalSince1970: 1_780_000_000 - 1_780_000_000.truncatingRemainder(dividingBy: 86_400) + 43_200)

    private func sample(
        episode: Int64,
        show: Int64 = 1,
        daysAgo: Double,
        seconds: TimeInterval,
        finished: Bool = false
    ) -> ListeningSample {
        ListeningSample(
            episodeID: episode,
            showID: show,
            startedAt: now.addingTimeInterval(-daysAgo * 86_400),
            listenedSeconds: seconds,
            wasCompletion: finished
        )
    }

    // MARK: Summary

    func testWeekCountsOnlyItsSevenDaysAndKeepsEmptyBars() {
        let samples = [
            sample(episode: 1, daysAgo: 0, seconds: 600),
            sample(episode: 1, daysAgo: 0.01, seconds: 300, finished: true),
            sample(episode: 2, show: 2, daysAgo: 3, seconds: 1_200),
            sample(episode: 3, daysAgo: 8, seconds: 9_000),
        ]

        let summary = ListeningSummary.make(samples: samples, period: .week, now: now, calendar: calendar)

        XCTAssertEqual(summary.totalSeconds, 2_100)
        XCTAssertEqual(summary.episodeCount, 2)
        XCTAssertEqual(summary.finishedCount, 1)
        XCTAssertEqual(summary.activeDayCount, 2)
        XCTAssertEqual(summary.buckets.count, 7)
        XCTAssertEqual(summary.buckets.last?.seconds, 900)
        XCTAssertEqual(summary.buckets.filter { $0.seconds == 0 }.count, 5)
        XCTAssertEqual(summary.showTotals.map(\.showID), [2, 1])
    }

    func testYearBucketsByMonthAndAllByYear() {
        let samples = [
            sample(episode: 1, daysAgo: 1, seconds: 100),
            sample(episode: 2, daysAgo: 200, seconds: 200),
            sample(episode: 3, daysAgo: 800, seconds: 400),
        ]

        let year = ListeningSummary.make(samples: samples, period: .year, now: now, calendar: calendar)
        XCTAssertEqual(year.buckets.count, 12)
        XCTAssertEqual(year.totalSeconds, 300)

        let all = ListeningSummary.make(samples: samples, period: .all, now: now, calendar: calendar)
        XCTAssertEqual(all.totalSeconds, 700)
        XCTAssertEqual(all.buckets.count, 3)
        XCTAssertEqual(all.buckets.map(\.seconds).reduce(0, +), 700)
    }

    func testHoursFollowTheStartOfEachSession() {
        // Noon, and three hours before it.
        let samples = [
            sample(episode: 1, daysAgo: 0, seconds: 60),
            sample(episode: 1, daysAgo: 0.125, seconds: 600),
        ]

        let summary = ListeningSummary.make(samples: samples, period: .week, now: now, calendar: calendar)

        XCTAssertEqual(summary.hours[12], 60)
        XCTAssertEqual(summary.hours[9], 600)
        XCTAssertEqual(summary.busiestHour, 9)
    }

    func testAnEmptyPeriodIsEmpty() {
        let summary = ListeningSummary.make(samples: [], period: .all, now: now, calendar: calendar)
        XCTAssertTrue(summary.isEmpty)
        XCTAssertNil(summary.busiestHour)
        XCTAssertEqual(summary.buckets.count, 1)
    }

    // MARK: History

    func testHistoryGroupsByDayThenEpisode() {
        func row(_ episode: Int64, daysAgo: Double, seconds: TimeInterval, finished: Bool = false) -> ListeningJournalRow {
            ListeningJournalRow(
                episodeID: episode,
                episodeTitle: "Episode \(episode)",
                showTitle: "Show",
                startedAt: now.addingTimeInterval(-daysAgo * 86_400),
                listenedSeconds: seconds,
                wasCompletion: finished
            )
        }

        let days = ListeningDay.days(
            from: [
                row(1, daysAgo: 0.2, seconds: 300),
                row(2, daysAgo: 0.1, seconds: 100),
                row(1, daysAgo: 0, seconds: 200, finished: true),
                row(1, daysAgo: 2, seconds: 50),
            ],
            calendar: calendar
        )

        XCTAssertEqual(days.count, 2)
        XCTAssertEqual(days[0].entries.map(\.episodeID), [1, 2])
        XCTAssertEqual(days[0].entries[0].seconds, 500)
        XCTAssertTrue(days[0].entries[0].finished)
        XCTAssertEqual(days[0].totalSeconds, 600)
        XCTAssertEqual(days[1].entries.map(\.seconds), [50])
    }

    // MARK: Drift

    func testAShowHasDriftedOnceItPublishesUnplayedForNinetyDays() {
        func show(lastListened: Double?, added: Double, latest: Double?) -> ShowListening {
            ShowListening(
                showID: 1,
                title: "Show",
                addedAt: now.addingTimeInterval(-added * 86_400),
                totalSeconds: 0,
                lastListenedAt: lastListened.map { now.addingTimeInterval(-$0 * 86_400) },
                recentPlayedCount: 0,
                recentCount: 20,
                latestPublishedAt: latest.map { now.addingTimeInterval(-$0 * 86_400) }
            )
        }

        XCTAssertTrue(show(lastListened: 120, added: 400, latest: 2).hasDrifted(now: now))
        // Played last month.
        XCTAssertFalse(show(lastListened: 30, added: 400, latest: 2).hasDrifted(now: now))
        // Nothing new since the last listen: the show stopped, not the listener.
        XCTAssertFalse(show(lastListened: 120, added: 400, latest: 150).hasDrifted(now: now))
        // Never played, and added long ago.
        XCTAssertTrue(show(lastListened: nil, added: 200, latest: 2).hasDrifted(now: now))
        // Never played, but only just added.
        XCTAssertFalse(show(lastListened: nil, added: 10, latest: 2).hasDrifted(now: now))
    }

    // MARK: Database

    func testDatabaseReadsSessionsAcrossShows() async throws {
        let database = try PodcastDatabase(preview: ())
        let alphaShow = try await database.upsertFeed(feedURL: "https://example.com/alpha.rss", feed: makeFeed(title: "Alpha", episodeCount: 3))
        _ = try await database.upsertFeed(feedURL: "https://example.com/beta.rss", feed: makeFeed(title: "Beta", episodeCount: 2))
        let alpha = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [alphaShow])))
        let start = Date(timeIntervalSince1970: 1_750_000_000)

        try await database.recordListeningSession(
            episodeID: alpha[0].id, startedAt: start, endedAt: start.addingTimeInterval(600),
            listenedSeconds: 600, wasCompletion: true
        )
        try await database.recordListeningSession(
            episodeID: alpha[1].id, startedAt: start.addingTimeInterval(86_400), endedAt: start.addingTimeInterval(86_700),
            listenedSeconds: 300, wasCompletion: false
        )
        try await database.setEpisodePlayed(episodeID: alpha[2].id, isPlayed: true)

        let samples = try await database.loadListeningSamples(since: nil)
        XCTAssertEqual(samples.map(\.listenedSeconds), [300, 600])
        XCTAssertTrue(samples.allSatisfy { $0.showID == alphaShow })
        let recent = try await database.loadListeningSamples(since: start.addingTimeInterval(3_600))
        XCTAssertEqual(recent.count, 1)

        let journal = try await database.loadListeningJournal(from: start, to: start.addingTimeInterval(3_600))
        XCTAssertEqual(journal.count, 1)
        XCTAssertEqual(journal.first?.showTitle, "Alpha")
        XCTAssertEqual(journal.first?.episodeTitle, alpha[0].title)

        let shows = try await database.loadShowListening()
        XCTAssertEqual(shows.map(\.title), ["Alpha", "Beta"])
        XCTAssertEqual(shows[0].totalSeconds, 900)
        XCTAssertEqual(shows[0].lastListenedAt, start.addingTimeInterval(86_400))
        // Two listened to and one marked played, of three.
        XCTAssertEqual(shows[0].recentPlayedCount, 3)
        XCTAssertEqual(shows[0].recentCount, 3)
        XCTAssertEqual(shows[1].totalSeconds, 0)
        XCTAssertNil(shows[1].lastListenedAt)
        XCTAssertEqual(shows[1].recentPlayedCount, 0)
        XCTAssertEqual(shows[1].recentCount, 2)
        XCTAssertNotNil(shows[1].latestPublishedAt)
    }

    private func makeFeed(title: String, episodeCount: Int) -> ParsedFeed {
        ParsedFeed(
            title: title,
            author: "Author",
            summary: "Summary",
            artworkURL: nil,
            episodes: (0 ..< episodeCount).map { index in
                ParsedEpisode(
                    guid: "\(title)-\(index)",
                    title: "\(title) \(index)",
                    description: "Notes",
                    audioURL: "https://example.com/\(title)-\(index).mp3",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 86_400),
                    duration: 1_800,
                    artworkURL: nil
                )
            }
        )
    }

    /// Time spent and episode time heard part ways at a speed over 1×; a session with no
    /// stretches kept counts its time for both.
    func testContentHeardCountsTheStretchesThatPlayed() {
        let fast = ListeningSample(
            episodeID: 1, showID: 1, startedAt: now.addingTimeInterval(-3600), listenedSeconds: 600,
            wasCompletion: false,
            heardRanges: [HeardRange(start: 0, end: 900), HeardRange(start: 600, end: 900)]
        )
        let old = sample(episode: 2, daysAgo: 1, seconds: 300)
        XCTAssertEqual(fast.contentSeconds, 1200)
        XCTAssertEqual(old.contentSeconds, 300)
        let summary = ListeningSummary.make(samples: [fast, old], period: .week, now: now, calendar: calendar)
        XCTAssertEqual(summary.totalSeconds, 900)
        XCTAssertEqual(summary.totalContentSeconds, 1500)
    }

}
#endif
