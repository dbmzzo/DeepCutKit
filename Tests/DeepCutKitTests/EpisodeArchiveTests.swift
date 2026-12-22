// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A served show for the archive's tests: a feed of two episodes, the first with chapters and
/// a transcript, and each file it links to. `hits` counts what was asked for, by path.
final class ArchiveFixture: @unchecked Sendable {
    static let audio = Data((0 ..< 4096).map { UInt8($0 % 251) })
    /// Three megabytes, for a fetch that is timed.
    static let large = Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) })
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    /// Paths answered 404.
    var missing: Set<String> = []
    /// The feed without its first episode, as when a publisher takes one down.
    var dropsFirst = false
    /// The show's title in the feed.
    var title = "Kept: A Show?"
    /// The first episode's audio, by its path, and what is served there.
    var firstEnclosure = "one.mp3"
    var firstBody = ArchiveFixture.audio

    func hits(_ path: String) -> Int { lock.withLock { counts[path] ?? 0 } }

    func answer(_ path: String, _ headers: [String: String]) -> (status: Int, headers: [String: String], body: Data) {
        let isMissing = lock.withLock {
            counts[path, default: 0] += 1
            return missing.contains(path)
        }
        if isMissing { return (404, [:], Data()) }
        let (dropsFirst, title, firstEnclosure, firstBody) = lock.withLock {
            (self.dropsFirst, self.title, self.firstEnclosure, self.firstBody)
        }
        let host = headers.first { $0.key.caseInsensitiveCompare("Host") == .orderedSame }?.value ?? ""
        let base = "http://\(host)"
        if path == "/" + firstEnclosure, firstEnclosure != "one.mp3" {
            return (200, ["Content-Type": "application/json"], firstBody)
        }
        switch path {
        // A second address for the same feed, for a test that changes it: the feed loader
        // keeps what it read by address, and a port is used again from run to run.
        case "/feed.xml", "/changed-feed.xml":
            let first = """
            <item><guid>kept-1</guid><title>One / Two: Start</title><pubDate>Mon, 13 Nov 2023 10:00:00 GMT</pubDate>
            <description>Notes of one</description><link>https://example.com/kept/1</link>
            <enclosure url="\(base)/\(firstEnclosure)" type="audio/mpeg" length="4096000"/>
            <podcast:chapters url="\(base)/one.chapters.json" type="application/json+chapters"/>
            <podcast:transcript url="\(base)/one.vtt" type="text/vtt"/></item>
            """
            let feed = """
            <?xml version="1.0"?><rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
            <channel><title>\(title)</title><link>https://example.com/kept</link>
            <itunes:image href="\(base)/cover.png"/>
            \(dropsFirst ? "" : first)
            <item><guid>kept-2</guid><title>Second</title><pubDate>Tue, 14 Nov 2023 10:00:00 GMT</pubDate>
            <itunes:duration>600</itunes:duration>
            <enclosure url="\(base)/two.m4a" type="audio/mp4" length="1"/></item>
            </channel></rss>
            """
            return (200, ["Content-Type": "application/rss+xml", "Cache-Control": "no-store"], Data(feed.utf8))
        case "/one.mp3":
            return (200, ["Content-Type": "audio/mpeg"], firstBody)
        case "/two.m4a":
            return (200, ["Content-Type": "audio/mpeg"], Self.audio)
        case "/one.chapters.json":
            return (200, [:], Data(#"{"version":"1.2.0","chapters":[{"startTime":0,"title":"Start"}]}"#.utf8))
        case "/one.vtt":
            return (200, [:], Data("WEBVTT\n\n00:00.000 --> 00:02.000\nHello there\n".utf8))
        case "/slow.mp3":
            return (200, [:], ArchiveFixture.large)
        case "/cover.png":
            return (200, [:], Data([0x89, 0x50, 0x4E, 0x47]))
        case "/away.mp3":
            return (302, ["Location": "ftp://example.com/away.mp3"], Data())
        default:
            return (404, [:], Data())
        }
    }
}

#if os(macOS)
final class EpisodeArchiveTests: XCTestCase {
    private var folder: URL!
    private var root: URL!
    private let fixture = ArchiveFixture()

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "deepcut-archive-\(UUID().uuidString)")
        root = folder.appending(path: "Archive")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func followed(_ server: LocalHTTPServer) async throws -> (PodcastRepository, [PodcastEpisode]) {
        let root = root!
        let repository = PodcastRepository(
            database: try PodcastDatabase(at: folder.appending(path: "Library.sqlite")),
            feedFetcher: PodcastRepository.networkFeedFetcher { url, body, feed in
                try? EpisodeArchive.keepFeed(body, title: feed.title, feedURL: url.absoluteString, in: root)
            }
        )
        let show = try await repository.importShow(from: server.address + "/feed.xml")
        let episodes = try await repository.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [show.id])))
        return (repository, episodes.sorted { $0.publishedAt < $1.publishedAt })
    }

    func testAnEpisodeIsKeptWithWhatTheFeedSaysAndFetchedOnce() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let (repository, episodes) = try await followed(server)
        let show = root.appending(path: "Kept A Show")

        // The feed as fetched, kept by the follow.
        let feeds = names(in: show.appending(path: "feed"))
        XCTAssertEqual(feeds.count, 1)
        XCTAssertTrue(try String(contentsOf: show.appending(path: "feed").appending(path: feeds[0]), encoding: .utf8).contains("<guid>kept-1</guid>"))

        let kept = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertTrue(kept.isNew)
        XCTAssertEqual(kept.path, "Kept A Show/2023-11-13 One Two Start.mp3")
        XCTAssertEqual(kept.byteCount, 4096)
        XCTAssertEqual(kept.sha256, FeedFreshness.hash(of: ArchiveFixture.audio))
        XCTAssertEqual(try Data(contentsOf: root.appending(path: kept.path)), ArchiveFixture.audio)
        XCTAssertEqual(names(in: show), [
            "2023-11-13 One Two Start.chapters.json", "2023-11-13 One Two Start.json", "2023-11-13 One Two Start.mp3",
            "2023-11-13 One Two Start.transcript.vtt", "cover.png", "feed", "show.json",
        ])

        let record = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: show.appending(path: "2023-11-13 One Two Start.json"))
        ) as? [String: Any])
        XCTAssertEqual(record["guid"] as? String, "kept-1")
        XCTAssertEqual(record["title"] as? String, "One / Two: Start")
        XCTAssertEqual(record["show"] as? String, "Kept: A Show?")
        XCTAssertEqual(record["notes"] as? String, "Notes of one")
        XCTAssertEqual(record["link"] as? String, "https://example.com/kept/1")
        XCTAssertEqual(record["published"] as? String, "2023-11-13T10:00:00Z")
        XCTAssertEqual(record["enclosure"] as? String, server.address + "/one.mp3")
        XCTAssertEqual(record["file"] as? String, "2023-11-13 One Two Start.mp3")
        XCTAssertEqual(record["chapters"] as? String, "2023-11-13 One Two Start.chapters.json")
        XCTAssertEqual(record["transcript"] as? String, "2023-11-13 One Two Start.transcript.vtt")
        // The transcript is the library's too, for its search.
        let said = try await repository.database.storedTranscripts(episodeIDs: [episodes[0].id])
        XCTAssertEqual(said[episodes[0].id]?.first?.cues.first?.text, "Hello there")
        XCTAssertEqual(record["bytes"] as? Int, 4096)
        XCTAssertEqual(record["sha256"] as? String, kept.sha256)
        XCTAssertNotNil(record["fetchedAt"] as? String)
        let showRecord = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: show.appending(path: "show.json"))) as? [String: Any])
        XCTAssertEqual(showRecord["feed"] as? String, server.address + "/feed.xml")
        XCTAssertEqual(showRecord["website"] as? String, "https://example.com/kept")

        // Asked again, nothing is fetched: the first copy is the record.
        let again = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertFalse(again.isNew)
        XCTAssertEqual(again.sha256, kept.sha256)
        XCTAssertEqual(fixture.hits("/one.mp3"), 1)

        // An episode with neither chapters nor a transcript has its audio and its record.
        let second = try await repository.archiveEpisode(episodeID: episodes[1].id, in: root)
        XCTAssertEqual(second.path, "Kept A Show/2023-11-14 Second.m4a")
        XCTAssertFalse(names(in: show).contains { $0.hasPrefix("2023-11-14") && $0.contains("transcript") })

        // An archive is not a download: the player's record is untouched.
        let after = try await repository.loadEpisode(episodeID: episodes[0].id)
        XCTAssertNil(after?.download)
    }

    func testWhatAnArchiveWouldTakeIsWorkedOutWithNothingFetched() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let (repository, episodes) = try await followed(server)
        let ids = episodes.map(\.id)

        // The first by its feed's size; the second's "1" is no size, so by its ten minutes.
        var estimate = try await repository.archiveEstimate(episodeIDs: ids, in: root)
        XCTAssertEqual(estimate.sizes[ids[0]], .stated(4_096_000))
        XCTAssertEqual(estimate.sizes[ids[1]], .fromLength(9_600_000))
        XCTAssertEqual(estimate.bytes, 13_696_000)
        XCTAssertEqual([estimate.statedCount, estimate.fromLengthCount, estimate.unknownCount, estimate.keptCount], [1, 1, 0, 0])
        XCTAssertEqual(fixture.hits("/one.mp3"), 0)
        XCTAssertEqual(fixture.hits("/two.m4a"), 0)

        // One kept is no longer to fetch, and counts for what it is on disk.
        _ = try await repository.archiveEpisode(episodeID: ids[0], in: root)
        estimate = try await repository.archiveEstimate(episodeIDs: ids, in: root)
        XCTAssertNil(estimate.sizes[ids[0]])
        XCTAssertEqual(estimate.keptCount, 1)
        XCTAssertEqual(estimate.keptBytes, 4096)
        XCTAssertEqual(estimate.bytes, 9_600_000)

        // Neither a size nor a length: unknown, and nothing in the sum.
        XCTAssertEqual(ArchiveEstimate.size(of: (bytes: 0, seconds: nil)), .unknown)
        XCTAssertEqual(ArchiveEstimate.size(of: nil), .unknown)
    }

    func testAFetchKeepsToASpeedGiven() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let file = root.appending(path: "slow.mp3")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // Three megabytes at one a second: three seconds, and every byte as served.
        let began = Date()
        let fetched = try await EpisodeFileDownload.fetch(
            try XCTUnwrap(URL(string: server.address + "/slow.mp3")), to: file, bytesPerSecond: 1_000_000
        )
        XCTAssertGreaterThan(Date().timeIntervalSince(began), 2.8)
        XCTAssertEqual(fetched.byteCount, 3_000_000)
        XCTAssertEqual(fetched.sha256, FeedFreshness.hash(of: ArchiveFixture.large))
        XCTAssertEqual(try Data(contentsOf: file), ArchiveFixture.large)

        // With no cap it is there at once.
        let again = Date()
        _ = try await EpisodeFileDownload.fetch(try XCTUnwrap(URL(string: server.address + "/slow.mp3")), to: file)
        XCTAssertLessThan(Date().timeIntervalSince(again), 1.5)
    }

    func testAFetchThatFailsLeavesNothingBehind() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let (repository, episodes) = try await followed(server)
        fixture.missing = ["/one.mp3"]
        do {
            _ = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
            XCTFail("Kept")
        } catch let error as EpisodeFileDownloadError {
            XCTAssertEqual(error, .http(404))
        }
        let left = names(in: root.appending(path: "Kept A Show"))
        XCTAssertFalse(left.contains { $0.hasPrefix("2023-11-13") }, "\(left)")
        let recorded = try await repository.archivedEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertNil(recorded)

        // Served again, it is fetched.
        fixture.missing = []
        let kept = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertTrue(kept.isNew)
    }

    func testAFilePastTheLimitIsGivenUp() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let destination = folder.appending(path: "big.mp3")
        do {
            _ = try await EpisodeFileDownload.fetch(URL(string: server.address + "/one.mp3")!, to: destination, limit: 1000)
            XCTFail("Fetched")
        } catch let error as EpisodeFileDownloadError {
            XCTAssertEqual(error, .tooLarge)
        }
        XCTAssertEqual(names(in: folder).filter { $0.hasPrefix("big") }, [])
    }

    func testARedirectOutOfTheWebIsRefused() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let destination = folder.appending(path: "away.mp3")
        do {
            _ = try await EpisodeFileDownload.fetch(URL(string: server.address + "/away.mp3")!, to: destination)
            XCTFail("Fetched")
        } catch {}
        XCTAssertEqual(names(in: folder).filter { $0.hasPrefix("away") }, [])
    }

    /// A server that sends a byte now and then never falls silent, so the minute's silence
    /// never ends it: a fetch under the floor's speed for a window is given up, and leaves
    /// nothing behind.
    func testAFetchThatTricklesIsGivenUp() async throws {
        let fixture = fixture
        let server = try LocalHTTPServer(trickle: { $0 == "/one.mp3" ? (1, 0.05) : nil }) { _, path, headers, _ in
            fixture.answer(path, headers)
        }
        let destination = folder.appending(path: "drip.mp3")
        let began = Date()
        do {
            // 4 KB at 20 bytes a second would take three and a half minutes.
            _ = try await EpisodeFileDownload.fetch(
                URL(string: server.address + "/one.mp3")!, to: destination,
                slowest: EpisodeFileDownload.Slowest(bytes: 200, window: 1)
            )
            XCTFail("Fetched")
        } catch let error as EpisodeFileDownloadError {
            XCTAssertEqual(error, .tooSlow)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 4)
        XCTAssertEqual(names(in: folder).filter { $0.hasPrefix("drip") }, [])

        // Faster than the floor, the same file comes whole.
        let steady = try LocalHTTPServer(trickle: { _ in (512, 0.05) }) { _, path, headers, _ in fixture.answer(path, headers) }
        let fetched = try await EpisodeFileDownload.fetch(
            URL(string: steady.address + "/one.mp3")!, to: destination,
            slowest: EpisodeFileDownload.Slowest(bytes: 200, window: 1)
        )
        XCTAssertEqual(fetched.byteCount, 4096)
    }

    /// Under a speed cap the floor is at most half the cap, so a fetch held to a slow cap is
    /// never taken for a slow one.
    func testTheFloorSitsUnderACap() {
        let standard = EpisodeFileDownload.Slowest.standard
        XCTAssertEqual(standard.bytesPerSecond, 4_000)
        XCTAssertEqual(standard.under(cap: nil), standard)
        XCTAssertEqual(standard.under(cap: 5_000_000), standard)
        XCTAssertEqual(standard.under(cap: 2_000).bytesPerSecond, 1_000)
        XCTAssertEqual(standard.under(cap: 1).bytes, 30)
    }

    /// An enclosure named as the episode's own record (`.json`) was written there and then
    /// written over by the record; one named `.html` or `.svg` was kept as named beside a web
    /// server. Audio is kept under an audio extension, from what came.
    func testAudioIsNamedForWhatCameNotWhatItWasCalled() async throws {
        let fixture = fixture
        fixture.firstEnclosure = "a.json"
        // An MP3 with its tag, served as JSON under a JSON name.
        fixture.firstBody = Data("ID3".utf8) + ArchiveFixture.audio
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let (repository, episodes) = try await followed(server)

        let kept = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertEqual(kept.path, "Kept A Show/2023-11-13 One Two Start.mp3")
        let show = root.appending(path: "Kept A Show")
        let audio = try Data(contentsOf: show.appending(path: "2023-11-13 One Two Start.mp3"))
        XCTAssertEqual(audio, fixture.firstBody)
        XCTAssertEqual(FeedFreshness.hash(of: audio), kept.sha256)
        // The record is the record, and names the audio beside it.
        let record = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(contentsOf: show.appending(path: "2023-11-13 One Two Start.json"))
        ) as? [String: Any])
        XCTAssertEqual(record["file"] as? String, "2023-11-13 One Two Start.mp3")
        XCTAssertEqual(record["sha256"] as? String, kept.sha256)
        XCTAssertFalse(names(in: show).contains { $0.hasSuffix(".part") })
    }

    /// `min_free` went by the feed's word for a size: an episode that says 100 KB and sends
    /// megabytes took the disk under the floor. What is arriving is counted instead.
    func testAFileThatOutgrowsItsStatedSizeStopsBeforeTheFloor() async throws {
        let fixture = fixture
        fixture.firstBody = ArchiveFixture.large
        let server = try LocalHTTPServer { _, path, headers, _ in fixture.answer(path, headers) }
        let (repository, episodes) = try await followed(server)
        let floor: Int64 = 50_000_000_000
        // A megabyte of room above the floor; the 3 MB coming would cross it.
        let room = EpisodeFileDownload.Room(floor: floor, folder: root) { _ in floor + 1_000_000 }
        do {
            _ = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root, room: room)
            XCTFail("Kept")
        } catch let error as EpisodeFileDownloadError {
            XCTAssertEqual(error, .noRoom)
        }
        let left = names(in: root.appending(path: "Kept A Show"))
        XCTAssertFalse(left.contains { $0.hasPrefix("2023-11-13") }, "\(left)")
        let recorded = try await repository.archivedEpisode(episodeID: episodes[0].id, in: root)
        XCTAssertNil(recorded)

        // With the room, it is kept.
        let roomy = EpisodeFileDownload.Room(floor: floor, folder: root) { _ in floor + 10_000_000 }
        let kept = try await repository.archiveEpisode(episodeID: episodes[0].id, in: root, room: roomy)
        XCTAssertEqual(kept.byteCount, 3_000_000)
    }

    /// A body whose length isn't said is counted as it comes, against what the disk last
    /// said, and the disk is asked again every few megabytes.
    func testRoomIsCountedAsTheBodyComes() {
        let asked = LockedCount()
        let room = EpisodeFileDownload.Room(floor: 1_000, folder: URL(fileURLWithPath: "/")) { _ in
            asked.add()
            return 3_000_000
        }
        // What was taken since the disk was asked is counted against what it said.
        let watch = FetchWatch(room: room)
        XCTAssertNil(watch.failure(afterTaking: 1_000_000))
        XCTAssertNil(watch.failure(afterTaking: 3_000_000))
        XCTAssertEqual(watch.failure(afterTaking: 4_000_500) as? EpisodeFileDownloadError, .noRoom)
        XCTAssertEqual(asked.value, 1)
        // Four megabytes on, the disk is asked again, and its word taken.
        let again = FetchWatch(room: room)
        XCTAssertNil(again.failure(afterTaking: 0))
        XCTAssertNil(again.failure(afterTaking: 4_000_000))
        XCTAssertEqual(asked.value, 3)
        XCTAssertEqual(FetchWatch(room: room).failure(expecting: 2_999_500) as? EpisodeFileDownloadError, .noRoom)
        XCTAssertNil(FetchWatch(room: room).failure(expecting: -1))
        XCTAssertNil(FetchWatch(room: nil).failure(afterTaking: .max))
    }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
#endif

final class EpisodeArchiveNameTests: XCTestCase {
    func testNamesAreSafeOnAnyFilesystem() {
        XCTAssertEqual(EpisodeArchive.fileName(from: "AB/CD: Live? \"Yes\" <1|2>*"), "AB CD Live Yes 1 2")
        XCTAssertEqual(EpisodeArchive.fileName(from: "  ..hidden.. "), "hidden")
        XCTAssertEqual(EpisodeArchive.fileName(from: "a\nb\tc"), "a b c")
        XCTAssertEqual(EpisodeArchive.fileName(from: "///"), "Untitled")
        XCTAssertLessThanOrEqual(EpisodeArchive.fileName(from: String(repeating: "é", count: 400)).utf8.count, 150)
        XCTAssertEqual(
            EpisodeArchive.episodeStem(title: "Hello", publishedAt: Date(timeIntervalSince1970: 1_699_999_999)), "2023-11-14 Hello"
        )
        XCTAssertEqual(EpisodeArchive.episodeStem(title: "Hello", publishedAt: .distantPast), "undated Hello")
        // A record is never named as a chapters file or a transcript, which a web server serves.
        XCTAssertEqual(EpisodeArchive.episodeStem(title: "Notes.Transcript.v2", publishedAt: .distantPast), "undated Notes transcript.v2")
        XCTAssertEqual(EpisodeArchive.episodeStem(title: "All.chapters", publishedAt: .distantPast), "undated All chapters")
    }

    func testTwoShowsOfOneTitleHaveAFolderEach() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "deepcut-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try EpisodeArchive.keepFeed(Data("<rss/>".utf8), title: "Twin", feedURL: "https://a.example/feed", in: root)
        try EpisodeArchive.keepFeed(Data("<rss/>".utf8), title: "Twin", feedURL: "https://b.example/feed", in: root)
        let first = try EpisodeArchive.showFolder(title: "Twin", feedURL: "https://a.example/feed", in: root)
        let second = try EpisodeArchive.showFolder(title: "Twin", feedURL: "https://b.example/feed", in: root)
        XCTAssertEqual(first.lastPathComponent, "Twin")
        XCTAssertNotEqual(second.lastPathComponent, "Twin")
        XCTAssertTrue(second.lastPathComponent.hasPrefix("Twin ["))
    }

    /// A show titled as a file the archive keeps at its root took that file's place, and the
    /// archive's feeds could no longer be written.
    func testAShowIsNeverNamedAsTheArchivesOwnFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "deepcut-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for title in ["feeds.opml", "Feeds.OPML", " feeds.opml "] {
            let folder = try EpisodeArchive.showFolder(title: title, feedURL: "https://\(UUID().uuidString).example/feed", in: root)
            XCTAssertFalse(EpisodeArchive.rootNames.contains(folder.lastPathComponent.lowercased()), folder.lastPathComponent)
        }
        XCTAssertEqual(EpisodeArchive.rootNames, [ArchiveFeed.indexName])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "feeds.opml").path))
    }

    /// Titles that differ only in case asked for a second folder beside the first: on a
    /// filesystem that ignores case that was the same folder, or (in the simulator) an
    /// input/output error. The folder already there is used, by its own name.
    func testAFolderDifferingOnlyInCaseIsTheOneAlreadyThere() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "deepcut-archive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let feed = "https://case.example/feed"
        let first = try EpisodeArchive.showFolder(title: "Case Show", feedURL: feed, in: root)
        let second = try EpisodeArchive.showFolder(title: "CASE show", feedURL: feed, in: root)
        XCTAssertEqual(second.lastPathComponent, first.lastPathComponent)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Case Show"])
    }

    func testAudioIsNamedByItsFirstBytesThenItsAddressThenItsType() {
        func name(_ head: [UInt8], _ type: String? = nil, _ address: String = "https://a.example/x") -> String {
            EpisodeArchive.audioExtension(head: Data(head), mediaType: type, url: URL(string: address)!)
        }
        let ftyp: (String) -> [UInt8] = { [0, 0, 0, 0x20] + Array("ftyp\($0)".utf8) }
        XCTAssertEqual(name(Array("ID3".utf8), nil, "https://a.example/a.json"), "mp3")
        XCTAssertEqual(name([0xFF, 0xFB, 0x90], nil, "https://a.example/a.m4a"), "mp3")
        XCTAssertEqual(name([0xFF, 0xF1, 0x50]), "aac")
        XCTAssertEqual(name(ftyp("M4A ")), "m4a")
        XCTAssertEqual(name(ftyp("isom")), "mp4")
        XCTAssertEqual(name(Array("OggS".utf8)), "ogg")
        XCTAssertEqual(name(Array("fLaC".utf8)), "flac")
        XCTAssertEqual(name(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVE".utf8)), "wav")
        // Bytes that say nothing: an audio extension the address has, then the server's type.
        XCTAssertEqual(name([0, 1, 2], "audio/mpeg", "https://a.example/a.m4a"), "m4a")
        XCTAssertEqual(name([0, 1, 2], "audio/mp4; codecs=mp4a", "https://a.example/a"), "m4a")
        // Never a page's, the record's or a made-up one.
        for address in ["https://a.example/a.json", "https://a.example/a.html", "https://a.example/a.svg", "https://a.example/a.part"] {
            XCTAssertEqual(name(Array("<html>".utf8), "text/html", address), "mp3", address)
        }
        // A cover and a transcript keep to their own kinds too.
        XCTAssertEqual(EpisodeArchive.fileExtension(of: URL(string: "https://a.example/c.svg")!, allowed: EpisodeArchive.coverExtensions, fallback: "jpg"), "jpg")
        XCTAssertEqual(EpisodeArchive.fileExtension(of: URL(string: "https://a.example/c.PNG")!, allowed: EpisodeArchive.coverExtensions, fallback: "jpg"), "png")
        XCTAssertEqual(EpisodeArchive.fileExtension(of: URL(string: "https://a.example/t.svg")!, allowed: EpisodeArchive.transcriptExtensions, fallback: "txt"), "txt")
    }
}
