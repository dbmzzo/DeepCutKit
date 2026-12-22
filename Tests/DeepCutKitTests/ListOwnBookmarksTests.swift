// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A list's own bookmarks, counted for its page's Bookmarks row; unnoted bookmarks gathered into a line of
/// timecodes; and Activity's repeated runs gathered into one line.
final class ListOwnBookmarksTests: XCTestCase {
    private let feedURL = "https://example.com/own-bookmarks.rss"

    /// Four episodes; the first has a noted and two unnoted bookmarks, the third one noted bookmark.
    private func library() async throws -> (PodcastDatabase, [PodcastEpisode]) {
        let db = try PodcastDatabase(preview: ())
        let episodes = (0 ..< 4).map { index in
            ParsedEpisode(
                guid: "p-\(index)", title: index == 2 ? "Zeppelins" : "Episode \(index)", description: "",
                audioURL: "https://example.com/p-\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index * 86_400)),
                duration: 1800, artworkURL: nil
            )
        }
        _ = try await db.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "Own Bookmarks", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        var spec = EpisodeQuerySpec()
        spec.settings.sort = .oldestFirst
        let rows = try await db.loadEpisodes(spec)
        _ = try await db.addEpisodeBookmark(episodeID: rows[0].id, at: 30, note: "the quote")
        _ = try await db.addEpisodeBookmark(episodeID: rows[0].id, at: 60)
        _ = try await db.addEpisodeBookmark(episodeID: rows[0].id, at: 90, note: "   ")
        _ = try await db.addEpisodeBookmark(episodeID: rows[2].id, at: 120, note: "zeppelin story")
        return (db, rows)
    }

    func testAListsBookmarksAreCountedWithTheNotedOnesAsItsBookmarksPageReadsThem() async throws {
        let (db, _) = try await library()
        let repository = PodcastRepository(database: db)
        let every = try await db.saveEpisodeList(
            title: "Every", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let found = try await db.saveEpisodeList(
            title: "Zeppelins", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "zeppelins", randomSeed: nil
        )
        let lists = try await db.loadEpisodeLists()

        let all = try XCTUnwrap(lists.first { $0.id == every })
        let allCount = try await repository.bookmarkCount(in: all)
        XCTAssertEqual(allCount, BookmarkCount(bookmarks: 4, noted: 2), "a note of spaces is no note")
        let allEntries = try await repository.bookmarkEntries(in: all)
        XCTAssertEqual(allEntries.count, allCount.bookmarks, "the count is what the Bookmarks page lists")

        let narrowed = try XCTUnwrap(lists.first { $0.id == found })
        let narrowedCount = try await repository.bookmarkCount(in: narrowed)
        XCTAssertEqual(narrowedCount, BookmarkCount(bookmarks: 1, noted: 1), "the list's find narrows its bookmarks")
    }

    func testAListWithoutBookmarksCountsNone() async throws {
        let (db, rows) = try await library()
        let repository = PodcastRepository(database: db)
        let first = try await db.episodeBookmarks(episodeID: rows[0].id)
        let third = try await db.episodeBookmarks(episodeID: rows[2].id)
        for bookmark in first + third {
            try await db.removeEpisodeBookmark(bookmark)
        }
        let id = try await db.saveEpisodeList(
            title: "Every", showID: nil, sort: .newestFirst, filter: .all,
            downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let lists = try await db.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == id })
        let count = try await repository.bookmarkCount(in: list)
        XCTAssertEqual(count, BookmarkCount(bookmarks: 0, noted: 0))
    }

    func testUnnotedBookmarksAreGatheredButOneBeingGivenANote() {
        let bookmarks = [
            EpisodeBookmark(id: "a", episodeID: 1, time: 10, note: "kept"),
            EpisodeBookmark(id: "b", episodeID: 1, time: 20, note: ""),
            EpisodeBookmark(id: "c", episodeID: 1, time: 30, note: " \n"),
            EpisodeBookmark(id: "d", episodeID: 1, time: 40, note: ""),
        ]
        let parted = EpisodeBookmark.gathered(bookmarks)
        XCTAssertEqual(parted.rows.map(\.id), ["a"])
        XCTAssertEqual(parted.loose.map(\.id), ["b", "c", "d"], "in time order")

        let editing = EpisodeBookmark.gathered(bookmarks, keeping: ["c"])
        XCTAssertEqual(editing.rows.map(\.id), ["a", "c"])
        XCTAssertEqual(editing.loose.map(\.id), ["b", "d"])
    }

    // MARK: Activity's runs

    private func entry(_ id: Int64, _ event: ActivityEvent, minutes: Double, subject: String? = nil, showID: Int64? = nil) -> ActivityEntry {
        let base = Date(timeIntervalSince1970: 1_780_000_000 - 1_780_000_000.truncatingRemainder(dividingBy: 86_400) + 36_000)
        return ActivityEntry(id: id, date: base.addingTimeInterval(minutes * 60), event: event, subject: subject, showID: showID, episodeID: nil)
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A refresh failing the same two feeds every 20 minutes is three lines, not twelve.
    func testARefreshAndItsFailuresRepeatingAreEachOneLine() throws {
        var entries: [ActivityEntry] = []
        var id: Int64 = 0
        for run in 0 ..< 4 {
            let at = Double(run * 20)
            id += 1; entries.append(entry(id, .refreshed(checked: 94, newEpisodes: run, failed: 2, inBackground: false), minutes: at))
            id += 1; entries.append(entry(id, .feedFailed(reason: "The server couldn’t be found."), minutes: at, subject: "Fern Grove", showID: 7))
            id += 1; entries.append(entry(id, .feedFailed(reason: "gone"), minutes: at, subject: "Other", showID: 8))
        }
        let day = try XCTUnwrap(ActivityDay.days(from: entries, calendar: utc).first)
        XCTAssertEqual(day.entries.count, 3)
        XCTAssertEqual(day.entries.map(\.repeatCount), [4, 4, 4])
        let refresh = try XCTUnwrap(day.entries.first { if case .refreshed = $0.event { true } else { false } })
        XCTAssertEqual(refresh.event, .refreshed(checked: 94, newEpisodes: 6, failed: 2, inBackground: false))
        XCTAssertEqual(refresh.firstDate, entries[0].date)
        XCTAssertEqual(refresh.date, entries[9].date)
        let detail = try XCTUnwrap(refresh.detail)
        XCTAssertTrue(detail.contains("4 times, "), detail)
        XCTAssertTrue(day.entries.contains { $0.subject == "Fern Grove" && $0.repeatCount == 4 })
        let failure = try XCTUnwrap(day.entries.first { $0.subject == "Fern Grove" }?.detail)
        XCTAssertTrue(failure.contains("found · 4 times, "), "a sentence's full stop goes before the count: \(failure)")
    }

    /// Something that happens once breaks a run: the line says the run, not the day.
    func testAnEventHappeningOnceBreaksARun() throws {
        let failed = ActivityEvent.refreshed(checked: 94, newEpisodes: 0, failed: 1, inBackground: true)
        let entries = [
            entry(1, failed, minutes: 0),
            entry(2, failed, minutes: 20),
            entry(3, .followed, minutes: 30, subject: "New", showID: 9),
            entry(4, failed, minutes: 40),
            entry(5, failed, minutes: 60),
            entry(6, failed, minutes: 80),
        ]
        let day = try XCTUnwrap(ActivityDay.days(from: entries, calendar: utc).first)
        XCTAssertEqual(day.entries.map(\.id), [6, 3, 2], "newest first, each run at its latest")
        XCTAssertEqual(day.entries.map(\.repeatCount), [3, 1, 2])
        XCTAssertEqual(day.entries[0].firstDate, entries[3].date)
    }

    /// A day's clean refreshes stay one line, whatever comes between them.
    func testCleanRefreshesAreOneLineForTheDay() throws {
        let clean = ActivityEvent.refreshed(checked: 94, newEpisodes: 1, failed: 0, inBackground: true)
        let entries = [
            entry(1, clean, minutes: 0),
            entry(2, .downloaded, minutes: 10, subject: "One", showID: 1),
            entry(3, clean, minutes: 60),
        ]
        let day = try XCTUnwrap(ActivityDay.days(from: entries, calendar: utc).first)
        XCTAssertEqual(day.entries.map(\.id), [3, 2])
        XCTAssertEqual(day.entries[0].repeatCount, 2)
        XCTAssertEqual(day.entries.last?.detail, "One")
    }
}
