// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import DeepCutKit

/// The shows a show recommends (`<podcast:podroll>`), read when asked for.
final class PodrollTests: XCTestCase {
    /// What a feed loader was asked for, from whichever tasks asked.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var value: [String] { lock.withLock { stored } }
        func note(_ address: String) { lock.withLock { stored.append(address) } }
    }

    private func feed(_ title: String) -> ParsedFeed {
        ParsedFeed(title: title, author: "\(title) Author", summary: nil, artworkURL: "https://art.example.com/\(title).jpg", episodes: [])
    }

    private func repository(serving feeds: [String: ParsedFeed]) throws -> PodcastRepository {
        let db = try PodcastDatabase(preview: ())
        // By feed, under any spelling of its address.
        let byKey = Dictionary(uniqueKeysWithValues: feeds.map { (FeedIdentity.key(for: $0.key), $0.value) })
        return PodcastRepository(database: db, feedLoader: { url, _ in
            guard let feed = byKey[FeedIdentity.key(for: url.absoluteString)] else { throw URLError(.fileDoesNotExist) }
            return feed
        })
    }

    func testAPodrollIsReadInItsOrderEachShowOnce() async throws {
        let repository = try repository(serving: [
            "https://a.example.com/feed": feed("Alpha"),
            "https://b.example.com/feed": feed("Beta"),
        ])
        let podroll = [
            FeedRemoteItem(feedURL: "https://b.example.com/feed"),
            FeedRemoteItem(feedGUID: "only-a-guid"),
            FeedRemoteItem(feedURL: "https://gone.example.com/feed"),
            FeedRemoteItem(feedURL: "https://a.example.com/feed"),
            FeedRemoteItem(feedURL: "https://B.example.com/feed"),
        ]
        let shows = await repository.recommendedShows(of: podroll, findingGUID: nil)
        XCTAssertEqual(shows.map(\.title), ["Beta", "Alpha"], "a guid with no directory, and a feed that won't load, are left out")
        XCTAssertEqual(shows.first?.author, "Beta Author")
        XCTAssertEqual(shows.first?.artworkURL, "https://art.example.com/Beta.jpg")
    }

    func testAGuidIsAskedOfTheDirectoryWhereNoFeedLoads() async throws {
        let repository = try repository(serving: ["https://a.example.com/feed": feed("Alpha")])
        let found = PodcastSearchResult(id: 7, title: "Gamma", author: nil, feedURL: "https://g.example.com/feed", artworkURL: nil)
        let podroll = [
            FeedRemoteItem(feedGUID: "gamma-guid"),
            FeedRemoteItem(feedGUID: "unknown"),
            FeedRemoteItem(feedGUID: "alpha-guid", feedURL: "https://a.example.com/feed"),
        ]
        let shows = await repository.recommendedShows(of: podroll) { guid in
            XCTAssertNotEqual(guid, "alpha-guid", "an item whose feed loads isn't looked up")
            return guid == "gamma-guid" ? found : nil
        }
        XCTAssertEqual(shows.map(\.title), ["Gamma", "Alpha"])
    }

    /// Fifty feeds on one publisher's word are ten: the first ten named, and no more asked.
    func testOnlyTheFirstTenAreRead() async throws {
        let asked = Asked()
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            asked.note(url.absoluteString)
            return ParsedFeed(title: url.lastPathComponent, author: nil, summary: nil, artworkURL: nil, episodes: [])
        })
        let podroll = (0 ..< 50).map { FeedRemoteItem(feedURL: "https://pod.example.com/show\($0)") }
        let shows = await repository.recommendedShows(of: podroll, findingGUID: nil)
        XCTAssertEqual(shows.map(\.title), (0 ..< 10).map { "show\($0)" })
        XCTAssertEqual(asked.value.count, 10)
    }

    /// A podroll that names its own show doesn't list it, read it again, or spend a place on it.
    func testTheShowsOwnFeedIsLeftOut() async throws {
        let asked = Asked()
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            asked.note(url.absoluteString)
            return ParsedFeed(title: url.host() ?? "", author: nil, summary: nil, artworkURL: nil, episodes: [])
        })
        let own = "https://own.example.com/feed"
        let podroll = [FeedRemoteItem(feedURL: "https://OWN.example.com/feed/"), FeedRemoteItem(feedGUID: "own-guid")]
            + (0 ..< 10).map { FeedRemoteItem(feedURL: "https://other\($0).example.com/feed") }
        let shows = await repository.recommendedShows(of: podroll, by: own) { _ in
            PodcastSearchResult(id: 1, title: "Own", author: nil, feedURL: own, artworkURL: nil)
        }
        XCTAssertFalse(asked.value.contains { $0.lowercased().contains("own.example.com") })
        XCTAssertEqual(shows.count, 9, "ten are read, and the one the directory says is the show itself is left out")
        XCTAssertFalse(shows.contains { $0.title == "Own" })
    }

    /// A feed by a public name that DNS points into the local network isn't fetched.
    func testAFeedWhoseNameLeadsIntoTheLocalNetworkIsNotFetched() async throws {
        PrivateAddress.Resolver.shared.answer { $0 == "router.test" ? ["192.168.1.1"] : ["93.184.216.34"] }
        defer { PrivateAddress.Resolver.shared.answer(with: nil) }
        let asked = Asked()
        let repository = PodcastRepository(database: try PodcastDatabase(preview: ()), feedLoader: { url, _ in
            asked.note(url.host() ?? "")
            return ParsedFeed(title: url.host() ?? "", author: nil, summary: nil, artworkURL: nil, episodes: [])
        })
        let shows = await repository.recommendedShows(of: [
            FeedRemoteItem(feedURL: "http://router.test/admin.xml"),
            FeedRemoteItem(feedURL: "https://cdn.test/feed.xml"),
        ], findingGUID: nil)
        XCTAssertEqual(asked.value, ["cdn.test"])
        XCTAssertEqual(shows.map(\.title), ["cdn.test"])
    }

    func testTheIndexsAnswerByGuidIsRead() {
        let known = #"{"status":"true","feed":{"id":920666,"title":"Podcasting 2.0","url":"https://feeds.example.org/pc20.xml","author":"Nora Pratt","artwork":"https://example.com/a.png","dead":0}}"#
        let show = PodcastIndexSearchService.show(from: Data(known.utf8))
        XCTAssertEqual(show?.title, "Podcasting 2.0")
        XCTAssertEqual(show?.feedURL, "https://feeds.example.org/pc20.xml")
        XCTAssertEqual(show?.id, 920666)
        // A guid the index doesn't know comes back with an empty list for its feed.
        XCTAssertNil(PodcastIndexSearchService.show(from: Data(#"{"status":"true","feed":[]}"#.utf8)))
        let dead = #"{"feed":{"id":1,"title":"Gone","url":"https://x.example.com/f","dead":1}}"#
        XCTAssertNil(PodcastIndexSearchService.show(from: Data(dead.utf8)))
    }
}
