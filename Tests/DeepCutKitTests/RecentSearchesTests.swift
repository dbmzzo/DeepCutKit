// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Search's recent and pinned searches, under their own key.
final class RecentSearchesTests: XCTestCase {
    private var defaults: PrivateDefaults!

    override func setUp() { defaults = PrivateDefaults() }
    override func tearDown() { defaults.end() }

    func testSearchesAreRecordedNewestFirstAndPinnedApart() {
        let key = RecentFinds.searchKey
        RecentFinds.record("kessler", for: key)
        RecentFinds.record("whitlock", for: key)
        RecentFinds.record("Kessler", for: key)
        XCTAssertEqual(RecentFinds.recents(for: key), ["Kessler", "whitlock"], "the same words again move to the top, once")

        RecentFinds.pin("whitlock", for: key)
        XCTAssertEqual(RecentFinds.pinned(for: key), ["whitlock"])
        XCTAssertEqual(RecentFinds.recents(for: key), ["Kessler"], "a pinned search isn't also a recent one")

        RecentFinds.record("whitlock", for: key)
        XCTAssertEqual(RecentFinds.recents(for: key), ["Kessler"], "searching a pinned one again leaves it pinned")

        RecentFinds.clear(for: key)
        XCTAssertEqual(RecentFinds.recents(for: key), [])
        XCTAssertEqual(RecentFinds.pinned(for: key), ["whitlock"], "clearing leaves pinned searches")
    }

    func testRemovingTakesASearchOutOfBoth() {
        let key = RecentFinds.searchKey
        RecentFinds.record("pelicans", for: key)
        RecentFinds.record("herons", for: key)
        RecentFinds.pin("herons", for: key)

        RecentFinds.remove("Herons", for: key)
        RecentFinds.remove("pelicans", for: key)

        XCTAssertEqual(RecentFinds.pinned(for: key), [], "a pinned one removed doesn't come back as recent")
        XCTAssertEqual(RecentFinds.recents(for: key), [])
        XCTAssertNil(defaults.store.string(forKey: RecentFinds.defaultsKey(key)))
    }
}
