// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A finish is counted once: by the device that heard it end.
@MainActor
final class PlayerPlayCountTests: XCTestCase {
    private let feedURL = "https://example.com/counts.rss"
    private var defaults: PrivateDefaults!

    override func setUp() async throws { defaults = PrivateDefaults() }
    override func tearDown() async throws { defaults.end() }

    private func library() async throws -> (database: PodcastDatabase, repository: PodcastRepository, episode: PodcastEpisode) {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        _ = try await database.upsertFeed(feedURL: feedURL, feed: ParsedFeed(
            title: "C", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(guid: "c1", title: "C1", description: "", audioURL: "http://127.0.0.1:1/c1.mp3",
                                     publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600, artworkURL: nil)]
        ))
        let id = try await database.episodeID(feedURL: feedURL, episodeGUID: "c1")
        try await repository.updateProgress(for: try XCTUnwrap(id), position: 595, duration: 600)
        let loaded = try await repository.loadEpisode(episodeID: try XCTUnwrap(id))
        return (database, repository, try XCTUnwrap(loaded))
    }

    /// A finish that arrives by sync, for the episode paused in the dock, is adopted as it is:
    /// the device that heard it end has already counted it.
    func testAFinishAdoptedFromSyncIsNotCountedAgain() async throws {
        let (database, repository, episode) = try await library()
        let player = PlayerController(repository: repository)
        player.cue(episode)
        XCTAssertFalse(player.isPlaying)

        let remote = SyncStamp(hlc: SyncStamp.systemNowMs() * 1000 + 1_000_000, device: 9)
        try await database.mergeSyncBody(SyncBody(
            record: .episode(feedKey: FeedIdentity.key(for: feedURL), guid: "c1"),
            fields: ["played": SyncField(value: .bool(true), stamp: remote)]
        ), whole: false)
        try await database.projectSyncRecords([.episode(feedKey: FeedIdentity.key(for: feedURL), guid: "c1")])
        NotificationCenter.default.post(LibrarySyncDidApply())
        try await Task.sleep(for: .milliseconds(300))
        await player.waitForPendingWrites()

        XCTAssertEqual(player.currentEpisode?.state.isPlayed, true)
        let saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.isPlayed, true)
        XCTAssertEqual(saved?.state.playCount, 0)
    }

    /// A mark is never a listen: marking the player's episode finished ends it there, but
    /// no play count is added.
    func testMarkingThePlayersEpisodeFinishedIsNotCountedAsAListen() async throws {
        let (_, repository, episode) = try await library()
        let player = PlayerController(repository: repository)
        player.cue(episode)

        let heard = expectation(description: "marked finished delivered")
        let token = NotificationCenter.default.addObserver(for: EpisodeMarkedPlayed.self) { _ in heard.fulfill() }
        defer { NotificationCenter.default.removeObserver(token) }
        try await repository.setPlayed(episodeID: episode.id, isPlayed: true)
        await fulfillment(of: [heard], timeout: 2)
        try await Task.sleep(for: .milliseconds(300))
        await player.waitForPendingWrites()

        XCTAssertEqual(player.currentEpisode?.state.isPlayed, true)
        let saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.isPlayed, true)
        XCTAssertEqual(saved?.state.playCount, 0)
    }

    /// Loading the same episode again after its item failed near the end (Retry, a fresh
    /// link) is not a handoff to another episode: nothing is finished yet.
    func testReloadingTheSameEpisodeNearItsEndDoesNotCountAFinish() async throws {
        let (_, repository, episode) = try await library()
        let player = PlayerController(repository: repository)
        player.play(episode)
        try await Task.sleep(for: .milliseconds(1500))
        player.play(episode)
        await player.waitForPendingWrites()

        let saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.playCount, 0)
        XCTAssertEqual(saved?.state.isPlayed, false)
    }

    /// Play from the lock screen on an item that has failed starts the episode again, rather
    /// than asking the dead item to play and waiting out the deadline.
    func testARemotePlayOnAFailedItemRebuildsIt() async throws {
        let (_, repository, episode) = try await library()
        let player = PlayerController(repository: repository)
        player.play(episode)
        let failed = try XCTUnwrap(player.currentItemForTesting)
        for _ in 0 ..< 100 where failed.status != .failed {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(failed.status, .failed, "the refused connection never failed the item")

        player.handleRemotePlayCommand()

        XCTAssertFalse(player.currentItemForTesting === failed)
        XCTAssertTrue(player.isLoading)
    }
}
