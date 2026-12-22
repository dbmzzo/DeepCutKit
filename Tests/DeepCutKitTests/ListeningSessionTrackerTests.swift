// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ListeningSessionTrackerTests: XCTestCase {
    func testASnapshotLeavesTheSessionRunningAndSurvivesEncoding() throws {
        var tracker = ListeningSessionTracker()
        XCTAssertNil(tracker.snapshot())
        tracker.startIfNeeded(episodeID: 7)
        tracker.registerSkip(delta: 30)
        tracker.recordPosition(10, rate: 1)
        tracker.recordPosition(12, rate: 1)
        let started = try XCTUnwrap(tracker.startedAt)

        let snapshot = try XCTUnwrap(tracker.snapshot(endedAt: started.addingTimeInterval(40)))
        XCTAssertTrue(tracker.isActive, "a checkpoint doesn't end the session")
        XCTAssertEqual(snapshot.episodeID, 7)
        XCTAssertEqual(snapshot.listenedSeconds, 40, accuracy: 0.001)
        XCTAssertEqual(snapshot.forwardSkipCount, 1)

        // What the player saves as it goes, and records at the next launch if it was killed.
        let restored = try JSONDecoder().decode(
            ListeningSessionTracker.Snapshot.self, from: JSONEncoder().encode(snapshot)
        )
        XCTAssertEqual(restored.episodeID, 7)
        XCTAssertEqual(restored.listenedSeconds, 40, accuracy: 0.001)
        XCTAssertEqual(restored.heardRanges, snapshot.heardRanges)
    }

    func testStartIfNeededIsIdempotentForSameEpisode() {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 42)
        let firstStart = tracker.startedAt
        XCTAssertNotNil(firstStart)
        XCTAssertEqual(tracker.episodeID, 42)

        tracker.startIfNeeded(episodeID: 42)
        XCTAssertEqual(tracker.startedAt, firstStart, "Re-entering the same episode should not reset the start time")
        XCTAssertEqual(tracker.episodeID, 42)
    }

    func testStartIfNeededResetsForDifferentEpisode() {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 1)
        let firstStart = try? XCTUnwrap(tracker.startedAt)

        // Bump skip counters before the swap so we can assert they reset.
        tracker.registerSkip(delta: 30)
        tracker.registerSkip(delta: -15)
        XCTAssertEqual(tracker.forwardSkipCount, 1)
        XCTAssertEqual(tracker.backwardSkipCount, 1)

        tracker.startIfNeeded(episodeID: 2)
        XCTAssertEqual(tracker.episodeID, 2)
        XCTAssertNotEqual(tracker.startedAt, firstStart)
        XCTAssertEqual(tracker.forwardSkipCount, 0)
        XCTAssertEqual(tracker.backwardSkipCount, 0)
    }

    func testRegisterSkipBeforeSessionStartsIsIgnored() {
        var tracker = ListeningSessionTracker()
        tracker.registerSkip(delta: 30)
        tracker.registerSkip(delta: -15)
        XCTAssertEqual(tracker.forwardSkipCount, 0)
        XCTAssertEqual(tracker.backwardSkipCount, 0)
    }

    func testRegisterSkipBucketsByDirection() {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 1)
        tracker.registerSkip(delta: 30)
        tracker.registerSkip(delta: 30)
        tracker.registerSkip(delta: -15)
        tracker.registerSkip(delta: 0) // Zero delta should be ignored.

        XCTAssertEqual(tracker.forwardSkipCount, 2)
        XCTAssertEqual(tracker.backwardSkipCount, 1)
    }

    func testEndIfActiveReturnsSnapshotAndClearsState() throws {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 99)
        tracker.registerSkip(delta: 30)

        let snapshot = try XCTUnwrap(tracker.endIfActive())
        XCTAssertEqual(snapshot.episodeID, 99)
        XCTAssertEqual(snapshot.forwardSkipCount, 1)
        XCTAssertEqual(snapshot.backwardSkipCount, 0)
        XCTAssertGreaterThanOrEqual(snapshot.listenedSeconds, 0)
        XCTAssertGreaterThanOrEqual(snapshot.endedAt, snapshot.startedAt)

        XCTAssertNil(tracker.startedAt)
        XCTAssertNil(tracker.episodeID)
        XCTAssertEqual(tracker.forwardSkipCount, 0)
        XCTAssertEqual(tracker.backwardSkipCount, 0)
        XCTAssertFalse(tracker.isActive)
    }

    func testEndIfActiveReturnsNilWhenNoSessionRunning() {
        var tracker = ListeningSessionTracker()
        XCTAssertNil(tracker.endIfActive())
    }

    func testListenedSecondsIsClampedToZero() {
        // Listened seconds is computed from `Date()` differences, so it should always be non-negative.
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 7)
        let snapshot = tracker.endIfActive()
        XCTAssertEqual(snapshot?.episodeID, 7)
        XCTAssertGreaterThanOrEqual(snapshot?.listenedSeconds ?? -1, 0)
    }

    func testContinuousTicksExtendOneRangeAndAJumpStartsAnother() {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 7)
        for second in stride(from: 100.0, through: 160.0, by: 1.5) {
            tracker.recordPosition(second, rate: 1.5)
        }
        // A 30-second skip forward, then more listening.
        for second in stride(from: 190.0, through: 220.0, by: 1.0) {
            tracker.recordPosition(second, rate: 1)
        }

        let ranges = tracker.endIfActive()?.heardRanges
        XCTAssertEqual(ranges, [
            HeardRange(start: 100, end: 160),
            HeardRange(start: 190, end: 220)
        ])
    }

    func testBackwardSkipStartsANewRangeAndSliversAreDropped() {
        var tracker = ListeningSessionTracker()
        tracker.startIfNeeded(episodeID: 7)
        tracker.recordPosition(0, rate: 1)  // pre-seek tick before the saved spot loads
        for second in stride(from: 300.0, through: 330.0, by: 1.0) {
            tracker.recordPosition(second, rate: 1)
        }
        for second in stride(from: 315.0, through: 340.0, by: 1.0) {
            tracker.recordPosition(second, rate: 1)
        }

        let ranges = tracker.endIfActive()?.heardRanges
        XCTAssertEqual(ranges, [
            HeardRange(start: 300, end: 330),
            HeardRange(start: 315, end: 340)
        ])
    }

    func testPositionsAreIgnoredWithoutASession() {
        var tracker = ListeningSessionTracker()
        tracker.recordPosition(50, rate: 1)
        XCTAssertTrue(tracker.heardRanges.isEmpty)
    }

    func testHeardRangeUnionMergesOverlapsAndNearNeighbours() {
        let merged = HeardRange.union([
            HeardRange(start: 315, end: 340),
            HeardRange(start: 0, end: 10),
            HeardRange(start: 300, end: 330),
            HeardRange(start: 10.5, end: 20)
        ])
        XCTAssertEqual(merged, [HeardRange(start: 0, end: 20), HeardRange(start: 300, end: 340)])
        XCTAssertEqual(HeardRange.totalLength(of: merged), 60, accuracy: 0.001)
    }

    func testHeardRangeTextRoundTripsAndSkipsMalformedPairs() {
        let ranges = [HeardRange(start: 12, end: 340.5), HeardRange(start: 400, end: 912.26)]
        let encoded = HeardRange.encode(ranges)
        XCTAssertEqual(encoded, "12.0-340.5,400.0-912.3")
        XCTAssertEqual(HeardRange.decode(encoded), [
            HeardRange(start: 12, end: 340.5),
            HeardRange(start: 400, end: 912.3)
        ])
        XCTAssertEqual(HeardRange.decode("5-1,abc,20-30"), [HeardRange(start: 20, end: 30)])
        XCTAssertNil(HeardRange.encode([]))
    }
}
