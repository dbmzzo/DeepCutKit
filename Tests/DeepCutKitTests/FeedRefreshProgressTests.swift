// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

@testable import DeepCutKit
import XCTest

/// What pull to refresh's ring is drawn from.
@MainActor
final class FeedRefreshProgressTests: XCTestCase {
    /// Feeds land out of order. The arc goes only as far as the line of covers has walked, so it
    /// isn't full while the line still has shows to go.
    func testTheArcGoesOnlyAsFarAsTheLine() {
        let progress = FeedRefreshProgress()
        let run = progress.begin((1 ... 4).map { FeedRefreshProgress.Show(id: $0, artworkURL: nil) })

        // Every feed but the first is in: counted whole it is three quarters, but the line is
        // still waiting on the first show.
        for id: Int64 in [2, 3, 4] {
            progress.finish(id, in: run)
        }
        XCTAssertEqual(progress.fraction, 0.75)
        XCTAssertEqual(progress.focusIndex, 0)
        XCTAssertEqual(progress.fraction(through: 0), 0)

        // The first lands; the line hasn't moved yet, and the arc takes in the cover in the ring.
        progress.finish(1, in: run)
        progress.end(run)
        XCTAssertEqual(progress.fraction, 1)
        XCTAssertEqual(progress.fraction(through: 0), 0.25)
        XCTAssertEqual(progress.fraction(through: 2), 0.75)
        // Whole only with the line on the last show.
        XCTAssertEqual(progress.fraction(through: 3), 1)
        XCTAssertEqual(progress.fraction(through: 9), 1)
    }

    func testAShowStillOutIsNotCounted() {
        let progress = FeedRefreshProgress()
        let run = progress.begin((1 ... 4).map { FeedRefreshProgress.Show(id: $0, artworkURL: nil) })
        progress.finish(1, in: run)
        progress.finish(2, in: run)
        progress.finish(4, in: run)
        progress.end(run)
        // A run that stopped with the third show out ends with the line on it, short of whole.
        XCTAssertEqual(progress.focusIndex, 2)
        XCTAssertEqual(progress.fraction(through: progress.focusIndex), 0.5)
        XCTAssertEqual(FeedRefreshProgress().fraction(through: 0), 0)
    }
}
