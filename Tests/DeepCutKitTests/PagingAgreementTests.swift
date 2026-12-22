// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Every "act on all" path and the lists' own scrolling walk a list in pages, by the last
/// episode shown or by offset. Over many episodes sharing a date, a length or a title, both
/// walks must give the one list: none skipped, none twice, the same order.
final class PagingAgreementTests: XCTestCase {
    private func library() async throws -> PodcastDatabase {
        let database = try PodcastDatabase(preview: ())
        for show in ["alpha", "beta", "gamma"] {
            let episodes = (0 ..< 40).map { index in
                ParsedEpisode(
                    guid: "\(show)-\(index)", title: "Same \(index % 4)", description: "d",
                    audioURL: "https://example.com/\(show)-\(index).mp3",
                    // Forty episodes over five instants, across three shows: ties everywhere.
                    publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index % 5) * 3_600),
                    duration: Double(60 * (1 + index % 3)), artworkURL: nil
                )
            }
            _ = try await database.upsertFeed(
                feedURL: "https://example.com/\(show).rss",
                feed: ParsedFeed(title: show, author: nil, summary: nil, artworkURL: nil, episodes: episodes)
            )
        }
        return database
    }

    func testKeysetAndOffsetPagesAgreeOverTies() async throws {
        let database = try await library()
        for sort in [EpisodeSortOption.newestFirst, .oldestFirst, .titleAZ, .longest, .shortest] {
            for size in [1, 3, 7, 50] {
                var spec = EpisodeQuerySpec(settings: .init(sort: sort))
                let whole = try await database.loadEpisodes(spec).map(\.id)
                XCTAssertEqual(whole.count, 120, "\(sort)")
                XCTAssertEqual(Set(whole).count, whole.count, "\(sort): one load repeats an episode")

                var byKeyset: [Int64] = []
                var byOffset: [Int64] = []
                while byKeyset.count < whole.count {
                    spec.page = EpisodeQuerySpec.Page(limit: size, offset: byKeyset.count, afterEpisodeID: byKeyset.last)
                    let page = try await database.loadEpisodes(spec).map(\.id)
                    if page.isEmpty { break }
                    byKeyset += page
                }
                while byOffset.count < whole.count {
                    spec.page = EpisodeQuerySpec.Page(limit: size, offset: byOffset.count)
                    let page = try await database.loadEpisodes(spec).map(\.id)
                    if page.isEmpty { break }
                    byOffset += page
                }
                XCTAssertEqual(byOffset, whole, "\(sort) by offset, pages of \(size)")
                XCTAssertEqual(byKeyset, whole, "\(sort) by the last episode, pages of \(size)")
            }
        }
    }

    /// Two libraries that took the same episodes in a different order give them different row
    /// ids, as two devices do, and as one device does across an unfollow and a follow. Every
    /// order lists episodes published in the same second alike in both: ties go by GUID.
    func testTiesListAlikeWhateverTheRowIDs() async throws {
        let episodes = (0 ..< 12).map { index in
            ParsedEpisode(
                guid: "ep-\(index)", title: "Same", description: "d",
                audioURL: "https://example.com/\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index % 2) * 3_600),
                duration: 60, artworkURL: nil
            )
        }
        func library(_ order: [ParsedEpisode]) async throws -> PodcastDatabase {
            let database = try PodcastDatabase(preview: ())
            // One at a time, so each gets its row id in this order.
            var shown: [ParsedEpisode] = []
            for episode in order {
                shown.append(episode)
                _ = try await database.upsertFeed(
                    feedURL: "https://example.com/show.rss",
                    feed: ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: shown)
                )
            }
            return database
        }
        let first = try await library(episodes)
        let second = try await library(episodes.reversed())
        for sort in [EpisodeSortOption.newestFirst, .oldestFirst, .titleAZ, .titleZA, .longest, .shortest] {
            let spec = EpisodeQuerySpec(settings: .init(sort: sort))
            let one = try await first.loadEpisodes(spec).map(\.guid)
            let other = try await second.loadEpisodes(spec).map(\.guid)
            XCTAssertEqual(one.count, 12, "\(sort)")
            XCTAssertEqual(one, other, "\(sort)")
        }
    }

    /// A length of zero or less is no length, however the row came: from the feed, or made from
    /// another device's snapshot while the show wasn't followed. Found by the two-device random
    /// test with unfollows on (seed 0x2DE70027): one device stored a feed's 0 and the other none,
    /// and Shortest First, which orders none before 0, listed the episode in two places.
    func testALengthOfZeroIsStoredAsNone() async throws {
        let database = try PodcastDatabase(preview: ())
        let episodes = [0.0, -5, 600].enumerated().map { index, length in
            ParsedEpisode(
                guid: "e\(index)", title: "E\(index)", description: "d",
                audioURL: "https://example.com/\(index).mp3",
                publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
                duration: length, artworkURL: nil
            )
        }
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/show.rss",
            feed: ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: episodes)
        )
        let lengths = try await database.loadEpisodes(EpisodeQuerySpec(settings: .init(sort: .oldestFirst))).map(\.duration)
        XCTAssertEqual(lengths, [nil, nil, 600])
    }
}

/// The length the player measures is shown, and only shown: rows say it, but filters and sorts
/// go by the feed's own, so a list reads alike on a device that has played the episode and one
/// that hasn't (brain trust X-40, owner: display only).
final class MeasuredLengthTests: XCTestCase {
    func testAMeasuredLengthIsShownButListsGoByTheFeeds() async throws {
        let database = try PodcastDatabase(preview: ())
        let feed = ParsedFeed(title: "Show", author: nil, summary: nil, artworkURL: nil, episodes: [
            ParsedEpisode(guid: "short", title: "Short", description: "d", audioURL: "https://example.com/1.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600, artworkURL: nil),
            ParsedEpisode(guid: "middle", title: "Middle", description: "d", audioURL: "https://example.com/2.mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_100), duration: 1_800, artworkURL: nil),
        ])
        _ = try await database.upsertFeed(feedURL: "https://example.com/show.rss", feed: feed)
        var all = try await database.loadEpisodes(EpisodeQuerySpec())
        let short = try XCTUnwrap(all.first { $0.guid == "short" })
        // Ads put in after the feed was written: 50 minutes, not 10.
        try await database.setEpisodeDurationFromPlayback(episodeID: short.id, durationSeconds: 3_000)

        all = try await database.loadEpisodes(EpisodeQuerySpec())
        let measured = try XCTUnwrap(all.first { $0.guid == "short" })
        XCTAssertEqual(measured.duration, 3_000)
        XCTAssertEqual(measured.feedDuration, 600)

        var underTwenty = EpisodeQuerySpec()
        underTwenty.settings.lengthFilter = .under20
        let filtered = try await database.loadEpisodes(underTwenty).map(\.guid)
        XCTAssertEqual(filtered, ["short"])
        let shortest = try await database.loadEpisodes(EpisodeQuerySpec(settings: .init(sort: .shortest))).map(\.guid)
        XCTAssertEqual(shortest, ["short", "middle"])

        // A refresh keeps what was measured and takes the feed's figure afresh.
        _ = try await database.upsertFeed(feedURL: "https://example.com/show.rss", feed: feed)
        all = try await database.loadEpisodes(EpisodeQuerySpec())
        let refreshed = try XCTUnwrap(all.first { $0.guid == "short" })
        XCTAssertEqual(refreshed.duration, 3_000)
        XCTAssertEqual(refreshed.feedDuration, 600)
    }
}

/// Activity's "N new episodes" opens what that refresh brought in: the episodes this library
/// first saw in its window, by `added_at`, which a list never saves (brain trust X-100). Not
/// what a follow in the same window brought: a gathered run of refreshes can span hours, and
/// listed every episode of a show followed in between.
final class AddedWindowTests: XCTestCase {
    private func feed(_ name: String, count: Int) -> ParsedFeed {
        ParsedFeed(title: name, author: nil, summary: nil, artworkURL: nil, episodes: (0 ..< count).map { index in
            ParsedEpisode(guid: "\(name)-\(index)", title: "\(name) \(index)", description: "d",
                          audioURL: "https://example.com/\(name)/\(index).mp3",
                          publishedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)), duration: 60, artworkURL: nil)
        })
    }

    func testARefreshsArrivalsAreListedAndAFollowsAreNot() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(feedURL: "https://example.com/old.rss", feed: feed("old", count: 3))
        // The show was followed well before the window.
        try await database.execute("UPDATE shows SET added_at = added_at - 3600;")
        try await database.execute("UPDATE episodes SET added_at = added_at - 3600;")
        let start = Date()
        try await Task.sleep(for: .milliseconds(20))
        // A refresh brings one new episode; a follow in the same window brings two.
        _ = try await database.upsertFeed(feedURL: "https://example.com/old.rss", feed: feed("old", count: 4))
        _ = try await database.upsertFeed(feedURL: "https://example.com/followed.rss", feed: feed("followed", count: 2))
        try await Task.sleep(for: .milliseconds(20))
        let end = Date()

        var spec = EpisodeQuerySpec()
        spec.bounds = .init(addedAfter: start, addedThrough: end)
        let found = try await database.loadEpisodes(spec).map(\.guid)
        XCTAssertEqual(found, ["old-3"])
        let counted = try await database.countEpisodes(spec)
        XCTAssertEqual(counted, 1)
    }
}
