// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Another process with the library file open (the app beside the tool, two runs of the tool)
/// can hold its lock for a moment as the file is opened. The open waits for it, as every later
/// statement does, rather than failing with "database is locked".
final class LibraryOpenLockTests: XCTestCase {
    func testOpeningWaitsForALockHeldElsewhere() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "open-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "library.sqlite")
        do { _ = try PodcastDatabase(at: file) }

        // Held by a second connection, as by another process: no one else may read or write.
        var other: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &other), SQLITE_OK)
        let holder = try XCTUnwrap(other)
        XCTAssertEqual(sqlite3_exec(holder, "PRAGMA locking_mode = EXCLUSIVE; BEGIN EXCLUSIVE;", nil, nil, nil), SQLITE_OK)
        let release = Task.detached {
            try await Task.sleep(for: .milliseconds(400))
            sqlite3_exec(holder, "COMMIT;", nil, nil, nil)
            sqlite3_close(holder)
        }

        let opened = try PodcastDatabase(at: file)
        let shows = try await opened.loadShows()
        XCTAssertEqual(shows.count, 0)
        try await release.value
    }
}
