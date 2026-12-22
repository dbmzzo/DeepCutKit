// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class PlaybackFailureTests: XCTestCase {
    /// AVFoundation reports its own error with the network error underneath; the description has
    /// to come from the network error, which is the one that says what actually went wrong.
    func testDescribesTheUnderlyingNetworkErrorInsideAnAVFoundationError() {
        let network = NSError(
            domain: NSURLErrorDomain,
            code: URLError.cannotFindHost.rawValue,
            userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://www.tracker.test/pts/redirect.mp3/x")!]
        )
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: network])

        let message = PlaybackFailure.describe(wrapped)

        XCTAssertTrue(message.contains("www.tracker.test"), message)
        XCTAssertTrue(message.contains("blocking"), message)
    }

    func testATimeoutSaysToTryAgain() {
        let network = NSError(
            domain: NSURLErrorDomain,
            code: URLError.timedOut.rawValue,
            userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "https://media.example.com/a.mp3")!]
        )
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: network])
        XCTAssertEqual(PlaybackFailure.describe(wrapped), "The server took too long. Try again.")
        XCTAssertTrue(PlaybackFailure(episodeTitle: "A", error: wrapped).canRetry)
        XCTAssertFalse(PlaybackFailure.removedByPublisher(episodeTitle: "A").canRetry)
    }

    func testOfflineIsSaidPlainly() {
        let error = URLError(.notConnectedToInternet)
        XCTAssertEqual(PlaybackFailure.describe(error), "You’re not connected to the internet.")
    }

    /// AVFoundation's own words ("Operation Stopped") say nothing useful, so an error with no
    /// network error inside gets a plain sentence instead.
    func testFallsBackToAPlainMessageWhenNoNetworkErrorIsInside() {
        let error = NSError(domain: "Other", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation Stopped"])
        XCTAssertEqual(PlaybackFailure.describe(error), "This episode’s audio couldn’t be played.")
    }

    func testMissingErrorStillGivesAMessage() {
        XCTAssertFalse(PlaybackFailure.describe(nil).isEmpty)
    }

    // MARK: - Server rejection

    func testA404FromTheServerIsARejection() {
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [
            NSUnderlyingErrorKey: NSError(domain: "CoreMediaErrorDomain", code: -12938),
        ])
        XCTAssertTrue(PlaybackFailure.isServerRejection(wrapped))
    }

    func testAMissingFileIsARejection() {
        XCTAssertTrue(PlaybackFailure.isServerRejection(URLError(.fileDoesNotExist)))
    }

    /// The network failing to reach the server is not the link's fault; a fresh link won't help.
    func testNetworkFailuresAreNotRejections() {
        XCTAssertFalse(PlaybackFailure.isServerRejection(URLError(.notConnectedToInternet)))
        XCTAssertFalse(PlaybackFailure.isServerRejection(URLError(.cannotFindHost)))
        XCTAssertFalse(PlaybackFailure.isServerRejection(URLError(.timedOut)))
        XCTAssertFalse(PlaybackFailure.isServerRejection(nil))
    }
}
