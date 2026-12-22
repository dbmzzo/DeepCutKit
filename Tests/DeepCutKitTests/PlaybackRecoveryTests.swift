// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

#if DEBUG
/// What the player tries when an episode's audio fails, each try once per episode.
final class PlaybackRecoveryTests: XCTestCase {
    private func makeRecovery() throws -> PlaybackRecovery {
        let database = try PodcastDatabase(preview: ())
        return PlaybackRecovery(repository: PodcastRepository(database: database))
    }

    private let downloadedFile = URL(fileURLWithPath: "/tmp/episode-1.mp3")
    private let stream = URL(string: "https://example.com/ep1.mp3")!
    private let rejection = URLError(.fileDoesNotExist)
    private let offline = URLError(.notConnectedToInternet)

    /// A download that won't play is dropped for the stream, but a stream that fails too is
    /// reported rather than dropped again.
    func testABrokenDownloadIsDroppedForTheStreamOnce() throws {
        var recovery = try makeRecovery()
        let episode = PodcastEpisode.previewUnplayed

        guard case .streamInstead = recovery.decide(for: episode, playing: downloadedFile, error: nil, wasRequested: true) else {
            return XCTFail("The stream should be tried first")
        }
        guard case .report = recovery.decide(for: episode, playing: downloadedFile, error: nil, wasRequested: true) else {
            return XCTFail("A second failure of the same episode is reported")
        }
    }

    /// A link the server turns down is fetched again once; once audio has played, a later
    /// rejection earns another fetch.
    func testARejectedLinkIsRefreshedOncePerStart() throws {
        var recovery = try makeRecovery()
        let episode = PodcastEpisode.previewUnplayed

        guard case .refreshLink = recovery.decide(for: episode, playing: stream, error: rejection, wasRequested: true) else {
            return XCTFail("A rejected link is worth one refresh")
        }
        guard case .report = recovery.decide(for: episode, playing: stream, error: rejection, wasRequested: true) else {
            return XCTFail("A second rejection is reported instead of looping")
        }

        recovery.audioDidPlay()
        guard case .refreshLink = recovery.decide(for: episode, playing: stream, error: rejection, wasRequested: true) else {
            return XCTFail("After playing, a stale link is worth a refresh again")
        }
    }

    /// The network failing to reach the server is not the link's fault; a fresh link won't help.
    func testANetworkFailureIsReported() throws {
        var recovery = try makeRecovery()
        guard case .report = recovery.decide(for: .previewUnplayed, playing: stream, error: offline, wasRequested: true) else {
            return XCTFail("Nothing to try for a network failure")
        }
    }

    /// An audition has no row to refresh or download to drop: it's reported as it is.
    func testAnAuditionIsReportedAsItIs() throws {
        var recovery = try makeRecovery()
        var audition = PodcastEpisode.previewUnplayed
        audition.previewFeedURL = "https://example.com/feed.rss"
        guard case .report = recovery.decide(for: audition, playing: stream, error: rejection, wasRequested: true) else {
            return XCTFail("An audition's link isn't refreshed")
        }
    }

    /// Restored at launch and never asked to play, a failure waits for a press of play.
    func testAFailureNobodyAskedForWaits() throws {
        var recovery = try makeRecovery()
        guard case .wait = recovery.decide(for: .previewUnplayed, playing: stream, error: offline, wasRequested: false) else {
            return XCTFail("No alert until play is pressed")
        }
        guard case .wait = recovery.decide(for: nil, playing: nil, error: nil, wasRequested: false) else {
            return XCTFail("Nothing loaded, nothing asked for")
        }
    }
}
#endif
