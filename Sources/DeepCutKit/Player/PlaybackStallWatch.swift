// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Decides, from where the audio stands each second, whether a stream that is meant to be
/// playing has stopped, and when to give it a new connection. AVPlayer isn't asked: on a
/// weak signal it can say it is playing over audio that isn't moving, or wait for good on a
/// connection that died when the phone changed towers. The player does the rebuilding; this
/// only keeps time.
struct PlaybackStallWatch: Sendable {
    enum Verdict: Equatable, Sendable {
        /// The audio has moved since the last look, or hasn't stood still long enough to say.
        case moving
        /// Standing still: the spinner's.
        case stalled
        /// Still standing, and long enough that the stream is worth making again.
        case rebuild
        /// Made again as often as is worth it: a failure to report.
        case giveUp
    }

    /// How long the audio may stand before it counts as stalled.
    static let stallAfter: Duration = .seconds(2)
    /// How long each try is given before the next, counted from the one before.
    static let rebuildAfter: [Duration] = [
        .seconds(10), .seconds(20), .seconds(40), .seconds(60), .seconds(60), .seconds(60),
    ]
    /// How long the last try is given.
    static let giveUpAfter: Duration = .seconds(60)
    /// How far the time has to go on to count as moved: under it is a seek settling.
    private static let step = 0.05

    /// The furthest the audio has been seen. A rebuilt stream starts at nought and is seeked
    /// back to here, neither of which is the audio moving.
    private var furthest: Double?
    private var stoodSince: ContinuousClock.Instant?
    private var rebuilds = 0

    init() {}

    /// Whether the audio was standing still at the last look.
    var isStalled: Bool {
        lastVerdict != .moving
    }

    private var lastVerdict: Verdict = .moving

    /// Forgets everything: a pause, a seek, another episode.
    mutating func reset() {
        self = PlaybackStallWatch()
    }

    /// A look at where the audio is. Call about once a second while play is asked for.
    mutating func sample(position: Double, at now: ContinuousClock.Instant) -> Verdict {
        lastVerdict = verdict(position: position, at: now)
        return lastVerdict
    }

    private mutating func verdict(position: Double, at now: ContinuousClock.Instant) -> Verdict {
        guard let furthest else {
            self.furthest = position
            return .moving
        }
        if position > furthest + Self.step {
            self.furthest = position
            stoodSince = nil
            rebuilds = 0
            return .moving
        }
        guard let stoodSince else {
            self.stoodSince = now
            return .moving
        }
        let stood = now - stoodSince
        if rebuilds < Self.rebuildAfter.count {
            if stood >= Self.rebuildAfter[rebuilds] {
                rebuilds += 1
                self.stoodSince = now
                return .rebuild
            }
        } else if stood >= Self.giveUpAfter {
            return .giveUp
        }
        // After a rebuild the count starts over, but it is the same stall.
        return rebuilds > 0 || stood >= Self.stallAfter ? .stalled : .moving
    }
}
