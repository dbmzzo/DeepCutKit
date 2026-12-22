// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ArchiveFeedTextTests: XCTestCase {
    private let base = URL(string: "http://10.0.0.5:8089/secret")!

    func testAnAddressEncodesEveryPartOfAPath() {
        XCTAssertEqual(
            ArchiveFeed.address(of: "Tim & Jenny — Live/2024-01-02 What? 100% #1.mp3", servedAt: base),
            "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny%20%E2%80%94%20Live/2024-01-02%20What%3F%20100%25%20%231.mp3"
        )
        // The slashes at an address's end are not doubled.
        XCTAssertEqual(ArchiveFeed.address(of: "feeds.opml", servedAt: URL(string: "https://example.com/a/")!), "https://example.com/a/feeds.opml")
    }

    func testAFeedReadsBackAsWhatWentIn() throws {
        let channel = ArchiveFeed.Channel(
            title: ArchiveFeed.title(ofShow: "Tim & Jenny <Live>"), author: "A & B", description: "About ]]> it",
            website: "https://example.com/?a=1&b=2", coverPath: "Tim & Jenny/cover.png", feedPath: "Tim & Jenny/feed.xml"
        )
        let items = [
            ArchiveFeed.Item(
                guid: "g&1", title: "One <b> & \"two\"", published: Date(timeIntervalSince1970: 1_700_000_000), duration: 601.4,
                notes: "<p>Notes & more ]]> here</p>", link: "https://example.com/1?x=1&y=2", season: 2, episode: 5, kind: "bonus",
                people: [FeedPerson(name: "Al & Co", role: "guest", linkURL: "https://example.com/al")],
                path: "Tim & Jenny/2023-11-14 One.mp3", bytes: 4096,
                chaptersPath: "Tim & Jenny/2023-11-14 One.chapters.json", transcriptPath: "Tim & Jenny/2023-11-14 One.transcript.vtt"
            ),
            ArchiveFeed.Item(guid: "g2", title: "Undated", path: "Tim & Jenny/Undated.m4a", bytes: 7),
        ]
        let text = ArchiveFeed.xml(channel: channel, items: items, servedAt: base)
        // Its own show: nothing names the publisher's.
        XCTAssertFalse(text.contains("podcast:guid"))
        XCTAssertFalse(text.contains("new-feed-url"))
        XCTAssertTrue(text.contains("<itunes:block>yes</itunes:block>"))

        let feed = try RSSFeedParser.parse(data: Data(text.utf8), sourceURL: URL(string: "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/feed.xml")!)
        XCTAssertEqual(feed.title, "Tim & Jenny <Live> (Archive)")
        XCTAssertEqual(feed.author, "A & B")
        XCTAssertEqual(feed.summary, "About ]]> it")
        XCTAssertEqual(feed.websiteURL, "https://example.com/?a=1&b=2")
        XCTAssertEqual(feed.artworkURL, "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/cover.png")
        XCTAssertNil(feed.podcastGUID)
        XCTAssertEqual(feed.episodes.count, 2)
        let one = try XCTUnwrap(feed.episodes.first { $0.guid == "g&1" })
        XCTAssertEqual(one.title, "One <b> & \"two\"")
        XCTAssertEqual(one.publishedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(one.duration, 601)
        XCTAssertEqual(one.description, "<p>Notes & more ]]> here</p>")
        XCTAssertEqual(one.linkURL, "https://example.com/1?x=1&y=2")
        XCTAssertEqual(one.audioURL, "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/2023-11-14%20One.mp3")
        XCTAssertEqual(one.audioByteCount, 4096)
        XCTAssertEqual(one.chaptersURL, "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/2023-11-14%20One.chapters.json")
        XCTAssertEqual(one.transcript?.url, "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/2023-11-14%20One.transcript.vtt")
        XCTAssertEqual(one.numbering.season, 2)
        XCTAssertEqual(one.numbering.episode, 5)
        XCTAssertEqual(one.numbering.kind, .bonus)
        XCTAssertEqual(one.extras.people.first?.name, "Al & Co")
        XCTAssertEqual(one.extras.people.first?.role, "guest")
        XCTAssertEqual(feed.episodes.first { $0.guid == "g2" }?.audioURL, "http://10.0.0.5:8089/secret/Tim%20%26%20Jenny/Undated.m4a")
    }

    func testTheAddressAnArchiveIsServedAtIsRead() throws {
        let config = try ArchiveConfig.parse("feeds_at: http://100.64.0.9:8089/long-secret/\nshows:\n  - https://example.com/feed\n")
        XCTAssertEqual(config.feedsAt?.absoluteString, "http://100.64.0.9:8089/long-secret")
        XCTAssertNil(try ArchiveConfig.parse("shows:\n  - https://example.com/feed\n").feedsAt)
        for bad in ["ftp://example.com/a", "example.com/a", "http://", "https://example.com/a?b=c"] {
            XCTAssertThrowsError(try ArchiveConfig.parse("feeds_at: \(bad)\nshows:\n  - https://example.com/feed\n"), bad) { error in
                XCTAssertEqual((error as? ArchiveConfigError)?.line, 1)
            }
        }
    }
}

#if os(macOS)
final class ArchiveFeedTests: XCTestCase {
    private var folder: URL!
    private var root: URL!
    private let fixture = ArchiveFixture()
    private let base = URL(string: "http://10.0.0.5:8089/secret")!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "deepcut-archive-feed-\(UUID().uuidString)")
        root = folder.appending(path: "Archive")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func feed(at path: String) throws -> ParsedFeed {
        try RSSFeedParser.parse(data: Data(contentsOf: root.appending(path: path)), sourceURL: URL(string: "http://10.0.0.5:8089/secret/feed.xml")!)
    }

    func testAShowsFeedListsWhatIsKeptOfIt() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let repository = PodcastRepository(database: try PodcastDatabase(at: folder.appending(path: "Library.sqlite")))
        let show = try await repository.importShow(from: server.address + "/feed.xml")
        let episodes = try await repository.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [show.id])))
            .sorted { $0.publishedAt < $1.publishedAt }

        // Nothing kept, no feed.
        let none = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(none, ArchiveFeedsWritten())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "feeds.opml").path))

        _ = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
        let first = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(first.feeds.map(\.address), ["http://10.0.0.5:8089/secret/Kept%20A%20Show/feed.xml"])
        XCTAssertEqual(first.feeds.first?.title, "Kept: A Show? (Archive)")
        XCTAssertEqual(first.feeds.first?.episodeCount, 1)
        XCTAssertEqual(first.feeds.first?.isChanged, true)
        XCTAssertEqual(first.indexAddress, "http://10.0.0.5:8089/secret/feeds.opml")
        // What a host prints: the paths after the served address, which ends in a secret.
        XCTAssertEqual(first.feeds.map(\.servedPath), ["Kept%20A%20Show/feed.xml"])
        XCTAssertEqual(first.indexPath, "feeds.opml")

        var read = try feed(at: "Kept A Show/feed.xml")
        XCTAssertEqual(read.title, "Kept: A Show? (Archive)")
        XCTAssertEqual(read.websiteURL, "https://example.com/kept")
        XCTAssertEqual(read.artworkURL, "http://10.0.0.5:8089/secret/Kept%20A%20Show/cover.png")
        XCTAssertEqual(read.episodes.map(\.guid), ["kept-1"])
        let one = try XCTUnwrap(read.episodes.first)
        XCTAssertEqual(one.title, "One / Two: Start")
        XCTAssertEqual(one.description, "Notes of one")
        XCTAssertEqual(one.linkURL, "https://example.com/kept/1")
        XCTAssertEqual(one.publishedAt, episodes[0].publishedAt)
        XCTAssertEqual(one.audioURL, "http://10.0.0.5:8089/secret/Kept%20A%20Show/2023-11-13%20One%20Two%20Start.mp3")
        // The size of the file kept, not the feed's word for it.
        XCTAssertEqual(one.audioByteCount, 4096)
        XCTAssertEqual(one.chaptersURL, "http://10.0.0.5:8089/secret/Kept%20A%20Show/2023-11-13%20One%20Two%20Start.chapters.json")
        XCTAssertEqual(one.transcript?.url, "http://10.0.0.5:8089/secret/Kept%20A%20Show/2023-11-13%20One%20Two%20Start.transcript.vtt")

        // Written again with nothing new, the file is left as it is.
        let file = root.appending(path: "Kept A Show/feed.xml")
        let past = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
        let again = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(again.feeds.first?.isChanged, false)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, past)

        // The publisher takes the first episode down: it is still in the archive's feed,
        // beside the one kept since, newest first.
        fixture.dropsFirst = true
        let asked = fixture.hits("/feed.xml")
        try await repository.refreshShows(showIDs: [show.id])
        XCTAssertEqual(fixture.hits("/feed.xml"), asked + 1)
        _ = try await repository.archiveEpisode(episodeID: episodes[1].id, in: root)
        let later = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(later.feeds.first?.isChanged, true)
        read = try feed(at: "Kept A Show/feed.xml")
        XCTAssertEqual(read.episodes.map(\.guid), ["kept-2", "kept-1"])
        XCTAssertEqual(read.episodes.first?.duration, 600)
        XCTAssertNil(read.episodes.first?.chaptersURL)

        // An episode whose file has gone from the archive is no longer listed.
        try FileManager.default.removeItem(at: root.appending(path: "Kept A Show/2023-11-14 Second.m4a"))
        _ = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(try feed(at: "Kept A Show/feed.xml").episodes.map(\.guid), ["kept-1"])

        // The list of every feed.
        let index = try String(contentsOf: root.appending(path: "feeds.opml"), encoding: .utf8)
        XCTAssertTrue(index.contains(#"xmlUrl="http://10.0.0.5:8089/secret/Kept%20A%20Show/feed.xml""#))
        XCTAssertTrue(index.contains(#"text="Kept: A Show? (Archive)""#))
    }

    /// A show titled "feeds.opml" took the index's place: its folder stood where the list
    /// of feeds is written, and writing the feeds failed every time after.
    func testAShowTitledAsTheIndexDoesntTakeItsPlace() async throws {
        let fixture = fixture
        fixture.title = "feeds.opml"
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let repository = PodcastRepository(database: try PodcastDatabase(at: folder.appending(path: "Library.sqlite")))
        // Its own address: the loader may hold another test's feed under /feed.xml at this port.
        let show = try await repository.importShow(from: server.address + "/changed-feed.xml")
        XCTAssertEqual(show.title, "feeds.opml")
        let episodes = try await repository.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [show.id])))
        _ = try await repository.archiveEpisode(episodeID: try XCTUnwrap(episodes.first).id, in: root)

        let written = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
        XCTAssertEqual(written.feeds.count, 1)
        XCTAssertEqual(written.indexPath, "feeds.opml")
        var isFolder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "feeds.opml").path, isDirectory: &isFolder))
        XCTAssertFalse(isFolder.boolValue)
        XCTAssertTrue(try String(contentsOf: root.appending(path: "feeds.opml"), encoding: .utf8).contains("feeds.opml (Archive)"))
        // Written again, as each check does, it still goes.
        _ = try await repository.writeArchiveFeeds(showIDs: [show.id], in: root, servedAt: base)
    }
}
#endif
