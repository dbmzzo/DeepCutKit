// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A full backup restores the listening data and the lists even when no feed can be fetched.
final class BackupRestoreResilienceTests: XCTestCase {
    private struct Offline: Error {}
    private let alpha = "https://example.com/alpha.rss"
    private let beta = "https://example.com/beta.rss"

    private static func feed(_ title: String) -> ParsedFeed {
        ParsedFeed(title: title, author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "a", title: "A", description: "", audioURL: "https://example.com/\(title).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil),
        ])
    }

    /// A backup of two shows with Alpha's episode finished.
    private func archive() async throws -> Data {
        let source = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            Self.feed(url.absoluteString.contains("alpha") ? "Alpha" : "Beta")
        })
        _ = try await source.importShow(from: alpha)
        _ = try await source.importShow(from: beta)
        let id = try await source.database.episodeID(feedURL: alpha, episodeGUID: "a")
        try await source.setPlayed(episodeID: try XCTUnwrap(id), isPlayed: true)
        return try await source.exportCompleteLibraryArchive()
    }

    private func isFinished(_ repository: PodcastRepository) async throws -> Bool? {
        let id = try await repository.database.episodeID(feedURL: alpha, episodeGUID: "a")
        guard let id else { return nil }
        return try await repository.database.listenState(forEpisodeID: id)?.isPlayed
    }

    func testShowsAlreadyHereAreRestoredToWithoutAFetch() async throws {
        let archive = try await archive()
        let live = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in Self.feed("Alpha") })
        _ = try await live.importShow(from: alpha)
        _ = try await live.importShow(from: beta)
        let offline = PodcastRepository(database: live.database, feedLoader: { _, _ in throw Offline() })

        let result = try await offline.importCompleteLibraryArchive(archive)

        XCTAssertEqual(result.opml.alreadyPresentCount, 2)
        XCTAssertTrue(result.opml.failedFeeds.isEmpty)
        let finished = try await isFinished(offline)
        XCTAssertEqual(finished, true, "the listening data is restored")
    }

    func testAShowThatCantBeFetchedIsReportedAndTheRestIsRestored() async throws {
        let archive = try await archive()
        let live = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in Self.feed("Alpha") })
        _ = try await live.importShow(from: alpha)
        let offline = PodcastRepository(database: live.database, feedLoader: { _, _ in throw Offline() })

        let result = try await offline.importCompleteLibraryArchive(archive)

        XCTAssertEqual(result.opml.failedFeeds.map(\.url), [beta])
        XCTAssertTrue(result.summary.contains(beta) || result.summary.contains("Beta") || result.summary.contains("couldn"))
        let finished = try await isFinished(offline)
        XCTAssertEqual(finished, true)
    }

    func testAPlainOPMLImportOfNothingStillFails() async throws {
        let offline = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in throw Offline() })
        let opml = Data("""
        <opml version="1.0"><body><outline type="rss" text="Beta" xmlUrl="\(beta)"/></body></opml>
        """.utf8)
        do {
            _ = try await offline.importShows(fromOPMLData: opml)
            XCTFail("an import that brought nothing should throw")
        } catch PodcastRepositoryError.opmlImportFailed {}
    }
}
