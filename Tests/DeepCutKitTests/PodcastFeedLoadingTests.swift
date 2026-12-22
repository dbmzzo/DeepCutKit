// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

#if DEBUG

/// Records what a repository asked for, how many feeds it was parsing at once,
/// and hands back feeds without touching the network.
private actor StubFeedLoader {
    private(set) var requestedURLs: [URL] = []
    private(set) var concurrentHighWaterMark = 0
    private var inFlight = 0

    /// URLs that should fail instead of returning a feed.
    private let failing: Set<String>
    /// Loaders parked until `releaseAll()`, so a test can watch the window fill.
    /// A single continuation slot would not do: the window parks several loaders
    /// at once and each would overwrite the last, stranding the others forever.
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var isGated: Bool

    init(failing: Set<String> = [], gated: Bool = false) {
        self.failing = failing
        self.isGated = gated
    }

    func begin(_ url: URL) async throws -> ParsedFeed {
        requestedURLs.append(url)
        inFlight += 1
        concurrentHighWaterMark = max(concurrentHighWaterMark, inFlight)

        if isGated {
            // Park here so every task the group started piles up and the high
            // water mark reflects the real window rather than scheduling luck.
            await withCheckedContinuation { continuation in
                parked.append(continuation)
            }
        }

        defer { inFlight -= 1 }

        guard !failing.contains(url.absoluteString) else {
            throw PodcastRepositoryError.feedLoadFailed
        }
        return Self.feed(for: url)
    }

    /// Opens the gate and lets everything through; nothing parks after this.
    func releaseAll() {
        isGated = false
        let waiting = parked
        parked = []
        for continuation in waiting {
            continuation.resume()
        }
    }

    func parkedCount() -> Int { parked.count }

    static func feed(for url: URL, episodes episodeCount: Int = 2) -> ParsedFeed {
        let slug: String = url.lastPathComponent
        var episodes: [ParsedEpisode] = []
        episodes.reserveCapacity(episodeCount)

        for index in 0 ..< episodeCount {
            let offset: TimeInterval = TimeInterval(index) * 86_400
            let published = Date(timeIntervalSince1970: 1_700_000_000 + offset)
            let guid: String = slug + "-" + String(index)
            let audioURL: String = "https://example.com/" + slug + "/" + String(index) + ".mp3"
            episodes.append(
                ParsedEpisode(
                    guid: guid,
                    title: "Episode " + String(index) + " of " + slug,
                    description: "<p>Notes for episode " + String(index) + ".</p>",
                    audioURL: audioURL,
                    publishedAt: published,
                    duration: 1_800,
                    artworkURL: nil
                )
            )
        }

        return ParsedFeed(
            title: "Show " + slug,
            author: "Author " + slug,
            summary: nil,
            artworkURL: nil,
            episodes: episodes
        )
    }
}

final class PodcastFeedLoadingTests: XCTestCase {
    private func feedURL(_ name: String) -> String { "https://example.com/\(name)" }

    private func makeRepository(
        database: PodcastDatabase,
        loader: StubFeedLoader
    ) -> PodcastRepository {
        PodcastRepository(database: database) { url, _ in
            try await loader.begin(url)
        }
    }

    /// Follows `showCount` shows through the seam, so a refresh has something
    /// to refresh. Hands back the database too, so a test can point a second
    /// repository — with a different loader — at the same library.
    private func makeLibrary(
        showCount: Int,
        loader: StubFeedLoader
    ) async throws -> (PodcastRepository, PodcastDatabase, [String]) {
        let database = try PodcastDatabase(preview: ())
        let repository = makeRepository(database: database, loader: loader)
        var urls: [String] = []
        for index in 0 ..< showCount {
            let url = feedURL("show-\(index)")
            urls.append(url)
            _ = try await repository.importShow(from: url)
        }
        return (repository, database, urls)
    }

    // MARK: - The bound

    /// The property the bounded window exists for. Every loader parks until
    /// released, so the count in flight is the window and not a timing artefact.
    func testARefreshNeverParsesMoreFeedsAtOnceThanTheWindow() async throws {
        let followLoader = StubFeedLoader()
        let (_, database, _) = try await makeLibrary(showCount: 12, loader: followLoader)

        // Swap in a gated loader for the refresh itself.
        let refreshLoader = StubFeedLoader(gated: true)
        let gatedRepository = PodcastRepository(
            database: database,
            feedLoader: { url, _ in try await refreshLoader.begin(url) }
        )

        let refresh = Task { try await gatedRepository.refreshAllShows() }

        // Let the window fill, give a fan-out past it an instant to show, read the mark while
        // everything is still parked, then let the whole refresh run to completion.
        try await waitUntilParked(min(PodcastRepository.feedRefreshConcurrency, 12), in: refreshLoader)
        try await Task.sleep(nanoseconds: 50_000_000)
        let parkedWhileGated = await refreshLoader.parkedCount()
        await refreshLoader.releaseAll()
        _ = try await refresh.value

        // The contract is "as many as the window allows, and no more". Pinning
        // the exact number is what catches an unbounded fan-out: without the
        // window every one of the 12 shows parks at once, and an assertion that
        // only checked `<= window` would wave that through.
        XCTAssertEqual(
            parkedWhileGated,
            min(PodcastRepository.feedRefreshConcurrency, 12),
            "expected a full window in flight, no more and no fewer"
        )

        let peak = await refreshLoader.concurrentHighWaterMark
        let requestedCount = await refreshLoader.requestedURLs.count
        XCTAssertLessThanOrEqual(peak, PodcastRepository.feedRefreshConcurrency)
        XCTAssertEqual(requestedCount, 12)
    }

    // MARK: - Folding every show in

    func testARefreshRequestsEveryShowExactlyOnce() async throws {
        let loader = StubFeedLoader()
        let (repository, _, urls) = try await makeLibrary(showCount: 7, loader: loader)

        let beforeCount = await loader.requestedURLs.count
        try await repository.refreshAllShows()
        let requested = await loader.requestedURLs.dropFirst(beforeCount).map(\.absoluteString)

        XCTAssertEqual(Set(requested), Set(urls))
        XCTAssertEqual(requested.count, urls.count, "a show was refreshed twice or not at all")
    }

    /// Below, at and above the window, since those are the boundaries the
    /// sliding window gets wrong if it is written carelessly.
    func testARefreshCoversEveryShowAtTheWindowBoundaries() async throws {
        for showCount in [1, 3, 4, 5, 9] {
            let loader = StubFeedLoader()
            let (repository, _, urls) = try await makeLibrary(showCount: showCount, loader: loader)

            let beforeCount = await loader.requestedURLs.count
            try await repository.refreshAllShows()
            let requested = await loader.requestedURLs.dropFirst(beforeCount).map(\.absoluteString)

            XCTAssertEqual(
                Set(requested), Set(urls),
                "\(showCount) shows: refreshed \(requested.count)"
            )
        }
    }

    // MARK: - Failure isolation

    /// One dead feed must not take the rest of the refresh down with it — the
    /// window has to keep sliding past a thrown error.
    func testOneFailingFeedDoesNotStopTheOthersRefreshing() async throws {
        let followLoader = StubFeedLoader()
        let (repository, database, urls) = try await makeLibrary(showCount: 6, loader: followLoader)

        let failing = StubFeedLoader(failing: [urls[0], urls[3]])
        let repositoryWithFailures = PodcastRepository(
            database: database,
            feedLoader: { url, _ in try await failing.begin(url) }
        )

        try await repositoryWithFailures.refreshAllShows()

        let requestedCount = await failing.requestedURLs.count
        XCTAssertEqual(requestedCount, 6, "the refresh stopped early")
        // Every show is still present: a failed refresh leaves what was there.
        let shows = try await repository.loadShows()
        XCTAssertEqual(shows.count, 6)
    }

    // MARK: - Unfollowing mid-refresh

    /// A show unfollowed while its feed is downloading stays gone. The refresh read the library
    /// before the delete, and writing the feed it fetched used to follow the show again, under
    /// a new id and with its history lost.
    func testAShowUnfollowedDuringARefreshStaysUnfollowed() async throws {
        let (repository, database, urls) = try await makeLibrary(showCount: 2, loader: StubFeedLoader())
        let gate = StubFeedLoader(gated: true)
        let gatedRepository = PodcastRepository(
            database: database,
            feedLoader: { url, _ in try await gate.begin(url) }
        )

        let refresh = Task { try await gatedRepository.refreshAllShows() }
        try await waitUntilParked(2, in: gate)

        let shows = try await repository.loadShows()
        let unfollowed = try XCTUnwrap(shows.first { $0.feedURL == urls[0] })
        try await repository.deleteShow(showID: unfollowed.id)
        await gate.releaseAll()
        let result = try await refresh.value

        let remaining = try await repository.loadShows()
        XCTAssertEqual(remaining.map(\.feedURL), [urls[1]])
        XCTAssertEqual(result.updatedCount, 1)
        XCTAssertTrue(result.failedFeeds.isEmpty)
    }

    /// The same for one show's refresh, as its page and the player's audio-link retry run it.
    func testAShowUnfollowedDuringItsOwnRefreshStaysUnfollowed() async throws {
        let (repository, database, _) = try await makeLibrary(showCount: 1, loader: StubFeedLoader())
        let shows = try await repository.loadShows()
        let show = try XCTUnwrap(shows.first)
        let gate = StubFeedLoader(gated: true)
        let gatedRepository = PodcastRepository(
            database: database,
            feedLoader: { url, _ in try await gate.begin(url) }
        )

        let refresh = Task { try await gatedRepository.refreshShow(showID: show.id) }
        try await waitUntilParked(1, in: gate)

        try await repository.deleteShow(showID: show.id)
        await gate.releaseAll()
        try await refresh.value

        let remaining = try await repository.loadShows()
        XCTAssertTrue(remaining.isEmpty, "the refresh followed the show again")
    }

    // MARK: - Overlapping refreshes

    /// A refresh asked for while one is running joins it rather than fetching every feed again.
    func testOverlappingRefreshesFetchEachFeedOnce() async throws {
        let (_, database, urls) = try await makeLibrary(showCount: 3, loader: StubFeedLoader())
        let gate = StubFeedLoader(gated: true)
        let gatedRepository = PodcastRepository(
            database: database,
            feedLoader: { url, _ in try await gate.begin(url) }
        )

        let first = Task { try await gatedRepository.refreshAllShows() }
        try await waitUntilParked(3, in: gate)
        let second = Task { try await gatedRepository.refreshAllShows() }
        // The second ask has joined the first, which is still fetching.
        for _ in 0 ..< 300 where await gatedRepository.libraryRefreshJoins == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let joins = await gatedRepository.libraryRefreshJoins
        XCTAssertEqual(joins, 1)
        await gate.releaseAll()
        let firstResult = try await first.value
        let secondResult = try await second.value

        let requested = await gate.requestedURLs.map(\.absoluteString)
        XCTAssertEqual(requested.sorted(), urls.sorted(), "a feed was fetched twice")
        XCTAssertEqual(firstResult.updatedCount, 3)
        XCTAssertEqual(secondResult.updatedCount, 3, "the joined refresh reports what it did")

        // Once it's over, the next refresh is a refresh of its own.
        try await gatedRepository.refreshAllShows()
        let afterwards = await gate.requestedURLs.count
        XCTAssertEqual(afterwards, 6)
    }

    /// Waits for `count` loaders to park at the gate, so a test can act while their fetches are
    /// in flight.
    private func waitUntilParked(_ count: Int, in loader: StubFeedLoader) async throws {
        for _ in 0 ..< 300 {
            if await loader.parkedCount() >= count {
                return
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let parked = await loader.parkedCount()
        XCTFail("only \(parked) of \(count) loaders parked")
    }

    // MARK: - Episodes actually land

    func testFollowingWritesEveryEpisodeInTheFeed() async throws {
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database) { url, _ in
            StubFeedLoader.feed(for: url, episodes: 120)
        }

        let show = try await repository.importShow(from: feedURL("big"))
        let episodes = try await repository.loadEpisodes(
            EpisodeQuerySpec(scope: .init(showIDs: [show.id]), settings: .init(showHidden: true))
        )

        XCTAssertEqual(episodes.count, 120)
    }

    /// A refresh folds newly published episodes into a show that already exists,
    /// rather than replacing or duplicating what is there.
    func testARefreshAddsNewEpisodesToAnExistingShow() async throws {
        let database = try PodcastDatabase(preview: ())
        let url = feedURL("growing")

        let twoEpisodes = PodcastRepository(database: database) { url, _ in
            StubFeedLoader.feed(for: url, episodes: 2)
        }
        let show = try await twoEpisodes.importShow(from: url)

        let fiveEpisodes = PodcastRepository(database: database) { url, _ in
            StubFeedLoader.feed(for: url, episodes: 5)
        }
        try await fiveEpisodes.refreshAllShows()

        let episodes = try await twoEpisodes.loadEpisodes(
            EpisodeQuerySpec(scope: .init(showIDs: [show.id]), settings: .init(showHidden: true))
        )
        XCTAssertEqual(episodes.count, 5)
        XCTAssertEqual(Set(episodes.map(\.guid)).count, 5, "episodes were duplicated")
    }

    // MARK: - OPML import

    func testAnOPMLImportIsAlsoBoundedAndImportsEveryFeed() async throws {
        let loader = StubFeedLoader()
        let database = try PodcastDatabase(preview: ())
        let repository = PodcastRepository(database: database) { url, _ in
            try await loader.begin(url)
        }

        var feeds: [String] = []
        var outlines: [String] = []
        for index in 0 ..< 9 {
            let url: String = feedURL("opml-" + String(index))
            feeds.append(url)
            outlines.append("<outline type=\"rss\" xmlUrl=\"" + url + "\"/>")
        }
        let opml: String = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<opml version=\"1.0\"><body>\n"
            + outlines.joined(separator: "\n")
            + "\n</body></opml>" 

        let result = try await repository.importShows(fromOPMLData: Data(opml.utf8))

        let requestedCount = await loader.requestedURLs.count
        let peak = await loader.concurrentHighWaterMark
        XCTAssertEqual(result.importedCount, 9)
        XCTAssertEqual(requestedCount, 9)
        XCTAssertLessThanOrEqual(peak, PodcastRepository.feedRefreshConcurrency)
    }

    /// A show's page, its episodes' pages and the chapters ask for one feed together: it is
    /// fetched once.
    func testAFeedAskedForTogetherIsFetchedOnce() async throws {
        actor Counter { var count = 0; func bump() { count += 1 } }
        let counter = Counter()
        let feed = ParsedFeed(title: "T", author: nil, summary: nil, artworkURL: nil, episodes: [])
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in
            await counter.bump()
            try await Task.sleep(for: .milliseconds(150))
            return feed
        })
        async let first = repository.previewFeed(from: "https://example.com/once.rss")
        async let second = repository.previewFeed(from: "https://example.com/once.rss")
        async let third = repository.previewFeed(from: "https://example.com/once.rss")
        _ = try await (first, second, third)
        let fetches = await counter.count
        XCTAssertEqual(fetches, 1)
    }
}

#endif
