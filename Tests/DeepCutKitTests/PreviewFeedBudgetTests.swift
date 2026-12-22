// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Feeds of shows not followed are kept parsed for going back to them, three at most and no
/// more than a budget of text between them: three large feeds held at once could get the app
/// stopped. The one in use is always kept, however large.
final class PreviewFeedBudgetTests: XCTestCase {
    private func feed(notes: Int) -> ParsedFeed {
        ParsedFeed(title: "", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(
                guid: "g", title: "", description: String(repeating: "a", count: notes), audioURL: "",
                publishedAt: Date(timeIntervalSince1970: 0), duration: nil, artworkURL: nil
            ),
        ])
    }

    func testOlderFeedsGoOnceTheTextPassesTheBudget() {
        let feeds = [("c", feed(notes: 600)), ("b", feed(notes: 300)), ("a", feed(notes: 300))]
        XCTAssertEqual(PodcastRepository.trimmedPreviews(feeds, budget: 1_000).map(\.key), ["c", "b"])
        XCTAssertEqual(PodcastRepository.trimmedPreviews(feeds, budget: 2_000).map(\.key), ["c", "b", "a"])
        XCTAssertEqual(PodcastRepository.trimmedPreviews(feeds, kept: 2, budget: 2_000).map(\.key), ["c", "b"])
        // The newest stays though it alone is over.
        XCTAssertEqual(PodcastRepository.trimmedPreviews(feeds, budget: 100).map(\.key), ["c"])
    }
}
