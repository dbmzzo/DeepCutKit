// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// The player keeps the listener's place: a move made while paused, and a finished episode
/// played from a time in it.
@MainActor
final class PlayerPlaceTests: XCTestCase {
    private let feedURL = "https://example.com/place.rss"
    private var defaults: PrivateDefaults!

    override func setUp() async throws { defaults = PrivateDefaults() }
    override func tearDown() async throws { defaults.end() }

    private func library(position: Double = 100, finished: Bool = false)
        async throws -> (repository: PodcastRepository, episode: PodcastEpisode)
    {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        _ = try await database.upsertFeed(feedURL: feedURL, feed: ParsedFeed(
            title: "P", author: nil, summary: nil, artworkURL: nil,
            episodes: [ParsedEpisode(guid: "p1", title: "P1", description: "", audioURL: "http://127.0.0.1:1/p1.mp3",
                                     publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 3600, artworkURL: nil)]
        ))
        let found = try await database.episodeID(feedURL: feedURL, episodeGUID: "p1")
        let id = try XCTUnwrap(found)
        if position > 0 { try await repository.updateProgress(for: id, position: position, duration: 3600) }
        if finished { try await repository.setPlayed(episodeID: id, isPlayed: true) }
        let loaded = try await repository.loadEpisode(episodeID: id)
        return (repository, try XCTUnwrap(loaded))
    }

    /// A skip or a scrub made while paused is saved: it was kept only in memory, and the
    /// place went back when the app closed.
    func testAMoveMadeWhilePausedIsSaved() async throws {
        let (repository, episode) = try await library(position: 100)
        let player = PlayerController(repository: repository)
        player.cue(episode)
        XCTAssertFalse(player.isPlaying)

        player.seek(by: 30)
        player.seek(by: 30)
        // Going to the background saves it at once, without the wait a scrub's steps share.
        player.persistPlaybackProgressOnBackground()
        await player.waitForPendingWrites()
        var saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.positionSeconds ?? 0, 160, accuracy: 0.5)

        // Left alone, it is saved a moment after the last move.
        player.seek(to: 600)
        try await Task.sleep(for: PlayerController.pausedPlaceDelay + .milliseconds(400))
        await player.waitForPendingWrites()
        saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.positionSeconds ?? 0, 600, accuracy: 0.5)
        XCTAssertEqual(player.currentEpisode?.state.positionSeconds ?? 0, 600, accuracy: 0.5, "its rows read the new place")
    }

    /// A finished episode played from a time in it (a bookmark) is started again and keeps
    /// its place: its saves were refused as a finished episode's, so a pause kept nothing and
    /// the next tap started it over.
    func testAFinishedEpisodePlayedFromATimeIsStartedAgainAndKeepsItsPlace() async throws {
        let (repository, episode) = try await library(position: 0, finished: true)
        XCTAssertTrue(episode.state.isPlayed)
        let player = PlayerController(repository: repository)

        player.play(episode, startAt: 606)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.currentEpisode?.state.isPlayed, false)
        await player.waitForPendingWrites()
        var saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.isPlayed, false)
        XCTAssertEqual(saved?.state.positionSeconds ?? 0, 606, accuracy: 0.5)

        // Paused, and moved on: the place is kept.
        player.togglePlayPause()
        player.seek(to: 700)
        await player.waitForPendingWrites()
        saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.isPlayed, false)
        XCTAssertEqual(saved?.state.positionSeconds ?? 0, 700, accuracy: 0.5)
    }

    /// A bookmark's play in the player's own episode plays from there, paused or not, and a
    /// finished one is started again.
    func testPlayingThePlayersEpisodeFromATimeStartsIt() async throws {
        let (repository, episode) = try await library(position: 0, finished: true)
        let player = PlayerController(repository: repository)
        player.cue(episode)
        XCTAssertFalse(player.isPlaying)

        player.playCurrentEpisode(from: 250)
        XCTAssertTrue(player.isPlaying, "it only moved the time, and stayed paused")
        XCTAssertEqual(player.currentTime, 250, accuracy: 0.5)
        XCTAssertEqual(player.currentEpisode?.state.isPlayed, false)
        await player.waitForPendingWrites()
        let saved = try await repository.loadEpisode(episodeID: episode.id)
        XCTAssertEqual(saved?.state.isPlayed, false)
    }

    /// Chapters and a transcript loaded for an episode drawn from a feed are still the
    /// player's episode's once it has its row: answered after that, they were dropped, and the
    /// dock never offered chapters for a show that isn't followed.
    func testWhatWasLoadedForADrawnEpisodeIsItsRowsToo() async throws {
        let (repository, _) = try await library()
        let drawn = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/elsewhere.rss", guid: "e1", title: "E1", showTitle: "Elsewhere",
            episodeDescription: "", audioURL: "http://127.0.0.1:1/e1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        XCTAssertTrue(drawn.isPreview)
        let player = PlayerController(repository: repository)
        player.play(drawn)
        XCTAssertTrue(player.isCurrent(loadedFor: drawn.id))
        await player.waitForPendingWrites()

        let row = try XCTUnwrap(player.currentEpisode)
        XCTAssertFalse(row.isPreview, "its first save gave it a row")
        XCTAssertTrue(player.isCurrent(loadedFor: drawn.id))
        XCTAssertTrue(player.isCurrent(loadedFor: row.id))
        XCTAssertFalse(player.isCurrent(loadedFor: row.id + 1))
    }

    /// The sleep timer counts only while playing: paused, the time left stands still.
    func testTheSleepTimerCountsOnlyWhilePlaying() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var countdown = SleepCountdown(total: 600)
        XCTAssertNil(countdown.endDate, "set while paused, it waits")
        XCTAssertEqual(countdown.remaining(at: start.addingTimeInterval(75)), 600)

        countdown.setPlaying(true, at: start)
        XCTAssertEqual(countdown.endDate, start.addingTimeInterval(600))
        XCTAssertEqual(countdown.remaining(at: start.addingTimeInterval(100)), 500)

        countdown.setPlaying(false, at: start.addingTimeInterval(100))
        XCTAssertNil(countdown.endDate)
        XCTAssertEqual(countdown.remaining(at: start.addingTimeInterval(1_000)), 500, "75 s paused took a minute off")

        countdown.setPlaying(true, at: start.addingTimeInterval(1_000))
        XCTAssertEqual(countdown.endDate, start.addingTimeInterval(1_500))
        XCTAssertEqual(countdown.remaining(at: start.addingTimeInterval(2_000)), 0)
    }

    func testThePlayersSleepTimerStandsStillWhilePaused() async throws {
        let (repository, episode) = try await library()
        let player = PlayerController(repository: repository)
        player.cue(episode)
        player.setSleepTimer(minutes: 10)
        XCTAssertEqual(player.sleepTimerRemaining, 600)
        XCTAssertNil(player.sleepTimerEndDate, "paused, there is no end to count to")

        player.togglePlayPause()
        XCTAssertTrue(player.isPlaying)
        let end = try XCTUnwrap(player.sleepTimerEndDate)
        XCTAssertEqual(end.timeIntervalSinceNow, 600, accuracy: 5)

        player.togglePlayPause()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimerEndDate)
        let left = try XCTUnwrap(player.sleepTimerRemaining)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(player.sleepTimerRemaining, left, "it ticked on while paused")
        player.cancelSleepTimer()
    }
}

/// Up Next says what it did, and its Undo takes back only that.
@MainActor
final class UpNextAdditionTests: XCTestCase {
    private let feedURL = "https://example.com/upnext.rss"
    private var defaults: PrivateDefaults!
    private var said: [(text: String, undo: (@MainActor () -> Void)?)] = []
    private var showBefore: ((String, (@MainActor () -> Void)?) -> Void)!
    private var showLastingBefore: ((String, (@MainActor () -> Void)?) -> Void)?
    private var showWithDestinationBefore: ((String, PlayerNotice.Destination?, Bool, (@MainActor () -> Void)?) -> Void)?

    override func setUp() async throws {
        defaults = PrivateDefaults()
        said = []
        showBefore = PlayerNotice.show
        showLastingBefore = PlayerNotice.showLasting
        showWithDestinationBefore = PlayerNotice.showWithDestination
        PlayerNotice.showLasting = nil
        PlayerNotice.showWithDestination = nil
        PlayerNotice.show = { [weak self] text, undo in self?.said.append((text, undo)) }
    }

    override func tearDown() async throws {
        PlayerNotice.show = showBefore
        PlayerNotice.showLasting = showLastingBefore
        PlayerNotice.showWithDestination = showWithDestinationBefore
        defaults.end()
    }

    /// A library of `count` episodes, e0 the newest; the ids in that order.
    private func library(_ count: Int) async throws -> (repository: PodcastRepository, ids: [Int64]) {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database)
        _ = try await database.upsertFeed(feedURL: feedURL, feed: ParsedFeed(
            title: "U", author: nil, summary: nil, artworkURL: nil,
            episodes: (0..<count).map { index in
                ParsedEpisode(guid: "u\(index)", title: "U\(index)", description: "", audioURL: "http://127.0.0.1:1/u\(index).mp3",
                              publishedAt: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 86_400), duration: 600, artworkURL: nil)
            }
        ))
        var ids: [Int64] = []
        for index in 0..<count {
            let found = try await database.episodeID(feedURL: feedURL, episodeGUID: "u\(index)")
            ids.append(try XCTUnwrap(found))
        }
        return (repository, ids)
    }

    private func episodes(_ ids: [Int64], in repository: PodcastRepository) async throws -> [PodcastEpisode] {
        var found: [PodcastEpisode] = []
        for id in ids {
            let loaded = try await repository.loadEpisode(episodeID: id)
            found.append(try XCTUnwrap(loaded))
        }
        return found
    }

    /// The queue attached to a player with something in it, so an add is not cued instead.
    private func queue(_ repository: PodcastRepository, playing id: Int64) async throws -> PlayQueue {
        let player = PlayerController(repository: repository)
        let current = try await repository.loadEpisode(episodeID: id)
        player.cue(try XCTUnwrap(current))
        await player.waitForPendingWrites()
        PlayQueue.shared.attach(repository: repository, player: player)
        self.player = player
        return PlayQueue.shared
    }
    private var player: PlayerController?

    /// At 200, Play Last says Up Next is full and changes nothing: it said "Added to Up Next
    /// · Marked unplayed" and did neither.
    func testPlayLastWithUpNextFullSaysSoAndChangesNothing() async throws {
        let limit = PodcastDatabase.playQueueLimit
        let (repository, ids) = try await library(limit + 3)
        let queue = try await queue(repository, playing: ids[limit + 2])
        _ = try await repository.enqueue(episodeIDs: Array(ids[0..<limit]), atFront: false)
        try await repository.setPlayed(episodeID: ids[limit], isPlayed: true)
        let finished = try await episodes([ids[limit]], in: repository)[0]
        XCTAssertTrue(finished.state.isPlayed)

        queue.playLast(finished)
        await queue.lastPut?.value

        XCTAssertEqual(said.last?.text, PlayQueue.fullText)
        XCTAssertNil(said.last?.undo, "nothing went in, so there is nothing to take back")
        let after = try await repository.loadEpisode(episodeID: finished.id)
        XCTAssertEqual(after?.state.isPlayed, true, "a finished episode stays finished")
        let state = try await repository.playQueueState()
        XCTAssertEqual(state.handPicked.count, limit)
        XCTAssertFalse(state.episodeIDs.contains(finished.id))

        // Play Next always adds.
        queue.playNext(finished)
        await queue.lastPut?.value
        XCTAssertEqual(said.last?.text, "Playing next · Marked unplayed")
        let next = try await repository.playQueueState()
        XCTAssertEqual(next.episodeIDs.first, finished.id)
    }

    /// Play Last of several counts what went in, and says how many it marked unplayed.
    func testPlayLastOfSeveralCountsWhatItAdded() async throws {
        let limit = PodcastDatabase.playQueueLimit
        let (repository, ids) = try await library(limit + 6)
        let queue = try await queue(repository, playing: ids[limit + 5])
        _ = try await repository.enqueue(episodeIDs: Array(ids[0..<(limit - 2)]), atFront: false)
        // Five picked, all finished: two fit.
        let picked = Array(ids[(limit - 2)..<(limit + 3)])
        try await repository.setPlayed(episodeIDs: picked, isPlayed: true)

        queue.add(try await episodes(picked, in: repository), atFront: false)
        await queue.lastPut?.value

        XCTAssertEqual(said.last?.text, "2 of 5 added to Up Next · Up Next holds \(limit) · 2 marked unplayed")
        let state = try await repository.playQueueState()
        XCTAssertEqual(state.handPicked.count, limit)
        let after = try await episodes(picked, in: repository)
        XCTAssertEqual(after.map(\.state.isPlayed), [false, false, true, true, true], "only those that went in are unplayed")
    }

    /// The Undo of an add takes out what it added and puts back what it only moved: it took
    /// out every episode of the batch, those up next before it among them.
    func testUndoOfAnAddLeavesWhatWasUpNextBefore() async throws {
        let (repository, ids) = try await library(6)
        let queue = try await queue(repository, playing: ids[5])
        _ = try await repository.enqueue(episodeIDs: [ids[0], ids[1], ids[2]], atFront: false)

        queue.add(try await episodes([ids[1], ids[3]], in: repository), atFront: false)
        await queue.lastPut?.value
        var state = try await repository.playQueueState()
        XCTAssertEqual(state.handPicked, [ids[0], ids[2], ids[1], ids[3]])
        XCTAssertEqual(said.last?.text, "2 added to Up Next")

        let addition = try await repository.putUpNext([], atFront: false)
        XCTAssertEqual(addition.written, [])
        let undo = try XCTUnwrap(said.last?.undo)
        undo()
        // The Undo's write is the queue's own task: wait for Up Next to settle.
        for _ in 0..<40 {
            state = try await repository.playQueueState()
            if state.handPicked.count == 3 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(state.handPicked, [ids[0], ids[1], ids[2]], "as it stood before the add")
    }

    /// The engine's own account of an add, which the words and the Undo go by.
    func testAnAddSaysWhatItAddedMovedAndLeftOut() async throws {
        let (repository, ids) = try await library(5)
        let all = try await episodes(ids, in: repository)
        _ = try await repository.putUpNext([all[0], all[1]], atFront: false)
        let addition = try await repository.putUpNext([all[1], all[2]], atFront: true)
        XCTAssertEqual(addition.added, [ids[2]])
        XCTAssertEqual(addition.moved, [ids[1]])
        XCTAssertEqual(addition.leftOut, 0)
        XCTAssertEqual(addition.handPickedBefore, [ids[0], ids[1]])
        XCTAssertEqual(addition.queue, [ids[1], ids[2], ids[0]])

        try await repository.takeBackUpNext(addition)
        let state = try await repository.playQueueState()
        XCTAssertEqual(state.handPicked, [ids[0], ids[1]])
    }
}
