// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Activity's log: the same event within the hour is one line, unless a different event about
/// the same thing stands between; a feed it shows failing since the feed last answered is known
/// to be failing past a launch; a restore from Recently Deleted is a line of its own. And every
/// unfollow made here is in Recently Deleted, marked or not.
final class ActivityRunsAndRestoresTests: SyncTestHarness {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func entry(_ id: Int64, _ event: ActivityEvent, minutesIn: Double, subject: String? = "Show s", showID: Int64? = nil) -> ActivityEntry {
        ActivityEntry(id: id, date: start.addingTimeInterval(minutesIn * 60), event: event,
                      subject: subject, showID: showID, episodeID: nil)
    }

    // MARK: The merge in the log

    /// Follow, Unfollow, Follow within a minute or two: three lines, the second follow last,
    /// not the first follow moved past the unfollow. Logged as the app logs them: a follow with
    /// its show's row, an unfollow by name alone (the row is gone).
    func testAFollowAfterAnUnfollowIsALineOfItsOwn() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: Self.url("s"), feed: Self.feed("s"))
        try await db.recordActivity(.followed, showID: showID, at: start)
        try await db.recordActivity(.unfollowed, subject: "Show s", at: start.addingTimeInterval(60))
        try await db.recordActivity(.followed, showID: showID, at: start.addingTimeInterval(120))
        let log = try await db.loadActivity()
        XCTAssertEqual(log.map(\.event), [.followed, .unfollowed, .followed])
        XCTAssertEqual(log.map(\.date), [start.addingTimeInterval(120), start.addingTimeInterval(60), start])
    }

    /// With nothing about the same thing between, the same event still moves its entry; an
    /// event about nothing in particular (a refresh) between doesn't break it.
    func testTheSameEventWithNothingAboutItBetweenStillMerges() async throws {
        let db = try PodcastDatabase(preview: ())
        try await db.recordActivity(.feedFailed(reason: "Server not found"), subject: "Show s", at: start)
        try await db.recordActivity(.refreshed(checked: 3, newEpisodes: 0, failed: 1, inBackground: false), at: start.addingTimeInterval(5))
        try await db.recordActivity(.followed, subject: "Show t", at: start.addingTimeInterval(10))
        try await db.recordActivity(.feedFailed(reason: "Server not found"), subject: "Show s", at: start.addingTimeInterval(1200))
        let log = try await db.loadActivity()
        XCTAssertEqual(log.filter { $0.event == .feedFailed(reason: "Server not found") }.map(\.date), [start.addingTimeInterval(1200)])
        XCTAssertEqual(log.count, 3)
    }

    /// A day's runs follow the same rule: followed and unfollowed in turn are four lines, not
    /// "Followed · 2 times" and "Unfollowed · 2 times"; a feed failing at every refresh, with
    /// the refreshes between, is still one line.
    func testADifferentEventAboutTheSameThingEndsARun() {
        let turns = [
            entry(4, .unfollowed, minutesIn: 3), entry(3, .followed, minutesIn: 2, showID: 7),
            entry(2, .unfollowed, minutesIn: 1), entry(1, .followed, minutesIn: 0, showID: 7),
        ]
        XCTAssertEqual(ActivityDay.gatheringRuns(turns).map(\.repeatCount), [1, 1, 1, 1])

        let failing = [
            entry(4, .refreshed(checked: 3, newEpisodes: 0, failed: 1, inBackground: false), minutesIn: 41, subject: nil),
            entry(3, .feedFailed(reason: "Not found"), minutesIn: 40, showID: 7),
            entry(2, .refreshed(checked: 3, newEpisodes: 0, failed: 1, inBackground: false), minutesIn: 1, subject: nil),
            entry(1, .feedFailed(reason: "Not found"), minutesIn: 0, showID: 7),
        ]
        XCTAssertEqual(ActivityDay.gatheringRuns(failing).map(\.repeatCount), [2, 2])
    }

    // MARK: A feed known to be failing

    /// A host that can't be found sets no mark of the library's, so the feed was forgotten at
    /// each launch and its failure raised the alert again. What Activity logged of it since it
    /// last answered counts; once it answers, it doesn't.
    func testAFeedActivityShowsFailingSinceItLastAnsweredIsKnownToBeFailing() async throws {
        actor Reachable { var dead: Set<String> = []; func kill(_ show: String) { dead.insert(show) }; func isDead(_ show: String) -> Bool { dead.contains(show) } }
        let reachable = Reachable()
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database, feedLoader: { url, _ in
            let show = url.deletingPathExtension().lastPathComponent
            if await reachable.isDead(show) { throw URLError(.cannotFindHost) }
            return Self.feed(show)
        })
        _ = try await repository.importShow(from: Self.url("s"))
        let dead = try await repository.importShow(from: Self.url("t"))
        let known = try await database.feedsKnownToBeFailing()
        XCTAssertEqual(known, [])

        await reachable.kill("t")
        let result = try await repository.refreshAllShows()
        XCTAssertEqual(result.failedFeeds.map(\.url), [Self.url("t")])

        // A launch later: the library's mark alone (the old rule) doesn't know it.
        let statuses = try await database.showFeedStatuses()
        XCTAssertNil(statuses[dead.id]?.failingSince, "a connection failure sets no mark")
        let afterLaunch = try await database.feedsKnownToBeFailing()
        XCTAssertEqual(afterLaunch, [Self.url("t")])

        try await database.noteFeedRefreshed(showID: dead.id, at: Date().addingTimeInterval(60))
        let answered = try await database.feedsKnownToBeFailing()
        XCTAssertEqual(answered, [], "a failure before the feed last answered is over")
    }

    // MARK: Restores in the log

    func testARestoreIsLoggedAsRestored() async throws {
        let a = try await device("a")
        let showIDs = try await follow(a, "s", "t")
        let episode = try await episodeID(a, "t-1")
        let saved = try await a.repository.saveEpisodeBookmark(episodeID: episode, at: 750, note: "Kicker")
        try await a.repository.removeEpisodeBookmark(saved.bookmark)
        let listID = try await newList(a, "Keepers")
        try await a.repository.deleteEpisodeList(id: listID)
        try await a.repository.deleteShow(showID: showIDs[0])

        let show = try await a.repository.recentlyDeletedShows()
        try await a.repository.restoreRecentlyDeleted(id: try XCTUnwrap(show.first?.id))
        let list = try await a.repository.recentlyDeletedLists()
        try await a.repository.restoreRecentlyDeletedList(id: try XCTUnwrap(list.first?.id))
        let bookmark = try await a.repository.recentlyDeletedBookmarks()
        try await a.repository.restoreRecentlyDeletedBookmark(id: try XCTUnwrap(bookmark.first?.id))

        let restored = try await a.database.loadActivity().filter {
            if case .restored = $0.event { true } else { false }
        }
        XCTAssertEqual(restored.map(\.event), [.restored(.bookmark), .restored(.list), .restored(.show)])
        XCTAssertEqual(restored.map(\.subject), ["t 1", "Keepers", "Show s"])
        XCTAssertEqual(restored.first?.event.title, "Restored")
    }

    // MARK: Every unfollow in Recently Deleted

    /// An unfollow with nothing marked is listed, restores as one with something marked does
    /// (the show's settings with it), and is let go once the show is followed again or a later
    /// unfollow stands for it.
    func testAnUnfollowWithNothingMarkedIsInRecentlyDeleted() async throws {
        let a = try await device("a")
        var showIDs = try await follow(a, "s")
        try await a.database.setNotifiesOfNewEpisodes(true, showID: showIDs[0])
        try await a.database.setAutoDownloadAmount(3, for: .show(showIDs[0]))
        try await a.repository.deleteShow(showID: showIDs[0])
        let entries = try await a.repository.recentlyDeletedShows()
        XCTAssertEqual(entries.map(\.showTitle), ["Show s"])
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual([entry.listEpisodes, entry.saved, entry.bookmarks, entry.downloads], [0, 0, 0, 0])

        let restore = try await a.repository.restoreRecentlyDeleted(id: entry.id)
        XCTAssertEqual(restore, RecentlyDeletedRestore())
        let left = try await a.repository.recentlyDeletedShows()
        XCTAssertEqual(left, [])
        showIDs = try await follow(a, "s")
        let rules = try await a.database.autoDownloadRules()
        XCTAssertEqual(rules.map(\.amount), [3], "the show's rule comes back with the follow")
        let notifies = try await a.database.notifiesOfNewEpisodes(showID: showIDs[0])
        XCTAssertTrue(notifies)

        // Unfollowed twice: one entry. Followed again: none, as there is nothing in it.
        try await a.repository.deleteShow(showID: showIDs[0])
        showIDs = try await follow(a, "s")
        try await a.repository.deleteShow(showID: showIDs[0])
        let once = try await a.repository.recentlyDeletedShows()
        XCTAssertEqual(once.count, 1)
        _ = try await follow(a, "s")
        let followed = try await a.repository.recentlyDeletedShows()
        XCTAssertEqual(followed, [])
    }

    /// The 30 days hold for an entry with nothing in it too.
    func testAnEmptyEntryIsPurgedAfterThirtyDays() async throws {
        let a = try await device("a")
        let showIDs = try await follow(a, "s")
        try await a.repository.deleteShow(showID: showIDs[0])
        try await a.database.purgeRecentlyDeleted(now: Date().addingTimeInterval(29 * 86_400))
        let kept = try await a.database.recentlyDeletedShows()
        XCTAssertEqual(kept.count, 1)
        try await a.database.purgeRecentlyDeleted(now: Date().addingTimeInterval(31 * 86_400))
        let purged = try await a.database.recentlyDeletedShows()
        XCTAssertEqual(purged, [])
    }
}
