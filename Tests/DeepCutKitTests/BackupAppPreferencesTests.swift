// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class BackupAppPreferencesTests: XCTestCase {
    private var defaults: PrivateDefaults!

    override func setUp() async throws { defaults = PrivateDefaults() }
    override func tearDown() async throws { defaults.end() }

    /// A complete archive carries the synced app settings, and importing it puts them back
    /// as the lists-only import does.
    func testACompleteArchiveRestoresTheSyncedAppSettings() async throws {
        let key = SyncedSettings.Key.libraryTitle
        let defaults = self.defaults.store

        let feed = ParsedFeed(title: "Alpha Show", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "a", title: "A", description: "", audioURL: "https://example.com/a.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil)
        ])
        let source = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        _ = try await source.importShow(from: "https://example.com/alpha.rss")
        defaults.set("Restored Title", forKey: key)
        let archive = try await source.exportCompleteLibraryArchive()

        defaults.set("Something Else", forKey: key)
        let fresh = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { _, _ in feed })
        _ = try await fresh.importCompleteLibraryArchive(archive)

        XCTAssertEqual(defaults.string(forKey: key), "Restored Title")
    }
}
