// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.


import XCTest
@testable import DeepCutKit

/// The engine's settings live in the store a host gives (`EngineHost.defaults`), not in the
/// standard one.
final class EngineSettingsStoreTests: XCTestCase {
    private var suiteName: String!
    private var suite: UserDefaults!
    private var before: UserDefaults!

    override func setUp() {
        before = EngineHost.defaults
        suiteName = "deepcut.test.engine.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)
        EngineHost.defaults = suite
    }

    override func tearDown() {
        EngineHost.defaults = before
        UserDefaults.standard.removeObject(forKey: RecentFinds.defaultsKey("allEpisodes"))
        suite.removePersistentDomain(forName: suiteName)
    }

    func testLastCheckedRecentFindsAndTheDirectoryChoiceAreKeptInTheHostsStore() async throws {
        let standardLastChecked = UserDefaults.standard.object(forKey: PodcastRepository.lastCheckedDefaultsKey)
        let find = "engine-store-\(UUID().uuidString.prefix(8))"

        // When feeds were last checked.
        let database = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(title: "A", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://example.com/a.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 60, artworkURL: nil),
        ])
        let repository = PodcastRepository(database: database, feedLoader: { _, _ in feed })
        _ = try await repository.importShow(from: "https://example.com/a.rss")
        XCTAssertNil(PodcastRepository.lastCheckedAt)
        try await repository.refreshAllShows()
        XCTAssertNotNil(suite.object(forKey: PodcastRepository.lastCheckedDefaultsKey) as? Date)
        XCTAssertNotNil(PodcastRepository.lastCheckedAt)

        // A recent find.
        RecentFinds.record(find, for: "allEpisodes")
        XCTAssertEqual(suite.string(forKey: RecentFinds.defaultsKey("allEpisodes")), find)
        XCTAssertNil(UserDefaults.standard.string(forKey: RecentFinds.defaultsKey("allEpisodes")))

        // The directory and the Apple store the reader chose, read where a parameter wasn't given.
        suite.set(PodcastDirectory.both.rawValue, forKey: PodcastDirectory.defaultsKey)
        suite.set("gb", forKey: ApplePodcastStore.defaultsKey)
        XCTAssertEqual(PodcastDirectory.current(podcastIndexAvailable: true), .both)
        XCTAssertEqual(ApplePodcastStore.current(), "gb")
        XCTAssertNil(UserDefaults.standard.string(forKey: ApplePodcastStore.defaultsKey))

        // And what the standard store holds is what it held.
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: PodcastRepository.lastCheckedDefaultsKey) as? Date,
            standardLastChecked as? Date
        )
    }
}
