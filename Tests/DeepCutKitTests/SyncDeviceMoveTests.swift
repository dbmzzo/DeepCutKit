// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// A library file that has moved to another device (restored from another's backup) must not
/// write the single-writer fields under the id of the device it came from.
final class SyncDeviceMoveTests: XCTestCase {
    private let feedURL = "https://example.com/feed.rss"

    private func library() async throws -> PodcastDatabase {
        let db = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://example.com/a.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 100, artworkURL: nil),
        ])
        _ = try await db.upsertFeed(feedURL: feedURL, feed: feed)
        return db
    }

    func testTheSameMarkTwiceKeepsTheDeviceID() async throws {
        let db = try await library()
        try await db.renewSyncDeviceIDIfMoved(installMark: "one")
        let id = try await db.syncDeviceID()
        let changed = try await db.renewSyncDeviceIDIfMoved(installMark: "one")
        let after = try await db.syncDeviceID()
        XCTAssertFalse(changed)
        XCTAssertEqual(after, id)
    }

    func testNoStoredMarkKeepsTheIDAndStoresTheMark() async throws {
        let db = try await library()
        let id = try await db.syncDeviceID()
        let changed = try await db.renewSyncDeviceIDIfMoved(installMark: "one")
        let after = try await db.syncDeviceID()
        let stored = try await db.hostSyncValue(forKey: "installMark")
        XCTAssertFalse(changed)
        XCTAssertEqual(after, id, "an install updating to this version keeps its id")
        XCTAssertEqual(stored, "one")
    }

    func testAnotherMarkMakesANewIDAndKeepsEveryField() async throws {
        let db = try await library()
        try await db.renewSyncDeviceIDIfMoved(installMark: "phone")
        let old = try await db.syncDeviceID()
        try await db.syncRecordPlay(feedKey: FeedIdentity.key(for: feedURL), guid: "a", position: 5)
        let record = SyncRecordKey.episode(feedKey: FeedIdentity.key(for: feedURL), guid: "a")
        let oldField = "pc." + String(old)
        let before = try await db.syncField(record, oldField)
        XCTAssertEqual(before?.value.intValue, 1)

        let changed = try await db.renewSyncDeviceIDIfMoved(installMark: "new phone")
        let new = try await db.syncDeviceID()
        XCTAssertTrue(changed)
        XCTAssertNotEqual(new, old)
        XCTAssertTrue(SyncStamp.deviceRange.contains(new) && new >= 1)
        let kept = try await db.syncField(record, oldField)
        XCTAssertEqual(kept, before, "the old id's count is untouched")

        try await db.syncRecordPlay(feedKey: FeedIdentity.key(for: feedURL), guid: "a", position: 6)
        let counted = try await db.syncField(record, "pc." + String(new))
        XCTAssertEqual(counted?.value.intValue, 1, "a new play is the new id's own count")
        let facts = try await db.syncEpisodeFacts(feedKey: FeedIdentity.key(for: feedURL), guid: "a")
        XCTAssertEqual(facts.playCount, 2, "the counts of both ids are summed")
    }
}
