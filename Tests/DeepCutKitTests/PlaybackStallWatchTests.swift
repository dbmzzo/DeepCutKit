// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// When a stream that is meant to be playing counts as stalled, and when it is made again.
final class PlaybackStallWatchTests: XCTestCase {
    private let start = ContinuousClock.now

    /// Looks once a second from `from` to `through`, the audio standing at `position`.
    private func stand(
        _ watch: inout PlaybackStallWatch, at position: Double, from: Int, through: Int
    ) -> [PlaybackStallWatch.Verdict] {
        (from ... through).map { watch.sample(position: position, at: start + .seconds($0)) }
    }

    func testAudioThatMovesIsNeverStalled() {
        var watch = PlaybackStallWatch()
        for second in 0 ..< 120 {
            // At half speed, too.
            XCTAssertEqual(watch.sample(position: Double(second) * 0.5, at: start + .seconds(second)), .moving)
        }
        XCTAssertFalse(watch.isStalled)
    }

    func testAudioThatStandsTwoSecondsIsStalledAndMovingClearsIt() {
        var watch = PlaybackStallWatch()
        _ = watch.sample(position: 30, at: start)
        XCTAssertEqual(stand(&watch, at: 30, from: 1, through: 3), [.moving, .moving, .stalled])
        XCTAssertTrue(watch.isStalled)
        XCTAssertEqual(watch.sample(position: 31, at: start + .seconds(4)), .moving)
        XCTAssertFalse(watch.isStalled)
    }

    func testAStalledStreamIsMadeAgainAtGrowingWaitsThenGivenUp() {
        var watch = PlaybackStallWatch()
        _ = watch.sample(position: 30, at: start)
        // Standing is first seen at second 1; each wait is counted from the try before.
        let verdicts = stand(&watch, at: 30, from: 1, through: 320)
        let rebuilds = verdicts.indices.filter { verdicts[$0] == .rebuild }.map { $0 + 1 }
        XCTAssertEqual(rebuilds, [11, 31, 71, 131, 191, 251])
        XCTAssertEqual(verdicts.firstIndex(of: .giveUp).map { $0 + 1 }, 311)
        // Between tries it is one stall: the spinner doesn't drop.
        XCTAssertFalse(verdicts[3...].contains(.moving))
    }

    /// A stream made again starts at nought and is seeked back to where it stood: neither is
    /// the audio moving, or the waits would start over with every try.
    func testARebuiltStreamComingBackToItsPlaceHasNotMoved() {
        var watch = PlaybackStallWatch()
        _ = watch.sample(position: 30, at: start)
        XCTAssertEqual(stand(&watch, at: 30, from: 1, through: 11).last, .rebuild)
        XCTAssertEqual(watch.sample(position: 0, at: start + .seconds(12)), .stalled)
        XCTAssertEqual(watch.sample(position: 30, at: start + .seconds(13)), .stalled)
        XCTAssertEqual(stand(&watch, at: 30, from: 14, through: 31).last, .rebuild)
        // Moving on from there ends it, and the next stall starts from the first wait.
        XCTAssertEqual(watch.sample(position: 31, at: start + .seconds(32)), .moving)
        XCTAssertEqual(stand(&watch, at: 31, from: 33, through: 43).last, .rebuild)
    }

    /// The app is suspended while nothing sounds: on waking, the time away counts, and one
    /// try is made, not all of them.
    func testALongGapIsOneTry() {
        var watch = PlaybackStallWatch()
        _ = watch.sample(position: 30, at: start)
        _ = watch.sample(position: 30, at: start + .seconds(1))
        XCTAssertEqual(watch.sample(position: 30, at: start + .seconds(3600)), .rebuild)
        XCTAssertEqual(watch.sample(position: 30, at: start + .seconds(3601)), .stalled)
    }

    func testALostSignalIsAConnectionFailureAndARefusalIsNot() {
        let lost = NSError(domain: AVFoundationErrorDomainName, code: -11800, userInfo: [
            NSUnderlyingErrorKey: URLError(.networkConnectionLost) as NSError,
        ])
        XCTAssertTrue(PlaybackFailure.isConnectionFailure(lost))
        XCTAssertTrue(PlaybackFailure.isConnectionFailure(URLError(.timedOut)))
        XCTAssertFalse(PlaybackFailure.isConnectionFailure(URLError(.fileDoesNotExist)))
        XCTAssertFalse(PlaybackFailure.isConnectionFailure(NSError(domain: "CoreMediaErrorDomain", code: -12938)))
        XCTAssertFalse(PlaybackFailure.isConnectionFailure(nil))
    }
}

private let AVFoundationErrorDomainName = "AVFoundationErrorDomain"
