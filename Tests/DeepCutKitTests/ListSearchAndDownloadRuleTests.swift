// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import SQLite3
import os
import XCTest

/// Rules that can break by being changed elsewhere: a side of a list with its held episodes, a download kept past an
/// unfollow, the rules waiting out an Undo, adjacent words ranked first, a minus word and
/// show names, a selection of thousands, and where a title's stretch shows.
final class ListSearchAndDownloadRuleTests: XCTestCase {
    private func episode(_ guid: String, title: String? = nil, notes: String = "", day: Double) -> ParsedEpisode {
        ParsedEpisode(
            guid: guid,
            title: title ?? guid,
            description: notes,
            audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + day * 86_400),
            duration: 600,
            artworkURL: nil
        )
    }

    private func held(_ guid: String, day: Double) -> PodcastEpisode {
        EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/c.xml", guid: guid, title: guid, showTitle: "C",
            episodeDescription: "", audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + day * 86_400), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
    }

    // MARK: Marking finished above and below, with held episodes

    /// Mark Finished Above and Below take a list's held episodes in, on whichever side of the
    /// row they stand, and a held row has sides of its own.
    func testASideOfAListTakesItsHeldEpisodes() async throws {
        let database = try PodcastDatabase(preview: ())
        let showA = try await database.upsertFeed(
            feedURL: "https://example.com/a.xml",
            feed: ParsedFeed(title: "A", author: nil, summary: nil, artworkURL: nil,
                             episodes: (1...5).map { episode("a\($0)", day: Double($0)) })
        )
        let repository = PodcastRepository(database: database)
        let ids = Dictionary(try await database.loadEpisodes(EpisodeQuerySpec()).map { ($0.guid, $0.id) }, uniquingKeysWith: { a, _ in a })
        let listID = try await repository.saveEpisodeList(
            title: "A", showID: nil, selectedShowIDs: [showA], sort: .newestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let lists = try await repository.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        _ = try await repository.addHeldEpisode(held("c1", day: 3.5), to: list)
        // Its row, under a show that isn't followed: one of the list's rows like any other.
        let c1 = try await repository.keepEpisode(held("c1", day: 3.5))
        // The list as it is now, with its member.
        let reread = try await repository.loadEpisodeLists().first { $0.id == listID }
        let spec = try XCTUnwrap(reread).querySpec

        func side(_ side: ListSide) async throws -> [String] {
            try await repository.episodes(in: spec, limit: 100, side: side) { !$0.state.isPlayed }
                .map(\.guid)
        }
        // The list reads a5, a4, c1, a3, a2, a1.
        let aboveA2 = try await side(.above(ids["a2"]!))
        XCTAssertEqual(aboveA2, ["a5", "a4", "c1", "a3"])
        let belowA4 = try await side(.below(ids["a4"]!))
        XCTAssertEqual(belowA4, ["c1", "a3", "a2", "a1"])
        let aboveHeld = try await side(.above(c1.id))
        XCTAssertEqual(aboveHeld, ["a5", "a4"])
        let belowHeld = try await side(.below(c1.id))
        XCTAssertEqual(belowHeld, ["a3", "a2", "a1"])

        // A finished one isn't counted, held or not; the cap holds.
        try await repository.setPreviewListenStates([(episode: c1, state: EpisodeListenState(
            positionSeconds: 0, isPlayed: true, playCount: 1, lastPlayedAt: nil
        ))])
        let aboveAfter = try await side(.above(ids["a2"]!))
        XCTAssertEqual(aboveAfter, ["a5", "a4", "a3"])
        let capped = try await repository.episodes(in: spec, limit: 3, side: .below(ids["a5"]!)) { _ in true }
        XCTAssertEqual(capped.map(\.guid), ["a4", "c1", "a3"], "the cap holds, the held one in its place")
    }

    // MARK: A download a list's rule wants survives an unfollow

    /// A download a list's rule still wants outlives its show's unfollow, as the download of
    /// the held episode the list keeps; one no rule wants goes, as before.
    func testUnfollowingKeepsADownloadARuleWants() async throws {
        let database = try PodcastDatabase(preview: ())
        let feedURL = "https://example.com/hb.xml"
        let show = try await database.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(title: "HB", author: nil, summary: nil, artworkURL: nil,
                             episodes: (1...3).map { episode("h\($0)", day: Double($0)) })
        )
        let repository = PodcastRepository(database: database)
        let ids = Dictionary(try await database.loadEpisodes(EpisodeQuerySpec()).map { ($0.guid, $0.id) }, uniquingKeysWith: { a, _ in a })
        // A list of what was added by hand, keeping its first one downloaded.
        let listID = try await repository.saveEpisodeList(
            title: "Keepers", showID: nil, selectedShowIDs: [], sort: .newestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        _ = try await repository.addEpisodesToList(listID: listID, episodeIDs: [ids["h3"]!])
        try await repository.setAutoDownloadAmount(1, for: .list(listID))

        let directory = try EpisodeDownloadStorage.downloadsDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var made: [URL] = []
        defer { for url in made { try? FileManager.default.removeItem(at: url) } }
        for guid in ["h3", "h1"] {
            let id = ids[guid]!
            let name = EpisodeDownloadStorage.makeFilename(episodeID: id, sourceURL: URL(string: "https://example.com/\(guid).mp3")!)
            let url = directory.appendingPathComponent(name)
            try Data("audio".utf8).write(to: url)
            made.append(url)
            try await database.saveEpisodeDownload(
                episodeID: id, originalAudioURL: "https://example.com/\(guid).mp3",
                localFilename: name, downloadedAt: .now, byteCount: 5
            )
            try await repository.markAutoDownload(episodeID: id)
        }

        try await repository.deleteShow(showID: show)

        // The list's episode is the same row, of a show that isn't followed now.
        let heldID = ids["h3"]!
        let record = try await database.episodeDownloadRecord(episodeID: heldID)
        let kept = try XCTUnwrap(record, "the list's rule still wants it")
        let keptURL = try XCTUnwrap(EpisodeDownloadStorage.localFileURL(filename: kept.localFilename))
        XCTAssertEqual(keptURL.lastPathComponent, made[0].lastPathComponent, "the same file, where it was")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: made[1].path), "no rule wants h1: it goes")
        let marks = try await database.autoDownloadMarks()
        XCTAssertTrue(marks.automatic.contains(heldID), "still the rules' to remove")
        let plan = try await repository.autoDownloadPlan()
        XCTAssertEqual(plan, AutoDownloadPlan(), "nothing to fetch again, nothing to remove")
    }

    // MARK: Automatic removals wait out a lasting Undo

    /// While a bulk Undo is offered the rules remove nothing; once it goes, they do.
    @MainActor
    func testTheRulesRemoveNothingWhileAnUndoIsOffered() {
        let rules = AutoDownloads.shared
        let before = rules.removalsHeld
        defer { rules.removalsHeld = before }
        let plan = AutoDownloadPlan(start: [], remove: [1, 2, 3])
        let offered = OSAllocatedUnfairLock(initialState: true)
        rules.removalsHeld = { offered.withLock { $0 } }
        XCTAssertEqual(rules.removals(in: plan, active: []), [])
        offered.withLock { $0 = false }
        XCTAssertEqual(rules.removals(in: plan, active: [2]), [1, 3])
    }

    // MARK: Adjacent words rank first; a minus word and show names

    private func searchLibrary() async throws -> (database: PodcastDatabase, guids: [Int64: String], kessler: Int64, history: Int64) {
        let database = try PodcastDatabase(preview: ())
        let kessler = try await database.upsertFeed(
            feedURL: "https://example.com/kessler.xml",
            feed: ParsedFeed(title: "The Nora Kessler Show", author: nil, summary: nil, artworkURL: nil, episodes: [
                episode("senator", title: "Senator John Pennock, Brendan and more", notes: "", day: 9),
                episode("comedy", title: "Comedy hour", notes: "", day: 8),
            ])
        )
        let history = try await database.upsertFeed(
            feedURL: "https://example.com/history.xml",
            feed: ParsedFeed(title: "History Hour", author: nil, summary: nil, artworkURL: nil, episodes: [
                episode("jfp", title: "The Last Days", notes: "On John F. Pennock in Durham.", day: 1),
                episode("spread", title: "John Abbot", notes: "Letters to F. Stone, and a Pennock.", day: 2),
                episode("comedy2", title: "Comedy in history", notes: "", day: 3),
            ])
        )
        try await database.indexAllEpisodesForSearch()
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        return (database, Dictionary(all.map { ($0.id, $0.guid) }, uniquingKeysWith: { a, _ in a }), kessler, history)
    }

    /// Best Match finds every episode with all the words and ranks those where they stand
    /// together first: a name read as one, before the same words spread out.
    func testWordsStandingTogetherRankFirst() async throws {
        let library = try await searchLibrary()
        let hits = try await library.database.searchByShow(text: "john f pennock", perShow: 5)
        let order = hits.flatMap { $0.episodeIDs.compactMap { library.guids[$0] } }
        XCTAssertEqual(Set(order), ["jfp", "spread"], "which episodes match is unchanged")
        XCTAssertEqual(order.first, "jfp")
        XCTAssertEqual(hits.first?.showID, library.history)

        // In a list's find too, which ranks by the same expression.
        var spec = EpisodeQuerySpec()
        spec.findText = "john f pennock"
        let found = try await library.database.loadEpisodes(spec).map(\.guid)
        XCTAssertEqual(found.first, "jfp")
        XCTAssertEqual(Set(found), ["jfp", "spread"])
    }

    /// A minus word leaves out a show whose name holds it, in Search and in a list, a list
    /// of one show included.
    func testAMinusWordLeavesOutShowsNamedWithIt() async throws {
        let library = try await searchLibrary()
        let hits = try await library.database.searchByShow(text: "comedy -kessler", perShow: 5)
        XCTAssertEqual(hits.map(\.showID), [library.history])

        var everywhere = EpisodeQuerySpec()
        everywhere.findText = "comedy -kessler"
        let found = try await library.database.loadEpisodes(everywhere).map(\.guid)
        XCTAssertEqual(found, ["comedy2"])

        // A saved list's own words, on a list of the one show: what changed for saved lists.
        var oneShow = EpisodeQuerySpec(scope: .init(showIDs: [library.kessler]), settings: .init())
        oneShow.settings.searchText = "-kessler"
        let kept = try await library.database.loadEpisodes(oneShow)
        XCTAssertEqual(kept, [])
        oneShow.settings.searchText = "-senator"
        let rest = try await library.database.loadEpisodes(oneShow).map(\.guid)
        XCTAssertEqual(rest, ["comedy"])

        // Held episodes, matched in Swift, already read it so.
        XCTAssertFalse(EpisodeSearchQuery.parse("comedy -kessler").matches(title: "Comedy hour", showTitle: "The Nora Kessler Show"))
    }

    // MARK: A selection of thousands

    /// A show's every match, however many, and the actions after a Select All in one write
    /// each: thousands of episodes, timed.
    func testASelectionOfThousandsIsReadAndWrittenAtOnce() async throws {
        let database = try PodcastDatabase(preview: ())
        let count = 4_000
        let show = try await database.upsertFeed(
            feedURL: "https://example.com/daily.xml",
            feed: ParsedFeed(title: "The Hourly", author: nil, summary: nil, artworkURL: nil,
                             episodes: (0..<count).map { episode("d\($0)", title: "The news \($0)", day: Double($0) / 10) })
        )
        try await database.indexAllEpisodesForSearch()
        let repository = PodcastRepository(database: database)

        var clock = ContinuousClock.now
        let all = try await repository.matchedEpisodes(text: "news", showID: show, limit: nil)
        XCTAssertEqual(all.count, count, "no 500 cap")
        let capped = try await repository.matchedEpisodes(text: "news", showID: show)
        XCTAssertEqual(capped.count, 500, "the default page is as it was")
        print("SELECT ALL read \(count): \(ContinuousClock.now - clock)")

        let listID = try await repository.saveEpisodeList(
            title: "News", showID: nil, selectedShowIDs: [], sort: .asAdded,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        let lists = try await repository.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == listID })
        let outside = (0..<50).map { held("c\($0)", day: Double($0)) }
        clock = .now
        let added = try await repository.addToList(list, episodeIDs: all.map(\.id), held: outside)
        let addTook = ContinuousClock.now - clock
        print("SELECT ALL add \(count + 50): \(addTook)")
        // Generous, so a slow machine doesn't fail it: sync's order keys grew a digit group
        // on every add at the end and this took 165 s.
        XCTAssertLessThan(addTook, .seconds(30))
        XCTAssertEqual(added, count + 50)
        let again = try await repository.addToList(list, episodeIDs: all.map(\.id), held: outside)
        XCTAssertEqual(again, 0, "nothing new the second time")
        // In the order picked, after each other.
        let reread = try await repository.loadEpisodeLists().first { $0.id == listID }
        let members = try await repository.loadEpisodes(try XCTUnwrap(reread).querySpec)
        XCTAssertEqual(Array(members.prefix(3)).map(\.id), Array(all.prefix(3)).map(\.id))

        clock = .now
        try await repository.setSaved(all + outside, isSaved: true)
        print("SELECT ALL save \(count + 50): \(ContinuousClock.now - clock)")
        var spec = EpisodeQuerySpec()
        spec.settings.savedOnly = true
        let saved = try await database.countEpisodes(spec)
        XCTAssertEqual(saved, count + 50, "a list of what is saved reaches every show's, followed or not")
        try await repository.setSaved(all + outside, isSaved: false)
        let after = try await database.countEpisodes(spec)
        XCTAssertEqual(after, 0)

        // Up Next holds its limit by hand, and the toast says so.
        clock = .now
        let queue = try await repository.enqueue(all, atFront: false)
        print("SELECT ALL up next \(count): \(ContinuousClock.now - clock)")
        XCTAssertEqual(queue.count, PodcastDatabase.playQueueLimit)

        // Mark All on thousands, and back, with the list and Up Next holding them.
        let handPicked = "SELECT COUNT(*) FROM play_queue WHERE from_source = 0;"
        clock = .now
        try await repository.setPlayed(episodeIDs: all.map(\.id), isPlayed: true)
        let hidden = try await database.syncRows(handPicked) { sqlite3_column_int64($0, 0) }.first
        try await repository.setPlayed(episodeIDs: all.map(\.id), isPlayed: false)
        let markTook = ContinuousClock.now - clock
        print("SELECT ALL mark finished and unplayed \(count): \(markTook)")
        // Each mark re-read the whole of Up Next: 80 s.
        XCTAssertLessThan(markTook, .seconds(30))
        XCTAssertEqual(hidden, 0, "finished entries are hidden")
        let back = try await database.syncRows(handPicked) { sqlite3_column_int64($0, 0) }.first
        XCTAssertEqual(back, Int64(PodcastDatabase.playQueueLimit), "and come back unmarked")
        // Opening the library again (its lists and Up Next read as fields).
        clock = .now
        _ = try await database.syncListProjectionMismatches()
        print("SELECT ALL projection check: \(ContinuousClock.now - clock)")
    }

    /// What adding several to Up Next says where its limit stopped them. Since sync's
    /// stage 4 every entry syncs, so nothing is said of a part that doesn't.
    func testUpNextSaysItsLimits() {
        let limit = PodcastDatabase.playQueueLimit
        XCTAssertEqual(PlayQueue.addedText(asked: 3, fitted: 3, atFront: false), "3 added to Up Next")
        XCTAssertEqual(
            PlayQueue.addedText(asked: 3_888, fitted: limit, atFront: true),
            "\(limit.formatted()) of 3,888 playing next · Up Next holds \(limit.formatted())"
        )
        XCTAssertFalse(PlayQueue.addedText(asked: 250, fitted: 250, atFront: false).contains("sync"))
    }

    // MARK: Where a title's stretch shows

    /// At the usual sizes the stretch shows wherever the title's lines cut the words; at the
    /// accessibility sizes only where none of them is on those lines.
    func testWhereATitlesStretchShows() throws {
        let query = EpisodeSearchQuery.parse("hartwell")
        let title = "Mint Shop Delirium with Simon Bellingham and Ruth F. Hartwell"
        let stretch = try XCTUnwrap(query.titleStretch(in: title))
        // The word starts about 85% of the way in.
        XCTAssertNotNil(stretch.shownText(shown: 0.5, isAccessibilitySize: false))
        XCTAssertNotNil(stretch.shownText(shown: 0.5, isAccessibilitySize: true))
        // Cut in the middle of the word: shown at the usual sizes, not at the large ones,
        // where the line shows the word's start.
        let mid = stretch.matchStartShare + 0.08
        XCTAssertNotNil(stretch.shownText(shown: mid, isAccessibilitySize: false))
        XCTAssertNil(stretch.shownText(shown: mid, isAccessibilitySize: true))
        // Whole title shown: nothing.
        XCTAssertNil(stretch.shownText(shown: 1, isAccessibilitySize: false))
    }
}
