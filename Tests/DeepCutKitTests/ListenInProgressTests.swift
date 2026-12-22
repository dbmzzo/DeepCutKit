// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Listening counts the listen under way, which is saved only when it ends: opened mid-episode,
/// the screen said "No Listening Yet" after the first minute and a half ever played.
final class ListenInProgressTests: XCTestCase {
    func testTheListenUnderWayIsCountedOnItsDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date(timeIntervalSince1970: 1_764_950_000)
        let live = ListeningSample(episodeID: 7, showID: 2, startedAt: now.addingTimeInterval(-90), listenedSeconds: 90, wasCompletion: false)

        let alone = ListeningSample.counting(live, into: [], dayTotals: [:], calendar: calendar)
        XCTAssertEqual(alone.samples, [live])
        XCTAssertEqual(alone.dayTotals[calendar.startOfDay(for: live.startedAt)], 90)
        let summary = ListeningSummary.make(samples: alone.samples, period: .week, dayTotals: alone.dayTotals, now: now, calendar: calendar)
        XCTAssertEqual(summary.totalSeconds, 90)
        XCTAssertEqual(summary.episodeCount, 1)
        XCTAssertEqual(summary.finishedCount, 0)

        let day = calendar.startOfDay(for: live.startedAt)
        let withSaved = ListeningSample.counting(live, into: [], dayTotals: [day: 600], calendar: calendar)
        XCTAssertEqual(withSaved.dayTotals[day], 690)

        let nothing = ListeningSample.counting(nil, into: [], dayTotals: [day: 600], calendar: calendar)
        XCTAssertEqual(nothing.dayTotals[day], 600)
        XCTAssertTrue(nothing.samples.isEmpty)
    }
}
