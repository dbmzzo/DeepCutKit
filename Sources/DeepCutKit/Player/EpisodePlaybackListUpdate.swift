// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// An episode as the player last wrote it, numbered so a list can tell a new write from one
/// it has already taken.
public struct EpisodePlaybackListUpdate: Equatable, Sendable {
    let sequence: UInt64
    public let episode: PodcastEpisode

    public init(sequence: UInt64, episode: PodcastEpisode) {
        self.sequence = sequence
        self.episode = episode
    }
}
