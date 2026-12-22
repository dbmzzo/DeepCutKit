// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

final class AutoDownloadTests: XCTestCase {
    private func episode(_ guid: String, day: Int) -> ParsedEpisode {
        ParsedEpisode(
            guid: guid,
            title: guid,
            description: "",
            audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
            duration: 600,
            artworkURL: nil
        )
    }

    /// Two shows: `a1`…`a5` on days 1 to 5, `b1`, `b2` on days 6 and 7.
    private func makeLibrary() async throws -> (repository: PodcastRepository, a: Int64, b: Int64, ids: [String: Int64]) {
        let database = try PodcastDatabase(preview: ())
        let a = try await database.upsertFeed(
            feedURL: "https://example.com/a.xml",
            feed: ParsedFeed(title: "A", author: nil, summary: nil, artworkURL: nil,
                             episodes: (1...5).map { episode("a\($0)", day: $0) })
        )
        let b = try await database.upsertFeed(
            feedURL: "https://example.com/b.xml",
            feed: ParsedFeed(title: "B", author: nil, summary: nil, artworkURL: nil,
                             episodes: [episode("b1", day: 6), episode("b2", day: 7)])
        )
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        let ids = Dictionary(all.map { ($0.guid, $0.id) }, uniquingKeysWith: { first, _ in first })
        return (PodcastRepository(database: database), a, b, ids)
    }

    /// Recorded against the episode's own audio address, as a list reads a download.
    private func download(_ guid: String, _ ids: [String: Int64], in repository: PodcastRepository, automatic: Bool) async throws {
        let id = ids[guid]!
        try await repository.database.saveEpisodeDownload(
            episodeID: id, originalAudioURL: "https://example.com/\(guid).mp3",
            localFilename: "test-\(id).mp3", downloadedAt: .now, byteCount: 100
        )
        if automatic { try await repository.markAutoDownload(episodeID: id) }
    }

    func testAShowKeepsItsNewestUnfinishedEpisodes() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        try await repository.setAutoDownloadAmount(2, for: .show(library.a))
        let amount = await repository.autoDownloadAmount(for: .show(library.a))
        XCTAssertEqual(amount, 2)

        var plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan, AutoDownloadPlan(start: [ids["a5"]!, ids["a4"]!]))

        // A finished one and a hidden one give their places to the next.
        try await repository.setPlayed(episodeID: ids["a5"]!, isPlayed: true)
        try await repository.setEpisodeHidden(episodeID: ids["a4"]!, isHidden: true)
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [ids["a3"]!, ids["a2"]!])
        XCTAssertEqual(plan.remove, [])

        // Off, there is nothing to start.
        try await repository.setAutoDownloadAmount(0, for: .show(library.a))
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan, AutoDownloadPlan())
    }

    func testAListKeepsItsFirstEpisodesInItsOrder() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        let listID = try await repository.saveEpisodeList(
            title: "Oldest of A", showID: nil, selectedShowIDs: [library.a], sort: .oldestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await repository.setAutoDownloadAmount(3, for: .list(listID))
        // A show's rule beside it: an episode both want is started once.
        try await repository.setAutoDownloadAmount(5, for: .show(library.a))
        let plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [ids["a1"]!, ids["a2"]!, ids["a3"]!, ids["a5"]!, ids["a4"]!])

        // A rule goes with its list.
        try await repository.deleteEpisodeList(id: listID)
        let rules = try await repository.database.autoDownloadRules()
        XCTAssertEqual(rules, [AutoDownloadRule(owner: .show(library.a), amount: 5)])
    }

    func testOnlyARulesOwnDownloadsAreRemoved() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        try await repository.setAutoDownloadAmount(1, for: .show(library.a))
        // Three the rule made, one made by hand, none of them the show's newest.
        try await download("a1", ids, in: repository, automatic: true)
        try await download("a2", ids, in: repository, automatic: true)
        try await download("a3", ids, in: repository, automatic: true)
        try await download("a4", ids, in: repository, automatic: false)

        try await repository.updateProgress(for: ids["a1"]!, position: 30, duration: 600)

        var plan = try await repository.autoDownloadPlan(playingEpisodeID: ids["a2"]!)
        XCTAssertEqual(plan.start, [ids["a5"]!])
        // Not the player's, not one partway heard, and never the one asked for by hand.
        XCTAssertEqual(plan.remove, [ids["a3"]!])

        // One downloaded by hand after a rule had it is the reader's.
        await repository.forgetAutoDownload(episodeID: ids["a3"]!)
        plan = try await repository.autoDownloadPlan(playingEpisodeID: ids["a2"]!)
        XCTAssertEqual(plan.remove, [])

        // The one partway heard goes once it is finished.
        try await repository.setPlayed(episodeID: ids["a1"]!, isPlayed: true)
        plan = try await repository.autoDownloadPlan(playingEpisodeID: ids["a2"]!)
        XCTAssertEqual(plan.remove, [ids["a1"]!])

        // One that is wanted and downloaded is left where it is.
        try await download("a5", ids, in: repository, automatic: true)
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [])
        XCTAssertFalse(plan.remove.contains(ids["a5"]!))
    }

    func testAnAutomaticDownloadRemovedByHandIsNotFetchedAgain() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        try await repository.setAutoDownloadAmount(1, for: .show(library.b))
        try await download("b2", ids, in: repository, automatic: true)
        _ = try await repository.deleteEpisodeDownload(episodeID: ids["b2"]!)

        var plan = try await repository.autoDownloadPlan()
        // Its place goes to the next.
        XCTAssertEqual(plan, AutoDownloadPlan(start: [ids["b1"]!]))

        // Downloaded by hand, it is forgotten, and a rule may want it again later.
        await repository.forgetAutoDownload(episodeID: ids["b2"]!)
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [ids["b2"]!])

        // A rule goes with its show, and the marks with their episodes.
        try await repository.markAutoDownload(episodeID: ids["b2"]!)
        try await repository.deleteShow(showID: library.b)
        let rules = try await repository.database.autoDownloadRules()
        XCTAssertEqual(rules, [])
        let marks = try await repository.database.autoDownloadMarks()
        XCTAssertTrue(marks.automatic.isEmpty && marks.skipped.isEmpty)
    }

    /// A list's rule takes its episodes of shows that aren't followed too, in their places
    /// among the library's; one finished, as Mark All marks it, gives its
    /// place to the next, and one a rule downloaded is the rules' to remove.
    func testAListsRuleTakesItsHeldEpisodes() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        let listID = try await repository.saveEpisodeList(
            title: "Oldest of A", showID: nil, selectedShowIDs: [library.a], sort: .oldestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let lists = try await repository.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        let drawn = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/c.xml", guid: "c1", title: "c1", showTitle: "C",
            episodeDescription: "", audioURL: "https://example.com/c1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await repository.addHeldEpisode(drawn, to: list)
        // It is a row now, under a show that isn't followed.
        let held = try await repository.keepEpisode(drawn)
        XCTAssertGreaterThan(held.id, 0)
        try await repository.setAutoDownloadAmount(2, for: .list(listID))

        var plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [held.id, ids["a1"]!], "the held one stands first, being oldest")

        // Finished as Mark All finishes it: the next takes its place. And put back by its Undo.
        try await repository.setPreviewListenStates([(episode: held, state: EpisodeListenState(
            positionSeconds: 0, isPlayed: true, playCount: 1, lastPlayedAt: nil
        ))])
        var members = try await repository.database.unfollowedMembersForTesting(listID: listID)
        XCTAssertEqual(members.first?.episode.state.isPlayed, true)
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [ids["a1"]!, ids["a2"]!])
        try await repository.setPreviewListenStates([(episode: held, state: held.state)])
        members = try await repository.database.unfollowedMembersForTesting(listID: listID)
        XCTAssertEqual(members.first?.episode.state.isPlayed, false)

        // Downloaded by the rule: automatic in Storage, and removed once no rule wants it.
        try await repository.markAutoDownload(episodeID: held.id)
        try await repository.database.saveEpisodeDownload(
            episodeID: held.id, originalAudioURL: held.audioURL, localFilename: "outside-1-c1.mp3",
            downloadedAt: .now, byteCount: 100
        )
        let stored = try await repository.storedDownloads()
        XCTAssertEqual(stored.first { $0.episodeID == held.id }?.isAutomatic, true)
        try await repository.setAutoDownloadAmount(0, for: .list(listID))
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.remove, [held.id])

        // Removed by hand instead, it is passed over from then on.
        try await repository.setAutoDownloadAmount(2, for: .list(listID))
        _ = try await repository.deleteEpisodeDownload(episodeID: held.id)
        plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan.start, [ids["a1"]!, ids["a2"]!])
    }

    func testStoredDownloadsSayWhichAreAutomatic() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let ids = library.ids
        try await download("a1", ids, in: repository, automatic: true)
        try await download("b1", ids, in: repository, automatic: false)
        let stored = try await repository.storedDownloads()
        XCTAssertEqual(Set(stored.map(\.episodeID)), [ids["a1"]!, ids["b1"]!])
        XCTAssertEqual(stored.first { $0.episodeID == ids["a1"]! }?.isAutomatic, true)
        XCTAssertEqual(stored.first { $0.episodeID == ids["b1"]! }?.isAutomatic, false)
        XCTAssertEqual(stored.first { $0.episodeID == ids["b1"]! }?.showTitle, "B")
    }

    /// A list's settings or members changing, a show going or coming back,
    /// and what sync brought each run the rules again. Only episodes' own changes did, so a
    /// list put in another order kept what it no longer wanted and fetched nothing.
    func testAListOrAShowChangingRunsTheRulesAgain() async throws {
        let library = try await makeLibrary()
        let repository = library.repository
        let showA = library.a
        let showB = library.b
        let asked = await MainActor.run { () -> [String] in
            let rules = AutoDownloads.shared
            rules.attach(repository: repository) { nil }
            let center = NotificationCenter.default
            var missed: [String] = []
            @MainActor func expectRun(_ what: String, _ post: () -> Void) {
                let before = rules.runsAsked
                post()
                if rules.runsAsked == before { missed.append(what) }
            }
            expectRun("a list") { center.post(EpisodeListDidChange(listID: 1)) }
            expectRun("an unfollow") { center.post(ShowUnfollowed(showID: showB, feedURL: "https://example.com/b.xml")) }
            expectRun("a follow") { center.post(ShowFollowed(feedURL: "https://example.com/b.xml")) }
            expectRun("sync") { center.post(LibrarySyncDidApply()) }
            return missed
        }
        XCTAssertEqual(asked, [], "Each of these runs the rules")

        // And the repository says so when a list changes.
        let listID = try await repository.saveEpisodeList(
            title: "A", showID: nil, selectedShowIDs: [showA], sort: .oldestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let before = await MainActor.run { AutoDownloads.shared.runsAsked }
        try await repository.updateEpisodeListQuery(
            id: listID, sort: .newestFirst, filter: .all, downloadedOnly: false, showHidden: false,
            searchText: "", randomSeed: nil, selectedShowIDs: [showA]
        )
        var after = before
        for _ in 0 ..< 50 where after == before {
            try await Task.sleep(for: .milliseconds(10))
            after = await MainActor.run { AutoDownloads.shared.runsAsked }
        }
        XCTAssertGreaterThan(after, before, "A list's order")
    }
}
