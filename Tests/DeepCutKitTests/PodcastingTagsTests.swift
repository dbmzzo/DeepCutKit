// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SQLite3
import XCTest
@testable import DeepCutKit

/// Podcasting 2.0's people, funding, update frequency, podroll, `podcast:guid` and
/// `itunes:new-feed-url`: read from the feed, stored with the show and its episodes by a
/// refresh, and searched. Trailers, live items and soundbites are not read.
final class PodcastingTagsTests: XCTestCase {
    private let feedURL = URL(string: "https://example.com/tags.rss")!

    private func feed(channel: String = "", items: [String]) -> String {
        """
        <?xml version="1.0"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Tagged Show</title>
            <description>The show.</description>
            \(channel)
            \(items.joined(separator: "\n"))
          </channel>
        </rss>
        """
    }

    private func item(_ guid: String, extra: String = "") -> String {
        """
        <item>
          <title>Episode \(guid)</title>
          <guid>\(guid)</guid>
          <pubDate>Mon, 01 Jan 2024 10:00:00 GMT</pubDate>
          <enclosure url="https://cdn.example.com/\(guid).mp3" type="audio/mpeg"/>
          \(extra)
        </item>
        """
    }

    private func parse(_ xml: String) throws -> ParsedFeed {
        try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: feedURL)
    }

    private let fullChannel = """
    <podcast:guid>917393e3-1b1e-5cef-ace4-edaa54e1f810</podcast:guid>
    <itunes:new-feed-url>https://new.example.com/tags.rss</itunes:new-feed-url>
    <podcast:person role="host" img="https://img.example.com/ann.jpg" href="https://ann.example.com">Ann Host</podcast:person>
    <podcast:funding url="https://support.example.com/show">Support us on Fridays</podcast:funding>
    <podcast:funding url="https://tips.example.com/show"/>
    <podcast:updateFrequency rrule="FREQ=WEEKLY">Weekly</podcast:updateFrequency>
    <podcast:trailer pubdate="Thu, 01 Apr 2021 08:00:00 EST" url="https://cdn.example.com/trailer.mp3" length="12345" type="audio/mpeg" season="2">The Trailer</podcast:trailer>
    <podcast:podroll>
      <podcast:remoteItem feedGuid="aaaa-bbbb" feedUrl="https://friend.example.com/feed.xml"/>
      <podcast:remoteItem feedGuid="cccc-dddd"/>
      <podcast:remoteItem/>
    </podcast:podroll>
    <podcast:liveItem status="live" start="2024-01-05T20:00:00.000-05:00" end="2024-01-05T22:00:00-05:00">
      <title>Live Call-In</title>
      <guid>live-1</guid>
      <enclosure url="https://stream.example.com/live.mp3" type="audio/mpeg"/>
      <podcast:contentLink href="https://example.com/live">Watch here</podcast:contentLink>
      <podcast:person>Not A Channel Person</podcast:person>
    </podcast:liveItem>
    """

    // MARK: Reading the feed

    func testTheChannelsTagsAreRead() throws {
        let parsed = try parse(feed(channel: fullChannel, items: [item("a")]))
        XCTAssertEqual(parsed.title, "Tagged Show", "a live item's title is never the show's")
        XCTAssertEqual(parsed.podcastGUID, "917393e3-1b1e-5cef-ace4-edaa54e1f810")
        XCTAssertEqual(parsed.newFeedURL, "https://new.example.com/tags.rss")

        let extras = parsed.extras
        XCTAssertEqual(extras.people, [FeedPerson(name: "Ann Host", role: "host", imageURL: "https://img.example.com/ann.jpg", linkURL: "https://ann.example.com")],
                       "a person inside a live item isn't the channel's")
        XCTAssertEqual(extras.funding, [
            FeedFunding(url: "https://support.example.com/show", label: "Support us on Fridays"),
            FeedFunding(url: "https://tips.example.com/show")
        ])
        XCTAssertEqual(extras.updateFrequency, FeedUpdateFrequency(text: "Weekly", rrule: "FREQ=WEEKLY"))
        XCTAssertEqual(extras.podroll, [
            FeedRemoteItem(feedGUID: "aaaa-bbbb", feedURL: "https://friend.example.com/feed.xml"),
            FeedRemoteItem(feedGUID: "cccc-dddd")
        ], "a remote item naming nothing is dropped")

        XCTAssertEqual(parsed.episodes.map(\.guid), ["a"], "a live item is not an episode")
    }

    func testAnItemsTagsAreRead() throws {
        let parsed = try parse(feed(items: [item("a", extra: """
        <podcast:person role="Guest" group="Cast">Bea Guest</podcast:person>
        <podcast:person>Ann Host</podcast:person>
        <podcast:person role="guest">   </podcast:person>
        <podcast:soundbite startTime="73.5" duration="60.0">The best bit</podcast:soundbite>
        <podcast:funding url="https://example.com/tip">Tip this episode</podcast:funding>
        <podcast:funding url="ftp://example.com/nope">Not a web link</podcast:funding>
        """)]))
        let extras = try XCTUnwrap(parsed.episodes.first).extras
        XCTAssertEqual(extras.people, [
            FeedPerson(name: "Bea Guest", role: "guest", group: "cast"),
            FeedPerson(name: "Ann Host")
        ], "roles lowercased; a person with no name is dropped")
        XCTAssertEqual(extras.funding, [FeedFunding(url: "https://example.com/tip", label: "Tip this episode")])
    }

    func testLinksThatArentPublicWebLinksAreDropped() throws {
        let parsed = try parse(feed(channel: """
        <podcast:person img="file:///etc/passwd" href="http://192.168.1.1/admin">Ann Host</podcast:person>
        <podcast:funding url="javascript:alert(1)">Bad</podcast:funding>
        <podcast:funding url="http://10.0.0.1/pay">Private</podcast:funding>
        <itunes:new-feed-url>https://example.com/tags.rss</itunes:new-feed-url>
        """, items: [item("a")]))
        let extras = parsed.extras
        XCTAssertEqual(extras.people, [FeedPerson(name: "Ann Host")], "the person stays; their links go")
        XCTAssertTrue(extras.funding.isEmpty)
        XCTAssertNil(parsed.newFeedURL, "a move to the address fetched is no move")
    }

    func testTooManyAreIgnoredPastTheirCaps() throws {
        let people = (0 ..< 40).map { "<podcast:person>Person \($0)</podcast:person>" }.joined()
        let parsed = try parse(feed(items: [item("a", extra: people)]))
        let extras = try XCTUnwrap(parsed.episodes.first).extras
        XCTAssertEqual(extras.people.count, 30)
    }

    // MARK: Rules

    func testAnEpisodeNamingNobodyTakesItsShowsPeople() {
        let show = ShowFeedExtras(people: [FeedPerson(name: "Ann Host", role: "host")])
        XCTAssertEqual(EpisodeExtras(episode: EpisodeFeedExtras(), show: show).people.map(\.name), ["Ann Host"])
        let own = EpisodeFeedExtras(people: [
            FeedPerson(name: "Cy Producer", role: "producer"),
            FeedPerson(name: "Bea Guest", role: "guest"),
            FeedPerson(name: "Dee Cohost", role: "co-host")
        ])
        XCTAssertEqual(EpisodeExtras(episode: own, show: show).people.map(\.name), ["Dee Cohost", "Bea Guest", "Cy Producer"],
                       "its own replace the show's: hosts, then guests, then the rest")
    }

    // MARK: Stored and searched

    func testARefreshStoresThemAndTheNextReplacesThem() async throws {
        let db = try PodcastDatabase(preview: ())
        let first = try parse(feed(channel: fullChannel, items: [item("a", extra: """
        <podcast:person role="guest">Bea Guest</podcast:person>
        """)]))
        let showID = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: first)
        let rows = try await db.loadEpisodes(where: "e.show_id = \(showID)", order: "e.id")
        let episodeID = try XCTUnwrap(rows.first?.id)

        let show = try await db.showFeedExtras(showID: showID)
        XCTAssertEqual(show, first.extras)
        let guid = try await db.podcastGUID(showID: showID)
        XCTAssertEqual(guid, "917393e3-1b1e-5cef-ace4-edaa54e1f810")
        let episode = try await db.episodeExtras(episodeID: episodeID)
        XCTAssertEqual(episode.people.map(\.name), ["Bea Guest"])

        // The feed drops them: so does the library.
        _ = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: parse(feed(items: [item("a")])))
        let showAfter = try await db.showFeedExtras(showID: showID)
        XCTAssertEqual(showAfter, ShowFeedExtras())
        let episodeAfter = try await db.episodeExtras(episodeID: episodeID)
        XCTAssertEqual(episodeAfter, .none)
        // But for the show's guid, which a reply that leaves it out doesn't take away: it is
        // what a feed's move is held to.
        let guidAfter = try await db.podcastGUID(showID: showID)
        XCTAssertNotNil(guidAfter)
    }

    func testAnEpisodeInHandIsReadFromItsRow() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: parse(feed(channel: fullChannel, items: [
            item("a", extra: "<podcast:person role=\"guest\">Bea Guest</podcast:person>"),
            item("b")
        ])))
        let rows = try await db.loadEpisodes(where: "e.show_id = \(showID)", order: "e.id")
        let repository = PodcastRepository(database: db)
        let own = await repository.episodeExtras(for: try XCTUnwrap(rows.first { $0.guid == "a" }))
        XCTAssertEqual(own.people.map(\.name), ["Bea Guest"])
        // Naming nobody, it has its show's.
        let show = try await db.showFeedExtras(showID: showID)
        let other = await repository.episodeExtras(for: try XCTUnwrap(rows.first { $0.guid == "b" }))
        XCTAssertEqual(other.people, FeedPerson.ordered(show.people))
        XCTAssertFalse(other.people.isEmpty)
    }

    func testAGuestIsFoundBySearchAndASoundbiteIsNot() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: parse(feed(channel: fullChannel, items: [
            item("a", extra: "<podcast:person role=\"guest\">Zebulon Quackenbush</podcast:person>"),
            item("b", extra: "<podcast:soundbite startTime=\"5\" duration=\"30\">Marmalade confession</podcast:soundbite>"),
            item("c")
        ])))
        let episodes = try await db.loadEpisodes(where: "e.show_id = \(showID)", order: "e.id")
        let byGUID = Dictionary(uniqueKeysWithValues: episodes.map { ($0.guid, $0.id) })
        _ = try await db.indexEpisodesForSearch(showID: showID, limit: 100)

        let guest = try await db.searchEpisodeIDs(text: "quackenbush", showID: showID)
        XCTAssertEqual(guest, [byGUID["a"]!])
        let soundbite = try await db.searchEpisodeIDs(text: "marmalade", showID: showID)
        XCTAssertTrue(soundbite.isEmpty, "a soundbite's title isn't read")
        let host = try await db.searchEpisodeIDs(text: "\"ann host\"", showID: showID)
        XCTAssertTrue(host.isEmpty, "the show's hosts aren't on every episode's entry")

        // They find the show by name instead, in My Library.
        let groups = try await PodcastRepository(database: db).searchLibrary(text: "ann host")
        XCTAssertEqual(groups.map(\.show.id), [showID])
    }

    func testASearchIndexWithSoundbitesTitlesIsMadeAgainWithoutThem() throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let handle = try XCTUnwrap(db)
        defer { sqlite3_close(handle) }
        try PodcastDatabase.configureDatabase(on: handle)
        // The index as the build that read soundbites made it.
        XCTAssertEqual(sqlite3_exec(handle, """
            DROP TABLE episode_search;
            CREATE VIRTUAL TABLE episode_search USING fts5(
                title, show_title, notes, transcript, bookmarks, people, highlights, content = '', contentless_delete = 1);
            """, nil, nil, nil), SQLITE_OK)

        try PodcastDatabase.configureDatabase(on: handle)
        XCTAssertTrue(PodcastDatabase.columnExists("people", in: "episode_search", db: handle))
        XCTAssertFalse(PodcastDatabase.columnExists("highlights", in: "episode_search", db: handle))
    }

    func testAShowReadAtAnEarlierIngestVersionIsReadAgain() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(
            feedURL: feedURL.absoluteString, feed: parse(feed(items: [item("a")])),
            freshness: FeedFreshness(etag: "\"v1\"")
        )
        let current = try await db.feedFreshnessByShowID()
        XCTAssertNotNil(current[showID])
        try await db.syncRun("UPDATE shows SET feed_ingest_version = 3 WHERE id = ?;", [.int(showID)])
        let stale = try await db.feedFreshnessByShowID()
        XCTAssertNil(stale[showID], "a show read before these tags were stored is read in full once")
    }

    /// What a hostile feed puts in its extras: a frequency too long for its line, a name in
    /// markup, and addresses of any length.
    func testALongFrequencyANameInTagsAndALongAddressAreHeldBack() throws {
        let long = "https://img.example.com/" + String(repeating: "a", count: 5_000) + ".jpg"
        let channel = """
        <podcast:updateFrequency>\(String(repeating: "Weekly ", count: 100))</podcast:updateFrequency>
        <itunes:image href="\(long)"/>
        <podcast:person img="\(long)" href="https://ann.example.com">&lt;b&gt;Ann&lt;/b&gt; &lt;i&gt;Host&lt;/i&gt;</podcast:person>
        <podcast:person><![CDATA[<script>]]></podcast:person>
        <podcast:person>Bo &lt; Co</podcast:person>
        """
        let extras = try parse(feed(channel: channel, items: [item("a")]))
        XCTAssertEqual(extras.extras.updateFrequency?.text.count, 40)
        XCTAssertEqual(extras.extras.people.map(\.name), ["Ann Host", "Bo < Co"], "tags go, a name that was only a tag goes, a bare < stays")
        XCTAssertNil(extras.extras.people.first?.imageURL, "an address past the limit is dropped")
        XCTAssertEqual(extras.extras.people.first?.linkURL, "https://ann.example.com")
        XCTAssertNil(extras.artworkURL)
    }
}
