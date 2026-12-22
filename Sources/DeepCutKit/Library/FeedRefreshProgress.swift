// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// How far a refresh of the library's feeds has got, for the ring that stands where pull to
/// refresh's spinner did (`RefreshRing`). The repository reports to it as each feed lands; the
/// ring reads it. One run at a time: a run begun while another is out replaces it, and the
/// older one's reports are dropped by their `Run`.
@MainActor
@Observable
public final class FeedRefreshProgress {
    public static let shared = FeedRefreshProgress()

    public struct Show: Identifiable, Equatable, Sendable {
        public let id: Int64
        public let artworkURL: String?

        public init(id: Int64, artworkURL: String?) {
            self.id = id
            self.artworkURL = artworkURL
        }
    }

    /// A run's token, so a run that has been replaced can't move the one that replaced it.
    public struct Run: Equatable, Sendable {
        fileprivate let id = UUID()

        public init() {
        }
    }

    /// The shows being checked, in the order their feeds are asked for.
    public private(set) var shows: [Show] = []
    public private(set) var finished: Set<Int64> = []
    public private(set) var isRunning = false
    /// When the last run began and ended, so a ring opened afterwards can tell it from its own.
    public private(set) var startedAt: Date?
    public private(set) var endedAt: Date?
    @ObservationIgnored private var current: Run?

    /// The share of the shows that have been checked, 0 to 1.
    public var fraction: Double {
        shows.isEmpty ? 0 : Double(finished.count) / Double(shows.count)
    }

    /// The share of the shows checked, counting only as far as the show at `index` in the order
    /// asked, that show included. The ring's arc, drawn from where its line of covers stands
    /// rather than from every feed that has landed: feeds land out of order, and counted whole
    /// the arc was full while the line still had shows to walk. Whole only
    /// once the line is on the last show and every feed is in.
    public func fraction(through index: Int) -> Double {
        guard !shows.isEmpty, index >= 0 else { return 0 }
        let checked = shows[...min(index, shows.count - 1)].count { finished.contains($0.id) }
        return Double(checked) / Double(shows.count)
    }

    /// The show the run is waiting on: the first, in the order asked, not yet checked. Several
    /// feeds are out at once, and this is the oldest of them; once all are in, the last show.
    public var focusIndex: Int {
        guard !shows.isEmpty else { return 0 }
        return shows.firstIndex { !finished.contains($0.id) } ?? shows.count - 1
    }

    func begin(_ shows: [Show]) -> Run {
        let run = Run()
        current = run
        self.shows = shows
        finished = []
        isRunning = true
        startedAt = .now
        endedAt = nil
        return run
    }

    public func finish(_ showID: Int64, in run: Run) {
        guard run == current else { return }
        finished.insert(showID)
    }

    /// The run is over, however it ended. Its shows stay, so the ring keeps showing what it got
    /// to while the pull's space closes.
    public func end(_ run: Run) {
        guard run == current else { return }
        isRunning = false
        endedAt = .now
    }
}

extension FeedRefreshProgress.Show {
    public init(_ show: PodcastShow) {
        self.init(id: show.id, artworkURL: show.artworkURL)
    }
}
