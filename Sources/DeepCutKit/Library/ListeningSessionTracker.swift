// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Per-episode listening session bookkeeping: start/end timestamps, skip counters, and the
/// stretches of the episode that played.
/// Pure value type — owned by `PlayerController` and persisted via `PodcastRepository`
/// when a session ends.
struct ListeningSessionTracker: Sendable {
    struct Snapshot: Sendable, Codable {
        let episodeID: Int64
        let startedAt: Date
        let endedAt: Date
        let listenedSeconds: TimeInterval
        let forwardSkipCount: Int
        let backwardSkipCount: Int
        let heardRanges: [HeardRange]

        init(
            episodeID: Int64,
            startedAt: Date,
            endedAt: Date,
            listenedSeconds: TimeInterval,
            forwardSkipCount: Int,
            backwardSkipCount: Int,
            heardRanges: [HeardRange]
        ) {
            self.episodeID = episodeID
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.listenedSeconds = listenedSeconds
            self.forwardSkipCount = forwardSkipCount
            self.backwardSkipCount = backwardSkipCount
            self.heardRanges = heardRanges
        }
    }

    private(set) var startedAt: Date?
    private(set) var episodeID: Int64?
    private(set) var forwardSkipCount = 0
    private(set) var backwardSkipCount = 0
    private(set) var heardRanges: [HeardRange] = []
    private var lastPosition: TimeInterval?

    init() {}

    var isActive: Bool { startedAt != nil }

    /// Idempotent: re-entering the same episode keeps the existing session and counters.
    mutating func startIfNeeded(episodeID: Int64) {
        if startedAt != nil, self.episodeID == episodeID {
            return
        }
        startedAt = Date()
        self.episodeID = episodeID
        forwardSkipCount = 0
        backwardSkipCount = 0
        heardRanges = []
        lastPosition = nil
    }

    /// Fed the playhead on each player tick while playing. A tick that follows on from the last
    /// one extends the current range; anything else (a skip, a scrub, a resume elsewhere) starts a
    /// new one. "Follows on" allows for the tick interval at the playback rate, plus slack for a
    /// late tick.
    mutating func recordPosition(_ position: TimeInterval, rate: Double) {
        guard startedAt != nil, position.isFinite, position >= 0 else { return }

        let maximumStep = max(rate, 1) * 3
        if let lastPosition,
           !heardRanges.isEmpty,
           position >= lastPosition,
           position - lastPosition <= maximumStep {
            heardRanges[heardRanges.count - 1].end = position
        } else {
            heardRanges.append(HeardRange(start: position, end: position))
        }
        lastPosition = position
    }

    mutating func registerSkip(delta: Double) {
        guard startedAt != nil else { return }
        if delta > 0 {
            forwardSkipCount += 1
        } else if delta < 0 {
            backwardSkipCount += 1
        }
    }

    /// The session so far, left running: what would be recorded if it ended now.
    func snapshot(endedAt: Date = Date()) -> Snapshot? {
        guard let startedAt, let episodeID else {
            return nil
        }
        return Snapshot(
            episodeID: episodeID,
            startedAt: startedAt,
            endedAt: endedAt,
            listenedSeconds: max(0, endedAt.timeIntervalSince(startedAt)),
            forwardSkipCount: forwardSkipCount,
            backwardSkipCount: backwardSkipCount,
            // A tick or two before a jump leaves a sliver; it isn't listening.
            heardRanges: heardRanges.filter { $0.length >= 1 }
        )
    }

    /// Returns a snapshot if a session was active, then clears state.
    mutating func endIfActive() -> Snapshot? {
        guard let snapshot = snapshot() else {
            return nil
        }

        self.startedAt = nil
        self.episodeID = nil
        forwardSkipCount = 0
        backwardSkipCount = 0
        heardRanges = []
        lastPosition = nil

        return snapshot
    }
}
