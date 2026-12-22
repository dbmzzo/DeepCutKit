// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// CloudKit's two environments are two stores: a library moved from one to the other forgets
/// what it knew of the first and sends everything again.
final class SyncEnvironmentTests: XCTestCase {
    private func library() throws -> PodcastDatabase {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
        return try PodcastDatabase(at: url)
    }

    func testALibraryFromBeforeTheSplitStaysOnProduction() async throws {
        let db = try library()
        try await db.saveSyncCursor(Data([1, 2, 3]))
        try await db.markSyncZoneSeen()
        let forgot = try await db.adoptSyncEnvironment("Production")
        XCTAssertFalse(forgot)
        let cursor = try await db.syncCursor()
        XCTAssertEqual(cursor, Data([1, 2, 3]))
        let seen = try await db.syncZoneSeen()
        XCTAssertTrue(seen)
    }

    func testMovingToTheOtherEnvironmentForgetsTheStore() async throws {
        let db = try library()
        try await db.saveSyncCursor(Data([1, 2, 3]))
        try await db.markSyncZoneSeen()
        var forgot = try await db.adoptSyncEnvironment("Development")
        XCTAssertTrue(forgot)
        var cursor = try await db.syncCursor()
        XCTAssertNil(cursor)
        let seen = try await db.syncZoneSeen()
        XCTAssertFalse(seen, "a zone not found in the new environment isn't one deleted elsewhere")

        try await db.saveSyncCursor(Data([4]))
        forgot = try await db.adoptSyncEnvironment("Development")
        XCTAssertFalse(forgot)
        forgot = try await db.adoptSyncEnvironment("Production")
        XCTAssertTrue(forgot)
        cursor = try await db.syncCursor()
        XCTAssertNil(cursor)
    }
}
