// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Seasons: where a feed places each episode (season, its name, number, kind), whether the show
/// is serial, Episode Order, and a show's page narrowed to one season.
final class SeasonTests: XCTestCase {
    private let feedURL = URL(string: "https://example.com/serial.rss")!

    private func item(_ guid: String, date: String, extra: String) -> String {
        """
        <item>
          <title>\(guid)</title>
          <guid>\(guid)</guid>
          <pubDate>\(date)</pubDate>
          <enclosure url="https://cdn.example.com/\(guid).mp3" type="audio/mpeg"/>
          \(extra)
        </item>
        """
    }

    private func feed(type: String? = nil, items: [String]) -> String {
        """
        <?xml version="1.0"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>Serial</title>
            \(type.map { "<itunes:type>\($0)</itunes:type>" } ?? "")
            \(items.joined(separator: "\n"))
          </channel>
        </rss>
        """
    }

    private func parse(_ xml: String) throws -> ParsedFeed {
        try RSSFeedParser.parse(data: Data(xml.utf8), sourceURL: feedURL)
    }

    private func numbering(_ feed: ParsedFeed) -> [String: EpisodeNumbering] {
        Dictionary(uniqueKeysWithValues: feed.episodes.map { ($0.guid, $0.numbering) })
    }

    // MARK: Reading the feed

    func testTheITunesTagsAreRead() throws {
        let parsed = try parse(feed(type: "serial", items: [
            item("a", date: "Mon, 01 Jan 2024 10:00:00 GMT", extra: "<itunes:season>2</itunes:season><itunes:episode>5</itunes:episode><itunes:episodeType>full</itunes:episodeType>"),
            item("b", date: "Tue, 02 Jan 2024 10:00:00 GMT", extra: "<itunes:season>2</itunes:season><itunes:episodeType>Trailer</itunes:episodeType>"),
            item("c", date: "Wed, 03 Jan 2024 10:00:00 GMT", extra: "<itunes:episodeType>bonus</itunes:episodeType>")
        ]))
        XCTAssertTrue(parsed.isSerial)
        let found = numbering(parsed)
        XCTAssertEqual(found["a"], EpisodeNumbering(season: 2, episode: 5, kind: .full))
        XCTAssertEqual(found["b"], EpisodeNumbering(season: 2, kind: .trailer), "the kind is read whatever its case")
        XCTAssertEqual(found["c"], EpisodeNumbering(kind: .bonus))
    }

    func testPodcastingTwoTagsWinAndCarryTheSeasonsName() throws {
        let parsed = try parse(feed(type: "episodic", items: [
            item("a", date: "Mon, 01 Jan 2024 10:00:00 GMT", extra: """
            <itunes:season>9</itunes:season><itunes:episode>99</itunes:episode>
            <podcast:season name="  The Lighthouse  ">3</podcast:season><podcast:episode>4</podcast:episode>
            """),
            item("b", date: "Tue, 02 Jan 2024 10:00:00 GMT", extra: "<podcast:season>1</podcast:season>"),
            // A name goes only with the season it was given for: none from the iTunes tag.
            item("c", date: "Wed, 03 Jan 2024 10:00:00 GMT", extra: "<itunes:season>4</itunes:season>")
        ]))
        XCTAssertFalse(parsed.isSerial)
        let found = numbering(parsed)
        XCTAssertEqual(found["a"], EpisodeNumbering(season: 3, seasonName: "The Lighthouse", episode: 4))
        XCTAssertEqual(found["b"], EpisodeNumbering(season: 1))
        XCTAssertEqual(found["c"], EpisodeNumbering(season: 4))
    }

    func testANumberThatIsntOneIsNone() throws {
        let parsed = try parse(feed(items: [
            item("a", date: "Mon, 01 Jan 2024 10:00:00 GMT", extra: "<itunes:season>two</itunes:season><itunes:episode>-3</itunes:episode>"),
            item("b", date: "Tue, 02 Jan 2024 10:00:00 GMT", extra: "<itunes:season>1e300</itunes:season><itunes:episode>1.5</itunes:episode>"),
            item("c", date: "Wed, 03 Jan 2024 10:00:00 GMT", extra: "<itunes:season>0</itunes:season><itunes:episode>0</itunes:episode><itunes:episodeType>teaser</itunes:episodeType>"),
            item("d", date: "Thu, 04 Jan 2024 10:00:00 GMT", extra: "<podcast:episode>7.0</podcast:episode><itunes:season>100001</itunes:season>")
        ]))
        let found = numbering(parsed)
        XCTAssertEqual(found["a"], EpisodeNumbering.none)
        XCTAssertEqual(found["b"], EpisodeNumbering.none)
        XCTAssertEqual(found["c"], EpisodeNumbering(season: 0), "season 0 is a season; episode 0 and an unknown kind are none")
        XCTAssertEqual(found["d"], EpisodeNumbering(episode: 7))
    }

    // MARK: The library

    /// A serial show of two seasons, its episodes published out of their order, and one with
    /// no number in season 1.
    private func library() async throws -> (PodcastDatabase, Int64) {
        func episode(_ guid: String, day: Int, season: Int?, number: Int?, name: String? = nil) -> ParsedEpisode {
            ParsedEpisode(
                guid: guid, title: guid, description: "", audioURL: "https://cdn.example.com/\(guid).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
                numbering: EpisodeNumbering(season: season, seasonName: name, episode: number)
            )
        }
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: ParsedFeed(
            title: "Serial",
            episodes: [
                episode("s2e2", day: 1, season: 2, number: 2, name: "Second"),
                episode("s1e2", day: 2, season: 1, number: 2),
                episode("s2e1", day: 3, season: 2, number: 1),
                episode("s1-extra", day: 4, season: 1, number: nil),
                episode("s1e1", day: 5, season: 1, number: 1),
                episode("loose", day: 6, season: nil, number: nil)
            ],
            isSerial: true
        ))
        return (db, showID)
    }

    private func spec(_ showID: Int64, _ sort: EpisodeSortOption, season: Int? = nil) -> EpisodeQuerySpec {
        var spec = EpisodeQuerySpec(scope: .init(showIDs: [showID]))
        spec.settings.sort = sort
        spec.settings.season = season
        return spec
    }

    func testTheNumberingAndSerialMarkAreStoredAndReadOnEveryRow() async throws {
        let (db, showID) = try await library()
        let show = try await db.loadShow(id: showID)
        XCTAssertEqual(show?.isSerial, true)
        let rows = try await db.loadEpisodes(spec(showID, .newestFirst))
        let named = try XCTUnwrap(rows.first { $0.guid == "s2e2" })
        XCTAssertEqual(named.numbering, EpisodeNumbering(season: 2, seasonName: "Second", episode: 2))
        let one = try await db.loadEpisode(episodeID: named.id)
        XCTAssertEqual(one?.numbering, named.numbering, "the episode's own reading has it too")
    }

    func testARefreshKeepsTheNumberingUpToDate() async throws {
        let (db, showID) = try await library()
        _ = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: ParsedFeed(
            title: "Serial",
            episodes: [ParsedEpisode(
                guid: "s2e2", title: "s2e2", description: "", audioURL: "https://cdn.example.com/s2e2.mp3",
                publishedAt: Date(timeIntervalSince1970: 1_700_086_400),
                numbering: EpisodeNumbering(season: 2, episode: 3, kind: .bonus)
            )]
        ))
        let rows = try await db.loadEpisodes(spec(showID, .newestFirst))
        XCTAssertEqual(rows.first { $0.guid == "s2e2" }?.numbering, EpisodeNumbering(season: 2, episode: 3, kind: .bonus))
        let show = try await db.loadShow(id: showID)
        XCTAssertEqual(show?.isSerial, false, "the feed no longer says it is serial")
    }

    func testEpisodeOrderIsBySeasonThenNumberThenDate() async throws {
        let (db, showID) = try await library()
        let first = try await db.loadEpisodes(spec(showID, .episodeOrder))
        XCTAssertEqual(first.map(\.guid), ["s1e1", "s1e2", "s1-extra", "s2e1", "s2e2", "loose"])
        let last = try await db.loadEpisodes(spec(showID, .episodeOrderLastFirst))
        XCTAssertEqual(last.map(\.guid), ["s2e2", "s2e1", "s1e2", "s1e1", "s1-extra", "loose"])

        // The same order in hand, for a page read from a feed.
        for (sort, ascending) in [(EpisodeSortOption.episodeOrder, true), (.episodeOrderLastFirst, false)] {
            let rows = try await db.loadEpisodes(spec(showID, sort))
            let inHand = rows.shuffled().sorted { EpisodeSortOption.episodeOrderPrecedes($0, $1, ascending: ascending) }
            XCTAssertEqual(inHand.map(\.guid), rows.map(\.guid))
        }
    }

    func testEpisodeOrderPagesWithoutRepeatingOrDroppingARow() async throws {
        let (db, showID) = try await library()
        var paged: [String] = []
        for offset in stride(from: 0, to: 6, by: 2) {
            var page = spec(showID, .episodeOrder)
            page.page = .init(limit: 2, offset: offset)
            paged += try await db.loadEpisodes(page).map(\.guid)
        }
        let whole = try await db.loadEpisodes(spec(showID, .episodeOrder)).map(\.guid)
        XCTAssertEqual(paged, whole)
    }

    func testAShowsSeasonsAndOneSeasonsEpisodes() async throws {
        let (db, showID) = try await library()
        let numbering = try await db.showNumbering(showID: showID)
        XCTAssertEqual(numbering.seasons, [
            ShowSeason(number: 1, episodeCount: 3),
            ShowSeason(number: 2, name: "Second", episodeCount: 2)
        ])
        XCTAssertTrue(numbering.isNumbered)
        XCTAssertTrue(numbering.offersSeasonPicker)

        let second = spec(showID, .episodeOrder, season: 2)
        let rows = try await db.loadEpisodes(second)
        XCTAssertEqual(rows.map(\.guid), ["s2e1", "s2e2"])
        let count = try await db.countEpisodes(second)
        XCTAssertEqual(count, 2)

        // The same from episodes in hand.
        let all = try await db.loadEpisodes(spec(showID, .newestFirst))
        XCTAssertEqual(ShowNumbering.of(all), numbering)
    }

    func testHasSeasonsKeepsOnlyEpisodesInASeason() async throws {
        let (db, showID) = try await library()
        var spec = spec(showID, .episodeOrder)
        spec.settings.seasonsOnly = true
        let rows = try await db.loadEpisodes(spec)
        XCTAssertEqual(rows.map(\.guid), ["s1e1", "s1e2", "s1-extra", "s2e1", "s2e2"], "the one with no season is left out")
        let count = try await db.countEpisodes(spec)
        XCTAssertEqual(count, 5)
    }

    func testAShowSaysWhetherItHasSeasons() async throws {
        let (db, showID) = try await library()
        let plainID = try await db.upsertFeed(feedURL: "https://example.com/plain.rss", feed: ParsedFeed(
            title: "Plain",
            episodes: [ParsedEpisode(guid: "p", title: "p", description: "", audioURL: "https://cdn.example.com/p.mp3", publishedAt: Date())]
        ))
        let seasoned = try await db.loadShow(id: showID)
        let plain = try await db.loadShow(id: plainID)
        XCTAssertEqual(seasoned?.hasSeasons, true)
        XCTAssertEqual(plain?.hasSeasons, false)
        let shows = try await db.loadShows()
        XCTAssertEqual(Set(shows.filter(\.hasSeasons).map(\.id)), [showID], "the Shows page's reading has it too")
    }

    /// Several shows' seasons together: season 2 is every show's season 2, named only where the
    /// shows agree on its name.
    func testTheSeasonsOfSeveralShowsAreJoinedByNumber() async throws {
        let (db, showID) = try await library()
        let otherID = try await db.upsertFeed(feedURL: "https://example.com/other.rss", feed: ParsedFeed(
            title: "Other",
            episodes: [
                ParsedEpisode(guid: "o2", title: "o2", description: "", audioURL: "https://cdn.example.com/o2.mp3",
                              publishedAt: Date(), numbering: EpisodeNumbering(season: 2, seasonName: "Other Name", episode: 1)),
                ParsedEpisode(guid: "o3", title: "o3", description: "", audioURL: "https://cdn.example.com/o3.mp3",
                              publishedAt: Date(), numbering: EpisodeNumbering(season: 3, episode: 1))
            ]
        ))
        let joined = try await db.seasons(showIDs: [showID, otherID])
        XCTAssertEqual(joined, [
            ShowSeason(number: 1, episodeCount: 3),
            ShowSeason(number: 2, episodeCount: 3),
            ShowSeason(number: 3, episodeCount: 1)
        ])
        let none = try await db.seasons(showIDs: [])
        XCTAssertEqual(none, [])

        var spec = EpisodeQuerySpec(scope: .init(showIDs: [showID, otherID]))
        spec.settings.sort = .episodeOrder
        spec.settings.season = 2
        let rows = try await db.loadEpisodes(spec)
        XCTAssertEqual(Set(rows.map(\.guid)), ["s2e1", "s2e2", "o2"])
    }

    func testAShowWithNothingNumberedOffersNeither() async throws {
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: feedURL.absoluteString, feed: ParsedFeed(
            title: "Plain",
            episodes: [ParsedEpisode(guid: "a", title: "a", description: "", audioURL: "https://cdn.example.com/a.mp3", publishedAt: Date())]
        ))
        let numbering = try await db.showNumbering(showID: showID)
        XCTAssertEqual(numbering, .none)
        XCTAssertFalse(numbering.offersSeasonPicker)
    }

    /// A full episode with no season and no number, published before the numbered ones
    /// (a show's untagged "1: The Mystery"), stands by its date: first in Episode Order, and in
    /// Season 1 and its count. One after them all still goes last, with no season.
    func testAnUntaggedFirstEpisodeStandsByItsDate() async throws {
        func episode(_ guid: String, day: Int, season: Int?, number: Int?) -> ParsedEpisode {
            ParsedEpisode(
                guid: guid, title: guid, description: "", audioURL: "https://cdn.example.com/\(guid).mp3",
                publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
                numbering: EpisodeNumbering(season: season, episode: number)
            )
        }
        let db = try PodcastDatabase(preview: ())
        let showID = try await db.upsertFeed(feedURL: "https://example.com/story.rss", feed: ParsedFeed(
            title: "Story",
            episodes: [
                episode("problem", day: 0, season: nil, number: nil),
                episode("s1e2", day: 1, season: 1, number: 2),
                episode("s1e3", day: 2, season: 1, number: 3),
                episode("s2e1", day: 3, season: 2, number: 1),
                episode("after", day: 4, season: nil, number: nil)
            ],
            isSerial: true
        ))
        let first = try await db.loadEpisodes(spec(showID, .episodeOrder))
        XCTAssertEqual(first.map(\.guid), ["problem", "s1e2", "s1e3", "s2e1", "after"])
        let last = try await db.loadEpisodes(spec(showID, .episodeOrderLastFirst))
        XCTAssertEqual(last.map(\.guid), ["s2e1", "s1e3", "s1e2", "problem", "after"])

        let seasonOne = try await db.loadEpisodes(spec(showID, .episodeOrder, season: 1))
        XCTAssertEqual(seasonOne.map(\.guid), ["problem", "s1e2", "s1e3"])
        let numbering = try await db.showNumbering(showID: showID)
        XCTAssertEqual(numbering.seasons.map(\.episodeCount), [3, 1])
    }

}
