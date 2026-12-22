// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ContinuePlaybackTests: XCTestCase {
    func testStoredValuesReadAsTheThreeChoices() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ContinuePlaybackTests-\(UUID().uuidString)"))
        let key = SyncedSettings.Key.continuesToNextEpisode
        XCTAssertEqual(ContinuePlayback.current(in: defaults), .off)
        // The old switch's "on" is All Episodes; its "off" is Off.
        defaults.set(true, forKey: key)
        XCTAssertEqual(ContinuePlayback.current(in: defaults), .allEpisodes)
        defaults.set(false, forKey: key)
        XCTAssertEqual(ContinuePlayback.current(in: defaults), .off)
        defaults.set(ContinuePlayback.upNextOnly.rawValue, forKey: key)
        XCTAssertEqual(ContinuePlayback.current(in: defaults), .upNextOnly)
        defaults.set(99, forKey: key)
        XCTAssertEqual(ContinuePlayback.current(in: defaults), .off)
    }
}
