// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

final class BidiIsolationTests: XCTestCase {
    /// A line of "Name: reason" whose name is right to left starts in the
    /// interface's direction, so it doesn't read "أ. سامر الوزيمي :Not found". A line whose
    /// name is left to right is left as it is.
    func testALineStartingWithARightToLeftNameKeepsTheInterfacesDirection() throws {
        let summary = FailedFeed.summary([
            FailedFeed(url: "https://a", title: "أ. سامر الوزيمي", reason: "Not found"),
            FailedFeed(url: "https://b", title: "Alpha", reason: "Not found"),
        ])
        let lines = summary.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].hasPrefix("\u{200E}"), "Starts left to right, as English does")
        XCTAssertTrue(lines[0].contains("Not found"))
        XCTAssertFalse(lines[1].hasPrefix("\u{200E}"), "Nothing added to a left-to-right line")
        XCTAssertEqual("Plain".inInterfaceDirection, "Plain")
    }
}
