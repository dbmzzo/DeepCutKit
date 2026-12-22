// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// What the search index's backlog and a listening backup's import cost to look up: the
/// backlog through an index rather than a scan of every episode, and a backup's episodes in
/// one pass rather than a few statements a row.
final class LibraryLookupCostTests: XCTestCase {
    private let feedURL = "https://example.com/lookups.rss"

    private func makeLibrary() async throws -> (database: PodcastDatabase, showID: Int64) {
        let database = try PodcastDatabase(preview: ())
        let showID = try await database.upsertFeed(
            feedURL: feedURL,
            feed: ParsedFeed(
                title: "Lookups",
                author: nil,
                summary: nil,
                artworkURL: nil,
                episodes: (1...3).map { day in
                    ParsedEpisode(
                        guid: "ep\(day)",
                        title: "Episode \(day)",
                        description: "",
                        audioURL: "https://example.com/ep\(day).mp3",
                        publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
                        duration: day == 3 ? nil : 600,
                        artworkURL: nil
                    )
                }
            )
        )
        return (database, showID)
    }

    // MARK: - The search index's backlog

    /// Before, the backlog's `? IS NULL OR …` clauses and an unindexed version column made every
    /// pass, the launch's over a library already current included, a scan of `episodes`.
    func testTheSearchIndexBacklogIsReadThroughAnIndex() async throws {
        let (database, _) = try await makeLibrary()

        let library = try await database.queryPlan(PodcastDatabase.searchIndexBacklogSQL(byShow: false, byEpisode: false))
        XCTAssertTrue(library.contains { $0.contains(PodcastDatabase.searchBacklogIndexName) }, library.joined(separator: "\n"))
        XCTAssertFalse(library.contains { $0 == "SCAN e" }, library.joined(separator: "\n"))
        XCTAssertFalse(library.contains { $0.contains("TEMP B-TREE") }, library.joined(separator: "\n"))

        let oneEpisode = try await database.queryPlan(PodcastDatabase.searchIndexBacklogSQL(byShow: false, byEpisode: true))
        XCTAssertTrue(oneEpisode.contains { $0.contains("SEARCH e USING INTEGER PRIMARY KEY") }, oneEpisode.joined(separator: "\n"))

        let oneShow = try await database.queryPlan(PodcastDatabase.searchIndexBacklogSQL(byShow: true, byEpisode: false))
        XCTAssertFalse(oneShow.contains { $0 == "SCAN e" }, oneShow.joined(separator: "\n"))
    }

    /// An index an earlier version of the search index left is dropped, as its condition would
    /// hold every episode once the version went up.
    func testAnEarlierBacklogIndexIsDropped() async throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("backlog-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: library) }
        _ = try PodcastDatabase(at: library)
        do {
            let database = try PodcastDatabase(at: library)
            try await database.execute("CREATE INDEX idx_episodes_search_backlog_v1 ON episodes(id) WHERE search_index_version < 1;")
        }
        let reopened = try PodcastDatabase(at: library)
        let names = try await reopened.indexNames(startingWith: "idx_episodes_search_backlog_v")
        XCTAssertEqual(names, [PodcastDatabase.searchBacklogIndexName])
    }

    /// The narrowing still narrows: a show's backlog is that show's, an episode's that episode.
    func testTheSearchIndexBacklogStillNarrows() async throws {
        let (database, showID) = try await makeLibrary()
        let other = try await database.upsertFeed(
            feedURL: "https://example.com/other.rss",
            feed: ParsedFeed(title: "Other", author: nil, summary: nil, artworkURL: nil, episodes: [
                ParsedEpisode(guid: "o1", title: "Other One", description: "", audioURL: "https://example.com/o1.mp3",
                              publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 60, artworkURL: nil)
            ])
        )
        XCTAssertNotEqual(showID, other)
        // A save indexes what it brought; put everything back in the backlog.
        try await database.execute("UPDATE episodes SET search_index_version = 0;")

        let all = try await database.episodesNeedingSearchIndex(limit: 50)
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(all.map(\.id), all.map(\.id).sorted())

        let show = try await database.episodesNeedingSearchIndex(showID: showID, limit: 50)
        XCTAssertEqual(Set(show.map(\.title)), ["Episode 1", "Episode 2", "Episode 3"])

        let first = try XCTUnwrap(show.first)
        let one = try await database.episodesNeedingSearchIndex(showID: showID, episodeID: first.id, limit: 50)
        XCTAssertEqual(one.map(\.id), [first.id])
        let elsewhere = try await database.episodesNeedingSearchIndex(showID: other, episodeID: first.id, limit: 50)
        XCTAssertTrue(elsewhere.isEmpty)

        let two = try await database.episodesNeedingSearchIndex(limit: 2)
        XCTAssertEqual(two.count, 2)

        try await database.indexAllEpisodesForSearch()
        let none = try await database.episodesNeedingSearchIndex(limit: 50)
        XCTAssertTrue(none.isEmpty)
    }

    // MARK: - A listening backup's episodes

    /// Found as `episodeID(feedURL:episodeGUID:)` finds them, feed spellings included, with
    /// their lengths; what isn't here is absent.
    func testABackupsEpisodesAreFoundInOnePass() async throws {
        let (database, _) = try await makeLibrary()
        let first = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep1")
        let second = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep2")
        let third = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep3")
        let otherSpelling = "http://example.com/lookups.rss/"
        let secondByOtherSpelling = try await database.episodeID(feedURL: otherSpelling, episodeGUID: "ep2")
        XCTAssertNotNil(second)
        XCTAssertEqual(secondByOtherSpelling, second)

        let matches = try await database.backupEpisodeMatches(for: [
            (feedURL: feedURL, guid: "ep1"),
            (feedURL: feedURL, guid: "ep1"),
            (feedURL: otherSpelling, guid: "ep2"),
            (feedURL: feedURL, guid: "ep3"),
            (feedURL: feedURL, guid: "missing"),
            (feedURL: "https://example.com/nowhere.rss", guid: "ep1")
        ])

        XCTAssertEqual(matches[feedURL]?["ep1"], PodcastDatabase.BackupEpisodeMatch(id: try XCTUnwrap(first), duration: 600))
        XCTAssertEqual(matches[otherSpelling]?["ep2"]?.id, second)
        XCTAssertEqual(matches[feedURL]?["ep3"]?.id, third)
        XCTAssertNil(matches[feedURL]?["ep3"]?.duration)
        XCTAssertNil(matches[feedURL]?["missing"])
        XCTAssertNil(matches["https://example.com/nowhere.rss"])
    }

    /// The import through it: states, sessions, saved and hidden episodes each land on the
    /// episode their feed and GUID name, under another spelling of the feed too, and what the
    /// library doesn't have is skipped.
    func testAListeningBackupImportsThroughTheOnePassLookup() async throws {
        let (database, _) = try await makeLibrary()
        let repository = PodcastRepository(database: database)
        let otherSpelling = "  http://example.com/lookups.rss/ "
        let found1 = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep1")
        let found2 = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep2")
        let found3 = try await database.episodeID(feedURL: feedURL, episodeGUID: "ep3")
        let ep1 = try XCTUnwrap(found1)
        let ep2 = try XCTUnwrap(found2)
        let ep3 = try XCTUnwrap(found3)
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        let envelope = ListeningDataBackup.Envelope(
            format: ListeningDataBackup.formatIdentifier,
            version: ListeningDataBackup.formatVersion,
            exportedAt: now,
            episodeStates: [
                .init(feedURL: otherSpelling, episodeGUID: "ep1", positionSeconds: 120, isPlayed: false, playCount: 0, lastPlayedAt: now),
                .init(feedURL: feedURL, episodeGUID: "ep2", positionSeconds: 900, isPlayed: false, playCount: 0, lastPlayedAt: now),
                .init(feedURL: feedURL, episodeGUID: "gone", positionSeconds: 10, isPlayed: false, playCount: 0, lastPlayedAt: now),
                .init(feedURL: " ", episodeGUID: "ep1", positionSeconds: 10, isPlayed: false, playCount: 0, lastPlayedAt: now)
            ],
            sessions: [
                .init(feedURL: otherSpelling, episodeGUID: "ep1", startedAt: now, endedAt: now.addingTimeInterval(60),
                      listenedSeconds: 60, wasCompletion: false, forwardSkipCount: 0, backwardSkipCount: 0),
                .init(feedURL: "https://example.com/nowhere.rss", episodeGUID: "ep1", startedAt: now,
                      endedAt: now.addingTimeInterval(60), listenedSeconds: 60, wasCompletion: false,
                      forwardSkipCount: 0, backwardSkipCount: 0)
            ],
            savedEpisodes: [.init(feedURL: otherSpelling, episodeGUID: "ep3")],
            hiddenEpisodes: [.init(feedURL: feedURL, episodeGUID: "ep2"), .init(feedURL: feedURL, episodeGUID: "gone")]
        )
        let data = try ListeningDataBackup.makeJSONEncoder().encode(envelope)

        let result = try await repository.importListeningData(fromJSONData: data)

        XCTAssertEqual(result.appliedEpisodeStates, 2)
        XCTAssertEqual(result.skippedEpisodeStates, 2)
        XCTAssertEqual(result.importedSessions, 1)
        XCTAssertEqual(result.skippedSessions, 1)
        let first = try await database.listenState(forEpisodeID: ep1)
        XCTAssertEqual(first?.positionSeconds ?? -1, 120, accuracy: 0.001)
        // Past the end of a 600-second episode: the start, read by the length found in the pass.
        let second = try await database.listenState(forEpisodeID: ep2)
        XCTAssertEqual(second?.positionSeconds ?? -1, 0, accuracy: 0.001)
        let saved = try await database.loadEpisode(episodeID: ep3)
        let hidden = try await database.loadEpisode(episodeID: ep2)
        XCTAssertEqual(saved?.isSaved, true)
        XCTAssertEqual(hidden?.isHidden, true)
    }

    /// A backup's members are found by GUID: an index answers it, not a scan of every episode.
    func testEpisodesAreFoundByGUIDThroughAnIndex() async throws {
        let database = try PodcastDatabase(preview: ())
        let plan = try await database.queryPlan("SELECT id, show_id, guid FROM episodes WHERE guid IN (?, ?);")
        XCTAssertTrue(plan.contains { $0.contains("USING INDEX idx_episodes_guid") || $0.contains("USING COVERING INDEX idx_episodes_guid") }, "\(plan)")
    }
}

private extension PodcastDatabase {
    /// `EXPLAIN QUERY PLAN`'s detail lines for a statement, its parameters left unbound.
    func indexNames(startingWith prefix: String) throws -> [String] {
        var statement: OpaquePointer?
        try prepare(sql: "SELECT name FROM sqlite_master WHERE type = 'index' ORDER BY name;", into: &statement)
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let name = string(from: statement, column: 0)
            if name.hasPrefix(prefix) { names.append(name) }
        }
        return names
    }

    func queryPlan(_ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        try prepare(sql: "EXPLAIN QUERY PLAN " + sql, into: &statement)
        defer { sqlite3_finalize(statement) }
        var lines: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            lines.append(string(from: statement, column: 3))
        }
        return lines
    }
}
