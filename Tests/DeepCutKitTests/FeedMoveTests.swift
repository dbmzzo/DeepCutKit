// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import XCTest
@testable import DeepCutKit

/// A feed that says it has moved (`<itunes:new-feed-url>`) is followed there when the new feed
/// is the same show, and a show is followed once whatever address it is reached by
/// (`<podcast:guid>`, or where its feed moved).
final class FeedMoveTests: XCTestCase {
    private let oldURL = "https://old.example.com/feed.xml"
    private let newURL = "https://new.example.com/feed.xml"
    private let guid = "917393e3-1b1e-5cef-ace4-edaa54e1f810"

    /// Feeds served by address, and every address asked for, in order.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [String: String] = [:]
        private var unchanged: Set<String> = []
        private(set) var asked: [String] = []

        func serve(_ url: String, _ body: String?, unchanged isUnchanged: Bool = false) {
            lock.withLock {
                bodies[url] = body
                if isUnchanged { unchanged.insert(url) } else { unchanged.remove(url) }
            }
        }

        func fetch(_ url: URL, _ previous: FeedFreshness?) throws -> FeedFetchOutcome {
            let (body, isUnchanged) = lock.withLock { () -> (String?, Bool) in
                asked.append(url.absoluteString)
                return (bodies[url.absoluteString], unchanged.contains(url.absoluteString))
            }
            if isUnchanged, let previous { return .unchanged(previous) }
            guard let body else { throw URLError(.fileDoesNotExist) }
            return .changed(try RSSFeedParser.parse(data: Data(body.utf8), sourceURL: url), FeedFreshness(etag: "e"))
        }
    }

    private func feed(title: String = "Moving Show", guid: String?, movedTo: String? = nil, items: [String]) -> String {
        """
        <?xml version="1.0"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
          <channel>
            <title>\(title)</title>
            \(guid.map { "<podcast:guid>\($0)</podcast:guid>" } ?? "")
            \(movedTo.map { "<itunes:new-feed-url>\($0)</itunes:new-feed-url>" } ?? "")
            \(items.map { """
            <item><title>Episode \($0)</title><guid>\($0)</guid><pubDate>Mon, 01 Jan 2024 10:00:00 GMT</pubDate>
            <enclosure url="https://cdn.example.com/\($0).mp3" type="audio/mpeg"/></item>
            """ }.joined(separator: "\n"))
          </channel>
        </rss>
        """
    }

    private func repository(_ db: PodcastDatabase, _ server: Server) -> PodcastRepository {
        PodcastRepository(database: db, feedFetcher: { url, previous, _ in try server.fetch(url, previous) })
    }

    private func guids(_ db: PodcastDatabase, showID: Int64) async throws -> Set<String> {
        Set(try await db.loadEpisodes(where: "e.show_id = \(showID)", order: "e.id").map(\.guid))
    }

    func testAMoveToTheSameShowIsFollowed() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, items: ["a", "b"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)

        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a", "b"]))
        server.serve(newURL, feed(guid: guid, items: ["a", "b", "c"]))
        try await repository.refreshShow(showID: show.id)

        let moved = try await db.movedFeedURLs()
        XCTAssertEqual(moved[show.id], newURL)
        let episodes = try await guids(db, showID: show.id)
        XCTAssertEqual(episodes, ["a", "b", "c"], "the new feed's episodes are the show's")
        let identity = try await db.feedURL(forShowID: show.id)
        XCTAssertEqual(identity, oldURL, "the show's identity stays")
        let activity = try await repository.loadActivity()
        XCTAssertTrue(activity.contains { $0.event == .feedMoved(from: oldURL, to: newURL) })

        // From now on it is fetched from the new address.
        let before = server.asked.count
        try await repository.refreshShow(showID: show.id)
        XCTAssertEqual(Array(server.asked.dropFirst(before)), [newURL])
    }

    func testAMoveIsReadFromTheStoredFeedWhenTheFeedIsUnchanged() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a"]))
        // The new feed isn't there yet: the move is turned down this run.
        let first = repository(db, server)
        let show = try await first.importShow(from: oldURL)
        try await first.refreshShow(showID: show.id)
        let notYet = try await db.movedFeedURLs()
        XCTAssertNil(notYet[show.id])

        // Later, the old feed answers unchanged and the new one is there.
        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a"]), unchanged: true)
        server.serve(newURL, feed(guid: guid, items: ["a", "b"]))
        try await repository(db, server).refreshShow(showID: show.id)
        let moved = try await db.movedFeedURLs()
        XCTAssertEqual(moved[show.id], newURL)
    }

    func testAMoveToAnotherShowOrAFeedThatWontLoadIsRefused() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)

        // No feed at the new address.
        try await repository.refreshShow(showID: show.id)
        var moved = try await db.movedFeedURLs()
        XCTAssertNil(moved[show.id])

        // A feed there, naming another show's guid (a fresh run, as refusals are kept a run).
        server.serve(newURL, feed(guid: "another-guid", items: ["a", "x"]))
        let fresh = self.repository(db, server)
        try await fresh.refreshShow(showID: show.id)
        moved = try await db.movedFeedURLs()
        XCTAssertNil(moved[show.id])
        let episodes = try await guids(db, showID: show.id)
        XCTAssertEqual(episodes, ["a"])
        // Turned down once, it isn't fetched again this run.
        let before = server.asked.count
        try await fresh.refreshShow(showID: show.id)
        XCTAssertEqual(Array(server.asked.dropFirst(before)), [oldURL])
    }

    /// One reply of a followed show's feed says it moved, to a feed with the show's title and no
    /// guid: the show has a guid, so the move is refused, and it is fetched from where it was.
    func testAShowWithAGUIDRefusesANewFeedWithoutIt() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)

        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a"]))
        server.serve(newURL, feed(guid: nil, items: ["a", "takeover"]))
        try await repository.refreshShow(showID: show.id)
        var moved = await repository.movedFeedURL(showID: show.id)
        XCTAssertNil(moved)

        // The tampered reply leaves its own guid out as well: the show's is the one kept.
        server.serve(oldURL, feed(guid: nil, movedTo: newURL, items: ["a"]))
        try await self.repository(db, server).refreshShow(showID: show.id)
        moved = await repository.movedFeedURL(showID: show.id)
        XCTAssertNil(moved)
        // Or names another, which the new feed carries.
        server.serve(oldURL, feed(guid: "their-guid", movedTo: newURL, items: ["a"]))
        server.serve(newURL, feed(guid: "their-guid", items: ["a", "takeover"]))
        try await self.repository(db, server).refreshShow(showID: show.id)
        moved = await repository.movedFeedURL(showID: show.id)
        XCTAssertNil(moved)

        let episodes = try await guids(db, showID: show.id)
        XCTAssertEqual(episodes, ["a"])
        let activity = try await repository.loadActivity()
        XCTAssertFalse(activity.contains { if case .feedMoved = $0.event { true } else { false } })
        // Clean again, it is asked at its own address.
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        let before = server.asked.count
        try await self.repository(db, server).refreshShow(showID: show.id)
        XCTAssertEqual(Array(server.asked.dropFirst(before)), [oldURL])
    }

    /// A reply that leaves the guid out doesn't take the show's guid away.
    func testAShowKeepsItsGUIDWhenAReplyLeavesItOut() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)
        server.serve(oldURL, feed(guid: nil, items: ["a", "b"]))
        try await repository.refreshShow(showID: show.id)
        let kept = try await db.podcastGUID(showID: show.id)
        XCTAssertEqual(kept, guid)
    }

    func testAMoveFromHTTPSDownToHTTPIsRefused() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        let plain = "http://new.example.com/feed.xml"
        server.serve(oldURL, feed(guid: guid, movedTo: plain, items: ["a"]))
        server.serve(plain, feed(guid: guid, items: ["a", "b"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)
        try await repository.refreshShow(showID: show.id)
        let moved = await repository.movedFeedURL(showID: show.id)
        XCTAssertNil(moved)
        XCTAssertFalse(server.asked.contains(plain), "the http address isn't asked")

        // From http, a move to http or up to https is taken as before.
        XCTAssertTrue(PodcastRepository.FeedMove.allows(from: URL(string: plain)!, to: URL(string: "http://b.example.com/f")!))
        XCTAssertTrue(PodcastRepository.FeedMove.allows(from: URL(string: plain)!, to: URL(string: newURL)!))
        XCTAssertTrue(PodcastRepository.FeedMove.allows(from: URL(string: oldURL)!, to: URL(string: newURL)!))
    }

    /// Two feeds that each say they moved to the other: the show stays where it is, refresh
    /// after refresh, and Activity says nothing.
    func testTwoFeedsThatEachSayTheyMovedToTheOtherDontFlip() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: nil, items: ["a"]))
        let show = try await repository(db, server).importShow(from: oldURL)
        server.serve(oldURL, feed(guid: nil, movedTo: newURL, items: ["a"]))
        server.serve(newURL, feed(guid: nil, movedTo: oldURL, items: ["a"]))
        for _ in 0 ..< 3 {
            // A fresh run each time, as refusals are kept a run.
            let repository = repository(db, server)
            try await repository.refreshShow(showID: show.id)
            let moved = await repository.movedFeedURL(showID: show.id)
            XCTAssertNil(moved)
        }
        let activity = try await repository(db, server).loadActivity()
        XCTAssertFalse(activity.contains { if case .feedMoved = $0.event { true } else { false } })
    }

    /// A feed that moved to one that has itself moved on is followed to where the chain ends.
    func testAMoveIsFollowedToWhereItEnds() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        let last = "https://last.example.com/feed.xml"
        server.serve(oldURL, feed(guid: guid, movedTo: newURL, items: ["a"]))
        server.serve(newURL, feed(guid: guid, movedTo: last, items: ["a"]))
        server.serve(last, feed(guid: guid, items: ["a", "b"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)
        try await repository.refreshShow(showID: show.id)
        let moved = await repository.movedFeedURL(showID: show.id)
        XCTAssertEqual(moved, last)
    }

    /// A feed with another followed show's guid and a name of its own doesn't stop that show
    /// being followed.
    func testAFeedClaimingAnotherShowsGUIDDoesntStopItBeingFollowed() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        let claimer = "https://claimer.example.com/feed.xml"
        server.serve(claimer, feed(title: "Claimer", guid: guid, items: ["c"]))
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        let repository = repository(db, server)
        _ = try await repository.importShow(from: claimer)
        _ = try await repository.importShow(from: oldURL)
        let shows = try await db.loadShows()
        XCTAssertEqual(Set(shows.map(\.title)), ["Claimer", "Moving Show"])
    }

    func testWithoutGUIDsTheTitleDecides() {
        // A show with a guid is not a feed that leaves it out, whatever the title.
        let bare = try! RSSFeedParser.parse(data: Data(feed(guid: nil, items: ["a"]).utf8), sourceURL: URL(string: newURL)!)
        XCTAssertFalse(PodcastRepository.isSameShow(bare, podcastGUID: guid, title: "Moving Show"))
        let same = try! RSSFeedParser.parse(data: Data(feed(title: " moving show ", guid: nil, items: ["a"]).utf8), sourceURL: URL(string: newURL)!)
        XCTAssertTrue(PodcastRepository.isSameShow(same, podcastGUID: nil, title: "Moving Show"))
        XCTAssertFalse(PodcastRepository.isSameShow(same, podcastGUID: nil, title: "Another Show"))
        // A guid on both sides decides, whatever the titles.
        let renamed = try! RSSFeedParser.parse(data: Data(feed(title: "New Name", guid: guid, items: ["a"]).utf8), sourceURL: URL(string: newURL)!)
        XCTAssertTrue(PodcastRepository.isSameShow(renamed, podcastGUID: guid.uppercased(), title: "Moving Show"))
    }

    func testAShowIsFollowedOnceWhateverItsAddress() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        server.serve(newURL, feed(guid: guid, items: ["a"]))
        let repository = repository(db, server)
        _ = try await repository.importShow(from: oldURL)

        do {
            _ = try await repository.importShow(from: newURL)
            XCTFail("the same guid at another address is the show already followed")
        } catch let error as PodcastRepositoryError {
            XCTAssertEqual(error, .alreadyFollowing(title: "Moving Show"))
        }
        // Following its own address again refreshes it, as before.
        _ = try await repository.importShow(from: oldURL)
        // Another device's follow is followed, whatever it is here.
        _ = try await repository.importShow(from: newURL, followingSync: true)
    }

    func testTheAddressAFeedMovedToIsTheShowAlreadyFollowed() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        // No guids: only the move says they're one show.
        server.serve(oldURL, feed(guid: nil, items: ["a"]))
        let repository = repository(db, server)
        let show = try await repository.importShow(from: oldURL)
        server.serve(oldURL, feed(guid: nil, movedTo: newURL, items: ["a"]))
        server.serve(newURL, feed(guid: nil, items: ["a"]))
        try await repository.refreshShow(showID: show.id)

        do {
            _ = try await repository.importShow(from: newURL)
            XCTFail("the address it moved to is the show already followed")
        } catch let error as PodcastRepositoryError {
            XCTAssertEqual(error, .alreadyFollowing(title: "Moving Show"))
        }
    }

    func testAnImportCountsTheSameShowAtAnotherAddressAsHere() async throws {
        let db = try PodcastDatabase(preview: ())
        let server = Server()
        server.serve(oldURL, feed(guid: guid, items: ["a"]))
        server.serve(newURL, feed(guid: guid, items: ["a"]))
        let repository = repository(db, server)
        _ = try await repository.importShow(from: oldURL)

        let opml = """
        <?xml version="1.0"?><opml version="2.0"><body>
        <outline type="rss" text="Moving Show" xmlUrl="\(newURL)"/>
        </body></opml>
        """
        let result = try await repository.importShows(fromOPMLData: Data(opml.utf8))
        XCTAssertEqual(result.alreadyPresentCount, 1)
        let shows = try await db.loadShows()
        XCTAssertEqual(shows.count, 1)
    }

    /// What a directory's answer is read against: each followed show's address, where it
    /// moved, its guid, title and author; an unfollowed show isn't among them.
    func testFollowedShowsAreToldApartByAddressMoveGUIDTitleAndAuthor() async throws {
        let database = try PodcastDatabase(preview: ())
        var feed = ParsedFeed(title: "Night Schools", author: "Owen Lyall and Nora Pratt", summary: nil, artworkURL: nil, episodes: [])
        feed.podcastGUID = "G-TS"
        let showID = try await database.upsertFeed(feedURL: "https://library.example/ts", feed: feed)
        try await database.setMovedFeedURL(showID: showID, to: "https://new.example/ts")
        let identities = try await database.followedShowIdentities()
        XCTAssertEqual(identities, [FollowedShowIdentity(
            feedURL: "https://library.example/ts", movedToURL: "https://new.example/ts",
            podcastGUID: "G-TS", title: "Night Schools", author: "Owen Lyall and Nora Pratt"
        )])
    }
}

/// A feed whose `itunes:author` is empty is credited to its owner, so a directory's answer
/// for the same show (credited "Nora Pratt & Hugh B. Lassen") is found to be the followed one.
final class ShowOwnerAsAuthorTests: XCTestCase {
    private let feed = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
    <channel>
      <title>No Margin Show</title>
      <itunes:owner><itunes:name>Nora Pratt</itunes:name><itunes:email>owner@example.com</itunes:email></itunes:owner>
      <itunes:author></itunes:author>
      <item><title>Episode 1</title><guid>e1</guid><enclosure url="https://example.com/1.mp3" type="audio/mpeg"/></item>
    </channel>
    </rss>
    """

    func testAShowWithNoAuthorIsCreditedToItsOwner() throws {
        let parsed = try RSSFeedParser.parse(data: Data(feed.utf8), sourceURL: URL(string: "https://feed.example/na.xml")!)
        XCTAssertEqual(parsed.author, "Nora Pratt")
    }

    func testAFollowedShowWithNoAuthorIsFoundUnderTheDirectorysAddress() throws {
        let parsed = try RSSFeedParser.parse(data: Data(feed.utf8), sourceURL: URL(string: "https://feed.example/na.xml")!)
        let followed = FollowedShowIdentity(feedURL: "https://feed.example/na.xml", title: parsed.title, author: parsed.author)
        let apple = PodcastSearchResult(
            id: 1, title: "No Margin Show", author: "Nora Pratt & Hugh B. Lassen",
            feedURL: "https://feeds.other.example/nomargin.xml", artworkURL: nil
        )
        XCTAssertEqual(PodcastDirectory.followedShow(for: apple, in: [followed]), followed)
    }
}
