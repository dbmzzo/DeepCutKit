// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Finds kept before the rule that turns away junk are swept once; pinned ones stay.
final class RecentFindsSweepTests: XCTestCase {
    func testJunkFindsKeptBeforeAreSweptOnce() throws {
        let name = "RecentFindsSweepTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let long = String(repeating: "word ", count: 110)
        defaults.set(["pelicans", long, "\"", "-"].joined(separator: "\n"), forKey: RecentFinds.defaultsKey("list.1"))
        defaults.set(["\"", long].joined(separator: "\n"), forKey: RecentFinds.defaultsKey("list.2"))
        defaults.set(long, forKey: RecentFinds.pinnedDefaultsKey("list.1"))

        RecentFinds.sweepOnce(in: defaults)

        XCTAssertEqual(defaults.string(forKey: RecentFinds.defaultsKey("list.1")), "pelicans")
        XCTAssertNil(defaults.string(forKey: RecentFinds.defaultsKey("list.2")))
        XCTAssertEqual(defaults.string(forKey: RecentFinds.pinnedDefaultsKey("list.1")), long, "pinned finds stay")

        // Once: a find kept after isn't swept again.
        defaults.set(long, forKey: RecentFinds.defaultsKey("list.3"))
        RecentFinds.sweepOnce(in: defaults)
        XCTAssertEqual(defaults.string(forKey: RecentFinds.defaultsKey("list.3")), long)
    }
}
