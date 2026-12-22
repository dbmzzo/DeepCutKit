// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Answers `stream-cache.test` with a few bytes after an instant, and counts the requests, so a
/// shared download can be told from two.
private final class CountedAudioProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0
    nonisolated(unsafe) private static var status = 200

    static func reset(status: Int = 200) {
        lock.withLock {
            requests = 0
            self.status = status
        }
    }

    static var requestCount: Int {
        lock.withLock { requests }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "stream-cache.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let status = Self.lock.withLock {
            Self.requests += 1
            return Self.status
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "audio/mpeg", "Content-Length": "4096"])
        else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: 0xFF, count: 4096))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

final class EpisodeStreamCacheTests: XCTestCase {
    func testFindsAnEpisodesFileByItsNameAlone() throws {
        let directory = try makeDirectory()
        try write("episode-1-\(UUID().uuidString).mp3", in: directory, modified: .now)
        try write("episode-12-\(UUID().uuidString).mp3", in: directory, modified: .now)

        let found = try XCTUnwrap(EpisodeStreamCache.fileURL(for: 1, in: directory))
        XCTAssertEqual(EpisodeDownloadStorage.episodeID(fromFilename: found.lastPathComponent), 1)
        XCTAssertNil(EpisodeStreamCache.fileURL(for: 2, in: directory))
    }

    func testClearsFilesThreeDaysAfterTheirEpisodeLastPlayed() throws {
        let directory = try makeDirectory()
        let now = Date()
        try write("episode-1-old.mp3", in: directory, modified: now.addingTimeInterval(-4 * 86_400))
        try write("episode-2-recent.mp3", in: directory, modified: now.addingTimeInterval(-2 * 86_400))

        EpisodeStreamCache.removeExpired(in: directory, now: now)

        XCTAssertNil(EpisodeStreamCache.fileURL(for: 1, in: directory))
        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 2, in: directory))
    }

    func testTheCachesSizeLeavesOutFilesKeptAsDownloads() throws {
        let directory = try makeDirectory()
        let downloads = try makeDirectory()
        try Data(count: 100).write(to: directory.appendingPathComponent("episode-1-a.mp3"))
        try Data(count: 40).write(to: directory.appendingPathComponent("episode-2-b.mp3"))
        try FileManager.default.linkItem(
            at: directory.appendingPathComponent("episode-2-b.mp3"),
            to: downloads.appendingPathComponent("episode-2-kept.mp3")
        )

        XCTAssertEqual(EpisodeStreamCache.storedByteCount(in: directory), 100)
    }

    func testListsEachEpisodesCopyNewestPlayedFirstLeavingOutKeptDownloads() throws {
        let directory = try makeDirectory()
        let downloads = try makeDirectory()
        let now = Date()
        try write("episode-1-a.mp3", in: directory, modified: now.addingTimeInterval(-86_400))
        try write("episode-2-b.mp3", in: directory, modified: now)
        try write("episode-3-c.mp3", in: directory, modified: now)
        try FileManager.default.linkItem(
            at: directory.appendingPathComponent("episode-3-c.mp3"),
            to: downloads.appendingPathComponent("episode-3-kept.mp3")
        )

        let files = EpisodeStreamCache.storedFiles(in: directory)

        XCTAssertEqual(files.map(\.episodeID), [2, 1])
        XCTAssertEqual(files[1].clears.timeIntervalSince(now), 2 * 86_400, accuracy: 1)
    }

    func testClearingTheCacheKeepsThePlayersFileAndEveryDownload() throws {
        let directory = try makeDirectory()
        let downloads = try makeDirectory()
        try write("episode-1-a.mp3", in: directory, modified: .now)
        try write("episode-2-b.mp3", in: directory, modified: .now)
        try write("episode-3-c.mp3", in: directory, modified: .now)
        let kept = downloads.appendingPathComponent("episode-3-kept.mp3")
        try FileManager.default.linkItem(at: directory.appendingPathComponent("episode-3-c.mp3"), to: kept)

        EpisodeStreamCache.removeAll(keeping: 2, in: directory)

        XCTAssertNil(EpisodeStreamCache.fileURL(for: 1, in: directory))
        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 2, in: directory))
        XCTAssertNil(EpisodeStreamCache.fileURL(for: 3, in: directory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
    }

    func testAFinishedEpisodesFileClearsADayAfterItLastPlayed() throws {
        let directory = try makeDirectory()
        let now = Date()
        try write("episode-1-finished-long-ago.mp3", in: directory, modified: now.addingTimeInterval(-26 * 3_600))
        try write("episode-2-finished-just-now.mp3", in: directory, modified: now.addingTimeInterval(-2 * 3_600))
        try write("episode-3-unfinished.mp3", in: directory, modified: now.addingTimeInterval(-26 * 3_600))

        EpisodeStreamCache.removeFinished(in: directory, finished: [1, 2], now: now)

        XCTAssertNil(EpisodeStreamCache.fileURL(for: 1, in: directory))
        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 2, in: directory))
        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 3, in: directory), "started again, or never finished")
    }

    func testPlayingStartsAFilesThreeDaysOver() throws {
        let directory = try makeDirectory()
        let now = Date()
        try write("episode-1-replayed.mp3", in: directory, modified: now.addingTimeInterval(-4 * 86_400))

        EpisodeStreamCache.markPlayed(try XCTUnwrap(EpisodeStreamCache.fileURL(for: 1, in: directory)), at: now)
        EpisodeStreamCache.removeExpired(in: directory, now: now)

        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 1, in: directory))
    }

    func testLowDataModeAndCellularTurnedOffAreWhatShareClipAsksAbout() {
        XCTAssertNil(EpisodeStreamCache.restriction(isConstrained: false, isCellular: false, usesCellular: false))
        XCTAssertNil(EpisodeStreamCache.restriction(isConstrained: false, isCellular: true, usesCellular: true))
        XCTAssertEqual(EpisodeStreamCache.restriction(isConstrained: false, isCellular: true, usesCellular: false), .cellularOff)
        XCTAssertEqual(EpisodeStreamCache.restriction(isConstrained: true, isCellular: false, usesCellular: true), .lowDataMode)
        XCTAssertEqual(EpisodeStreamCache.restriction(isConstrained: true, isCellular: true, usesCellular: false), .lowDataMode)
    }

    func testAsksTheHostHowBigTheEpisodeIs() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountedAudioProtocol.self]
        let session = URLSession(configuration: configuration)

        CountedAudioProtocol.reset()
        let size = await EpisodeStreamCache.downloadSize(of: try XCTUnwrap(URL(string: "https://stream-cache.test/size.mp3")), session: session)
        XCTAssertEqual(size, 4096)

        CountedAudioProtocol.reset(status: 404)
        let missing = await EpisodeStreamCache.downloadSize(of: try XCTUnwrap(URL(string: "https://stream-cache.test/gone.mp3")), session: session)
        XCTAssertNil(missing)
    }

    /// Files are named by row id, each library file's own: two libraries on one machine keep
    /// their streamed audio apart, and a cached file of one is never another's episode.
    func testTwoLibrariesDoNotShareCachedAudio() async throws {
        let folder = try makeDirectory()
        let first = try PodcastDatabase(at: folder.appendingPathComponent("a.sqlite"))
        let second = try PodcastDatabase(at: folder.appendingPathComponent("b.sqlite"))
        let firstDirectory = try XCTUnwrap(first.streamCacheDirectory)
        let secondDirectory = try XCTUnwrap(second.streamCacheDirectory)
        XCTAssertNotEqual(firstDirectory, secondDirectory)
        XCTAssertNotEqual(firstDirectory, EpisodeStreamCache.directoryURL())

        try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
        try write("episode-7-\(UUID().uuidString).mp3", in: firstDirectory, modified: .now)

        XCTAssertNotNil(EpisodeStreamCache.fileURL(for: 7, in: firstDirectory))
        XCTAssertNil(EpisodeStreamCache.fileURL(for: 7, in: secondDirectory))
        // The host's own library keeps the folder it always had.
        let host = try PodcastDatabase(preview: ())
        XCTAssertEqual(host.streamCacheDirectory, EpisodeStreamCache.directoryURL())
    }

    /// A host's own configuration object is not changed by handing it to the cache.
    @MainActor
    func testTheCacheLeavesTheHostsConfigurationAlone() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.allowsConstrainedNetworkAccess = true
        configuration.waitsForConnectivity = false
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()))
        _ = EpisodeStreamCache(repository: repository, configuration: configuration, directory: try makeDirectory())
        XCTAssertTrue(configuration.allowsConstrainedNetworkAccess)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    // MARK: - One download, shared with Share Clip

    @MainActor
    private func makeCache(in directory: URL) throws -> EpisodeStreamCache {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountedAudioProtocol.self]
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()))
        // The stub's bytes aren't real audio; what counts as playable is tested elsewhere.
        return EpisodeStreamCache(repository: repository, configuration: configuration, directory: directory, isPlayableAudio: { _ in true })
    }

    private func episode(id: Int64) -> PodcastEpisode {
        PodcastEpisode(
            id: id,
            showID: 1,
            guid: "ep-\(id)",
            title: "Episode \(id)",
            showTitle: "Show",
            episodeDescription: "",
            audioURL: "https://stream-cache.test/\(id).mp3",
            publishedAt: Date(timeIntervalSince1970: 0),
            duration: 60,
            state: .empty,
            episodeArtworkURL: nil,
            showArtworkURL: nil,
            isHidden: false,
            isSaved: false,
            download: nil
        )
    }

    @MainActor
    func testShareClipJoinsThePlayersDownload() async throws {
        CountedAudioProtocol.reset()
        let directory = try makeDirectory()
        let cache = try makeCache(in: directory)
        let source = try XCTUnwrap(URL(string: "https://stream-cache.test/one.mp3"))
        let playerGotIt = expectation(description: "the player is told")

        cache.cache(episode(id: 7), from: source) { _ in playerGotIt.fulfill() }
        let file = await cache.file(for: episode(id: 7), from: source) { _ in }

        await fulfillment(of: [playerGotIt], timeout: 5)
        XCTAssertEqual(CountedAudioProtocol.requestCount, 1)
        XCTAssertEqual(try XCTUnwrap(file), EpisodeStreamCache.fileURL(for: 7, in: directory))
    }

    @MainActor
    func testShareClipsDownloadIsKeptAndFoundAgain() async throws {
        CountedAudioProtocol.reset()
        let directory = try makeDirectory()
        let cache = try makeCache(in: directory)
        let source = try XCTUnwrap(URL(string: "https://stream-cache.test/two.mp3"))

        let first = await cache.file(for: episode(id: 8), from: source) { _ in }
        let second = await cache.file(for: episode(id: 8), from: source) { _ in }

        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(CountedAudioProtocol.requestCount, 1)
    }

    @MainActor
    func testThePlayerSwitchingEpisodesLeavesShareClipsDownloadRunning() async throws {
        CountedAudioProtocol.reset()
        let directory = try makeDirectory()
        let cache = try makeCache(in: directory)
        let source = try XCTUnwrap(URL(string: "https://stream-cache.test/three.mp3"))

        let cut = episode(id: 9)
        cache.cache(cut, from: source) { _ in }
        let waiting = Task { await cache.file(for: cut, from: source) { _ in } }
        // The waiting task runs to its first suspension, which is after it has joined the download.
        await Task.yield()
        cache.cancel()

        let file = await waiting.value
        XCTAssertNotNil(file)
        XCTAssertEqual(CountedAudioProtocol.requestCount, 1)
    }

    @MainActor
    func testAFailedDownloadGivesShareClipNothing() async throws {
        CountedAudioProtocol.reset(status: 404)
        let directory = try makeDirectory()
        let cache = try makeCache(in: directory)
        let source = try XCTUnwrap(URL(string: "https://stream-cache.test/missing.mp3"))

        let file = await cache.file(for: episode(id: 10), from: source) { _ in }

        XCTAssertNil(file)
        XCTAssertNil(EpisodeStreamCache.fileURL(for: 10, in: directory))
    }

    func testKeepingASavedFileMakesItTheDownloadAndLeavesTheCachedOneInPlace() async throws {
        let database = try PodcastDatabase(preview: ())
        let feedURL = "https://example.com/stream-cache.rss"
        _ = try await database.upsertFeed(feedURL: feedURL, feed: ParsedFeed(
            title: "Stream Cache",
            author: nil,
            summary: nil,
            artworkURL: nil,
            episodes: [ParsedEpisode(
                guid: "one",
                title: "Episode",
                description: "d",
                audioURL: "https://example.com/one.mp3",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                duration: 600,
                artworkURL: nil
            )]
        ))
        let maybeID = try await database.episodeID(feedURL: feedURL, episodeGUID: "one")
        let episodeID = try XCTUnwrap(maybeID)
        let repository = PodcastRepository(database: database)
        let cached = try makeDirectory().appendingPathComponent("episode-\(episodeID)-saved.mp3")
        try Data("audio".utf8).write(to: cached)

        let kept = try await repository.adoptStreamCacheFile(cached, episodeID: episodeID)
        let download = try XCTUnwrap(kept.download)
        addTeardownBlock { try? FileManager.default.removeItem(at: download.localFileURL) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: download.localFileURL.path))
        XCTAssertEqual(download.byteCount, 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached.path), "the player may be playing it")
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ name: String, in directory: URL, modified: Date) throws {
        let url = directory.appendingPathComponent(name)
        try Data("audio".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }
}
