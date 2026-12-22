// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

/// A band of covers on the library's root has three sizes, kept in the one
/// number Show As was: so it syncs, is backed up, and a list stored before reads as it did.
final class LibraryCoverSizeTests: XCTestCase {
    func testShowAsAndTheSizeAreOneNumberAndOldValuesReadAsBefore() {
        // What the column held as a yes or no reads as it did: rows, or small covers.
        XCTAssertEqual(LibraryCoverSize.read(0).covers, false)
        XCTAssertEqual(LibraryCoverSize.read(0).size, .small)
        XCTAssertEqual(LibraryCoverSize.read(1).covers, true)
        XCTAssertEqual(LibraryCoverSize.read(1).size, .small)
        for covers in [true, false] {
            for size in LibraryCoverSize.allCases {
                let read = LibraryCoverSize.read(LibraryCoverSize.stored(covers: covers, size: size))
                XCTAssertEqual(read.covers, covers)
                XCTAssertEqual(read.size, size, "Kept while the list shows rows, for covers again")
            }
        }
        XCTAssertEqual(LibraryCoverSize.read(9).size, .small, "Out of range: small")
    }

    func testTheSizeIsSavedAndBackedUpWithItsList() async throws {
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()))
        let listID = try await repository.saveEpisodeList(
            title: "Big", showID: nil, selectedShowIDs: nil, sort: .newestFirst,
            filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
        )
        try await repository.updateEpisodeListLibraryCovers(id: listID, covers: true, size: .large)
        var lists = try await repository.loadEpisodeLists()
        var list = try XCTUnwrap(lists.first { $0.id == listID })
        XCTAssertTrue(list.libraryCovers)
        XCTAssertEqual(list.libraryCoverSize, .large)

        // Rows, then covers again: the size waited.
        try await repository.updateEpisodeListLibraryCovers(id: listID, covers: false, size: .large)
        lists = try await repository.loadEpisodeLists()
        list = try XCTUnwrap(lists.first { $0.id == listID })
        XCTAssertFalse(list.libraryCovers)
        XCTAssertEqual(list.libraryCoverSize, .large)

        // Through a backup into another library.
        try await repository.updateEpisodeListLibraryCovers(id: listID, covers: true, size: .medium)
        let backup = try await repository.exportLibraryListsJSON()
        let other = PodcastRepository(database: try PodcastDatabase(preview: ()))
        _ = try await other.importLibraryLists(fromJSONData: backup)
        let otherLists = try await other.loadEpisodeLists()
        let restored = try XCTUnwrap(otherLists.first { $0.title == "Big" })
        XCTAssertTrue(restored.libraryCovers)
        XCTAssertEqual(restored.libraryCoverSize, .medium)
    }
}
