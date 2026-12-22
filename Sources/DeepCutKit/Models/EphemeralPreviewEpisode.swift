// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Builds the ``PodcastEpisode`` an episode drawn from a feed is until it has a row: one of a
/// show that isn't followed, of which nothing is kept yet. Keeping anything of it (playing
/// it, a saved mark, a list, a download, Up Next, a bookmark) makes its row
/// (``PodcastDatabase/keepEpisode(_:)``), and the row's episode stands in its place from then.
///
/// Ids are **negative** and derived from the feed URL and episode GUID. SQLite rowids are
/// always positive, so such an id can never collide with — or be mistaken for — a row's
/// (``PodcastEpisode/isPreview``). Deriving rather than randomising also means the same
/// episode keeps one identity for as long as its feed's page is open, so re-tapping a row
/// resumes it instead of starting a second playback of the same audio.
public enum EphemeralPreviewEpisode: Sendable {
    public static func make(
        feedURL: String,
        guid: String,
        title: String,
        showTitle: String,
        episodeDescription: String,
        audioURL: String,
        publishedAt: Date,
        duration: TimeInterval?,
        episodeArtworkURL: String?,
        showArtworkURL: String?,
        resumePosition: Double
    ) -> PodcastEpisode {
        PodcastEpisode(
            id: identifier(feedURL: feedURL, episodeGUID: guid),
            showID: showIdentifier(feedURL: feedURL),
            guid: guid,
            title: title,
            showTitle: showTitle,
            episodeDescription: episodeDescription,
            audioURL: audioURL,
            publishedAt: publishedAt,
            duration: duration,
            state: EpisodeListenState(
                positionSeconds: max(0, resumePosition),
                isPlayed: false,
                playCount: 0,
                // One of these is only ever built in order to play it, and Recently Played
                // orders on this — leaving it nil would have the list drop the row the instant
                // playback started.
                lastPlayedAt: Date()
            ),
            episodeArtworkURL: episodeArtworkURL,
            showArtworkURL: showArtworkURL,
            isHidden: false,
            isSaved: false,
            previewFeedURL: feedURL
        )
    }

    /// True when an id was minted here rather than read from the database.
    public static func isEphemeral(_ episodeID: Int64) -> Bool {
        episodeID < 0
    }

    public static func identifier(feedURL: String, episodeGUID: String) -> Int64 {
        // U+0001 can't appear in a URL or a sane GUID, so it can't be forged into a
        // different (feedURL, guid) pair that hashes to the same key.
        negativeHash(of: "\(feedURL)\u{1}\(episodeGUID)")
    }

    public static func showIdentifier(feedURL: String) -> Int64 {
        negativeHash(of: feedURL)
    }

    /// FNV-1a, folded into `-1 ... -Int64.max`. Swift's own `hashValue` is seeded per
    /// process, which would hand the same episode a different id on every launch.
    private static func negativeHash(of key: String) -> Int64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }

        return -(Int64(hash % UInt64(Int64.max)) + 1)
    }
}
