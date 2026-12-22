// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import DeepCutKit

/// What a feed may hand the library, and which addresses are kept from leaving it.
final class InputBoundsTests: XCTestCase {
    func testTitlesAreCappedAtAThousandCharacters() throws {
        let long = String(repeating: "A", count: 300_000)
        let xml = """
        <?xml version="1.0"?>
        <rss version="2.0"><channel><title>\(long)</title>
        <item><guid>1</guid><title>\(long)</title><enclosure url="https://example.com/1.mp3" type="audio/mpeg"/></item>
        </channel></rss>
        """
        let feed = try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(feed.title.count, 1_000)
        XCTAssertEqual(feed.episodes.first?.title.count, 1_000)
    }

    func testAnAddressWithATokenInItsPathLooksPrivate() {
        let tokens = [
            "https://news.example.com/feed/podcast/123456/private/3f2a9c1e-7b4d-4e8a-9c2f-1a2b3c4d5e6f.rss",
            "https://feeds.example.com/episodes/aB3dE5fG7hJ9kL1mN3pQ5rS7tU9v",
            "https://example.com/feeds/0123456789abcdef0123456789abcdef/audio.mp3",
        ]
        for token in tokens {
            XCTAssertTrue(URL(string: token)!.looksPrivate, token)
        }
        let names = [
            "https://example.com/podcasts/the-very-long-name-of-a-show/episode-2024-11-30.mp3",
            "https://audio.example.com/ABC1234567890.mp3",
            "https://example.com/feeds/somewhatlongwordwithoutanydigits.xml",
            "https://example.com/2024/11/30/episode-123.mp3",
        ]
        for name in names {
            XCTAssertFalse(URL(string: name)!.looksPrivate, name)
        }
    }
}
