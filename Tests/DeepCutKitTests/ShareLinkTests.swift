// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class ShareLinkTests: XCTestCase {
    private let feedURL = URL(string: "https://example.com/feed.rss")!

    /// The channel's `<link>` is the show's website; the one inside `<image>` and the
    /// `atom:link` self-reference are not. Each item's `<link>` is its web page.
    func testParserReadsChannelAndItemLinksButNotImageOrAtomLinks() throws {
        let xml = """
        <?xml version="1.0"?>
        <rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom">
          <channel>
            <atom:link href="https://example.com/feed.rss" rel="self" type="application/rss+xml"/>
            <title>Show</title>
            <image>
              <url>https://example.com/art.jpg</url>
              <link>https://example.com/image-link</link>
            </image>
            <link>https://example.com/show</link>
            <item>
              <title>With page</title>
              <guid>a</guid>
              <link>https://example.com/episodes/a</link>
              <enclosure url="https://cdn.example.com/a.mp3" type="audio/mpeg"/>
            </item>
            <item>
              <title>Without page</title>
              <guid>b</guid>
              <link>not a web address</link>
              <enclosure url="https://cdn.example.com/b.mp3" type="audio/mpeg"/>
            </item>
          </channel>
        </rss>
        """

        let feed = try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: feedURL)

        XCTAssertEqual(feed.websiteURL, "https://example.com/show")
        let links = Dictionary(uniqueKeysWithValues: feed.episodes.map { ($0.guid, $0.linkURL) })
        XCTAssertEqual(links["a"], "https://example.com/episodes/a")
        XCTAssertEqual(links["b"], .some(nil))
    }

    /// A Podcasting 2.0 live item announced ahead of the channel's own title keeps its title,
    /// description and enclosure to itself: BOATS Unplugged was renamed after a live show.
    func testLiveItemDoesNotRenameTheShowOrBecomeAnEpisode() throws {
        let xml = """
        <?xml version="1.0"?>
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <podcast:liveItem status="live" start="2026-10-31T12:00:00Z">
              <title>Harbor’s Hidden Upgrades | DOUBLE DIP DAY</title>
              <description>Live now.</description>
              <guid>live-1</guid>
              <enclosure url="https://live.example.com/stream.mp3" type="audio/mpeg"/>
            </podcast:liveItem>
            <title>BOATS Unplugged</title>
            <description>Weekly boats talk.</description>
            <item>
              <title>Episode 1</title>
              <guid>a</guid>
              <enclosure url="https://cdn.example.com/a.mp3" type="audio/mpeg"/>
            </item>
          </channel>
        </rss>
        """

        let feed = try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: feedURL)

        XCTAssertEqual(feed.title, "BOATS Unplugged")
        XCTAssertEqual(feed.summary, "Weekly boats talk.")
        XCTAssertEqual(feed.episodes.map(\.guid), ["a"])
    }

    /// Share prefers the web pages and falls back to what any podcast app can open: the feed for
    /// a show, the audio file for an episode.
    func testShareURLsPreferWebPagesAndFallBackToFeedAndAudio() async throws {
        let database = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(
            title: "Show",
            author: nil,
            summary: nil,
            artworkURL: nil,
            episodes: [
                ParsedEpisode(
                    guid: "a",
                    title: "With page",
                    description: "",
                    audioURL: "https://cdn.example.com/a.mp3",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    duration: 60,
                    artworkURL: nil,
                    linkURL: "https://example.com/episodes/a"
                ),
                ParsedEpisode(
                    guid: "b",
                    title: "Without page",
                    description: "",
                    audioURL: "https://cdn.example.com/b.mp3",
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_100),
                    duration: 60,
                    artworkURL: nil
                )
            ]
        )

        let showID = try await database.upsertFeed(feedURL: feedURL.absoluteString, feed: feed)
        let withPage = try await database.episodeID(feedURL: feedURL.absoluteString, episodeGUID: "a")
        let withoutPage = try await database.episodeID(feedURL: feedURL.absoluteString, episodeGUID: "b")

        let showShareURL = try await database.shareURL(forShowID: showID)
        XCTAssertEqual(showShareURL, feedURL)
        let pageShareURL = try await database.shareURL(forEpisodeID: try XCTUnwrap(withPage))
        XCTAssertEqual(pageShareURL?.absoluteString, "https://example.com/episodes/a")
        let audioShareURL = try await database.shareURL(forEpisodeID: try XCTUnwrap(withoutPage))
        XCTAssertEqual(audioShareURL?.absoluteString, "https://cdn.example.com/b.mp3")

        var withWebsite = feed
        withWebsite.websiteURL = "https://example.com/show"
        _ = try await database.upsertFeed(feedURL: feedURL.absoluteString, feed: withWebsite)
        let websiteShareURL = try await database.shareURL(forShowID: showID)
        XCTAssertEqual(websiteShareURL?.absoluteString, "https://example.com/show")
    }
}
