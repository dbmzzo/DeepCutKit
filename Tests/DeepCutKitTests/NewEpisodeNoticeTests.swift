// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

final class NewEpisodeNoticeTests: XCTestCase {
    private let feedA = "https://example.com/a.xml"
    private let feedB = "https://example.com/b.xml"

    /// Published `daysAgo` days before now.
    private func episode(_ guid: String, daysAgo: Double) -> ParsedEpisode {
        ParsedEpisode(
            guid: guid,
            title: guid,
            description: "",
            audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSinceNow: -daysAgo * 86_400),
            duration: 600,
            artworkURL: nil
        )
    }

    private func feed(_ title: String, _ episodes: [ParsedEpisode]) -> ParsedFeed {
        ParsedFeed(title: title, author: nil, summary: nil, artworkURL: nil, episodes: episodes)
    }

    private func ids(in database: PodcastDatabase) async throws -> [String: Int64] {
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        return Dictionary(all.map { ($0.guid, $0.id) }, uniquingKeysWith: { first, _ in first })
    }

    /// A long way back, so that everything a test's refresh brings in comes after it.
    private let before = Date(timeIntervalSinceNow: -3_600)

    func testOnlyWhatARefreshBringsInIsAnnouncedAndOnlyOnce() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let a = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 2)]))
        let b = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [episode("b1", daysAgo: 2)]))

        // Switched on, what is already here is not news.
        try await repository.setNotifiesOfNewEpisodes(true, showID: a)
        var isOn = await repository.notifiesOfNewEpisodes(showID: a)
        XCTAssertTrue(isOn)
        isOn = await repository.notifiesOfNewEpisodes(showID: b)
        XCTAssertFalse(isOn)
        var notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [])

        // A refresh brings two to the show that announces and one to the show that doesn't.
        try await database.setNotifiesOfNewEpisodes(false, showID: a)
        try await database.setNotifiesOfNewEpisodes(true, showID: a, now: before)
        _ = try await repository.takeNewEpisodeNotices(now: Date())
        try await Task.sleep(for: .milliseconds(20))
        _ = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [
            episode("a1", daysAgo: 2), episode("a2", daysAgo: 1), episode("a3", daysAgo: 0.1),
        ]))
        _ = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [
            episode("b1", daysAgo: 2), episode("b2", daysAgo: 0.1),
        ]))
        let byGUID = try await ids(in: database)
        notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [NewEpisodeNotice(showID: a, episodeIDs: [byGUID["a3"]!, byGUID["a2"]!])])

        // Taken, they are not handed out again.
        notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [])
        let count = await repository.notifyingShowCount()
        XCTAssertEqual(count, 1)
    }

    func testFinishedHiddenAndOldEpisodesAreNotAnnounced() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let a = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 20)]))
        try await database.setNotifiesOfNewEpisodes(true, showID: a, now: before)
        _ = try await repository.takeNewEpisodeNotices(now: before)

        // A back catalogue reissued (old dates), one finished elsewhere, one hidden, one new.
        _ = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [
            episode("a1", daysAgo: 20), episode("old", daysAgo: 8),
            episode("finished", daysAgo: 1), episode("hidden", daysAgo: 1), episode("new", daysAgo: 1),
        ]))
        let byGUID = try await ids(in: database)
        try await repository.setPlayed(episodeID: byGUID["finished"]!, isPlayed: true)
        try await repository.setEpisodeHidden(episodeID: byGUID["hidden"]!, isHidden: true)

        let notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [NewEpisodeNotice(showID: a, episodeIDs: [byGUID["new"]!])])
    }

    func testAShowSwitchedOffOrUnfollowedAnnouncesNothing() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let a = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 2)]))
        let b = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [episode("b1", daysAgo: 2)]))
        try await database.setNotifiesOfNewEpisodes(true, showID: a, now: before)
        try await database.setNotifiesOfNewEpisodes(true, showID: b, now: before)
        _ = try await repository.takeNewEpisodeNotices(now: before)

        _ = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 2), episode("a2", daysAgo: 1)]))
        _ = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [episode("b1", daysAgo: 2), episode("b2", daysAgo: 1)]))
        try await repository.setNotifiesOfNewEpisodes(false, showID: a)
        try await repository.deleteShow(showID: b)

        let notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [])
    }

    func testSeveralShowsAreSwitchedAtOnceAndOneAlreadyOnKeepsItsTime() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        let a = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 20)]))
        let b = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [episode("b1", daysAgo: 2)]))
        try await database.setNotifiesOfNewEpisodes(true, showID: a, now: before)
        _ = try await database.upsertFeed(feedURL: feedA, feed: feed("A", [episode("a1", daysAgo: 20), episode("a2", daysAgo: 1)]))
        _ = try await database.upsertFeed(feedURL: feedB, feed: feed("B", [episode("b1", daysAgo: 2), episode("b2", daysAgo: 1)]))

        // Turned on for all: the show already on still has its episode to announce, and the
        // one newly on starts from now.
        try await repository.setNotifiesOfNewEpisodes(true, showIDs: [a, b])
        var on = await repository.notifyingShowIDs()
        XCTAssertEqual(on, [a, b])
        let byGUID = try await ids(in: database)
        let notices = try await repository.takeNewEpisodeNotices()
        XCTAssertEqual(notices, [NewEpisodeNotice(showID: a, episodeIDs: [byGUID["a2"]!])])

        try await repository.setNotifiesOfNewEpisodes(false, showIDs: [a, b])
        on = await repository.notifyingShowIDs()
        XCTAssertEqual(on, [])
    }
}
