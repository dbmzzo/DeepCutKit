// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

final class PodcastIndexSearchTests: XCTestCase {
    /// The example key and secret from the Podcast Index API docs.
    private let credentials = PodcastIndexCredentials(
        key: "UXKCGDSYGUUEVQJSYDZH",
        secret: "yzJe2eE7XV-3eY576dyRZ6wXyAbndh6LUrCZ8KN|"
    )

    // MARK: - Signing

    func testAuthHeadersSignKeySecretAndWholeSecondDate() {
        let headers = PodcastIndexSearchService.authHeaders(
            credentials: credentials,
            now: Date(timeIntervalSince1970: 1_613_713_388.9)
        )

        XCTAssertEqual(headers["X-Auth-Key"], "UXKCGDSYGUUEVQJSYDZH")
        XCTAssertEqual(headers["X-Auth-Date"], "1613713388")
        // `shasum` of key + secret + "1613713388".
        XCTAssertEqual(headers["Authorization"], "73a1fffed61c1d30d858beb1fc48f355386449d2")
        // The host app's name: DeepCut in the app, the test runner's here.
        XCTAssertEqual(headers["User-Agent"]?.hasPrefix(EngineHost.name + "/"), true)
    }

    func testSearchRequestTargetsByTermWithQueryAndLimit() throws {
        let request = try PodcastIndexSearchService.makeSearchRequest(
            query: "badger & robin",
            limit: 25,
            credentials: credentials,
            now: Date(timeIntervalSince1970: 1_613_713_388)
        )

        let url = try XCTUnwrap(request.url)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "api.podcastindex.org")
        XCTAssertEqual(components.path, "/api/1.0/search/byterm")
        XCTAssertEqual(components.queryItems?.first { $0.name == "q" }?.value, "badger & robin")
        XCTAssertEqual(components.queryItems?.first { $0.name == "max" }?.value, "25")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "73a1fffed61c1d30d858beb1fc48f355386449d2")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testSearchWithoutCredentialsFailsBeforeAnyRequest() async {
        do {
            _ = try await PodcastIndexSearchService.search(query: "history", credentials: nil)
            XCTFail("Expected notConfigured")
        } catch {
            XCTAssertEqual(error as? PodcastIndexSearchError, .notConfigured)
        }
    }

    // MARK: - Parsing

    func testResultsMapFeedsAndSkipDeadOrIncompleteOnes() throws {
        let json = """
        {
          "status": "true",
          "feeds": [
            {
              "id": 75075,
              "title": "Badger University",
              "url": "https://feeds.example.com/badgeruniversity",
              "author": "Toby Vandelar",
              "ownerName": "The Unmistakable",
              "image": "https://example.com/image.jpg",
              "artwork": "https://example.com/artwork.jpg",
              "itunesId": 1234567890,
              "dead": 0
            },
            {
              "id": 2,
              "title": "Gone Quiet",
              "url": "https://example.com/dead.rss",
              "dead": 1
            },
            { "id": 3, "title": "No Address", "url": "", "dead": 0 },
            { "id": 4, "title": "  ", "url": "https://example.com/untitled.rss", "dead": 0 },
            {
              "id": 5,
              "title": "Owner Only",
              "url": "https://example.com/owner.rss",
              "author": "",
              "ownerName": "Some Owner",
              "image": "https://example.com/fallback.jpg",
              "artwork": "",
              "itunesId": null
            }
          ],
          "count": 5,
          "query": "badger",
          "description": "Found matching feeds."
        }
        """

        let results = try PodcastIndexSearchService.results(from: Data(json.utf8))

        XCTAssertEqual(results.map(\.id), [75075, 5])
        XCTAssertEqual(results[0], PodcastSearchResult(
            id: 75075,
            title: "Badger University",
            author: "Toby Vandelar",
            feedURL: "https://feeds.example.com/badgeruniversity",
            artworkURL: "https://example.com/artwork.jpg",
            ownerName: "The Unmistakable"
        ))
        XCTAssertEqual(results[1].author, "Some Owner")
        XCTAssertEqual(results[1].artworkURL, "https://example.com/fallback.jpg")
    }

    func testResultsWithNoFeedsAreEmpty() throws {
        let json = #"{"status":"true","feeds":[],"count":0,"query":"zzz","description":"No matches."}"#
        XCTAssertEqual(try PodcastIndexSearchService.results(from: Data(json.utf8)), [])
    }

    func testUnreadableReplyIsInvalidResponse() {
        XCTAssertThrowsError(try PodcastIndexSearchService.results(from: Data("Authorization header value either not set or blank.".utf8))) {
            XCTAssertEqual($0 as? PodcastIndexSearchError, .invalidResponse)
        }
    }

    // MARK: - Credentials

    func testCredentialsReadFromInfoDictionary() {
        let info: [String: Any] = [
            PodcastIndexCredentials.keyInfoKey: " KEY ",
            PodcastIndexCredentials.secretInfoKey: "SECRET"
        ]
        XCTAssertEqual(PodcastIndexCredentials(infoDictionary: info), PodcastIndexCredentials(key: "KEY", secret: "SECRET"))
    }

    func testBlankOrUnexpandedCredentialsCountAsMissing() {
        XCTAssertNil(PodcastIndexCredentials(infoDictionary: nil))
        XCTAssertNil(PodcastIndexCredentials(infoDictionary: [
            PodcastIndexCredentials.keyInfoKey: "",
            PodcastIndexCredentials.secretInfoKey: "SECRET"
        ]))
        XCTAssertNil(PodcastIndexCredentials(infoDictionary: [
            PodcastIndexCredentials.keyInfoKey: "$(PODCAST_INDEX_API_KEY)",
            PodcastIndexCredentials.secretInfoKey: "$(PODCAST_INDEX_API_SECRET)"
        ]))
    }

    // MARK: - Shows with their episodes

    func testAppleEpisodeAnswerIsRead() throws {
        let json = """
        {"resultCount": 3, "results": [
          {"kind": "podcast-episode", "collectionId": 7, "collectionName": "A History of Athens",
           "trackName": "001- In the Beginning", "feedUrl": "https://example.com/ruin.xml",
           "episodeGuid": "abc", "releaseDate": "2007-07-28T00:47:00Z", "trackTimeMillis": 709000,
           "artworkUrl160": "https://example.com/a160.jpg", "description": "Theseus and Medea."},
          {"kind": "podcast-episode", "collectionName": "No Feed", "trackName": "Lost", "episodeGuid": "x"},
          {"kind": "podcast-episode", "collectionName": "No GUID", "trackName": "Lost",
           "feedUrl": "https://example.com/other.xml"}
        ]}
        """
        let episodes = try iTunesPodcastSearchService.episodes(from: Data(json.utf8))
        XCTAssertEqual(episodes.count, 1, "One with no feed or no GUID can't be found in its feed")
        let episode = try XCTUnwrap(episodes.first)
        XCTAssertEqual(episode.title, "001- In the Beginning")
        XCTAssertEqual(episode.guid, "abc")
        XCTAssertEqual(episode.showTitle, "A History of Athens")
        XCTAssertEqual(episode.showID, 7)
        XCTAssertEqual(episode.duration, 709)
        XCTAssertEqual(episode.publishedAt, Date(timeIntervalSince1970: 1_185_583_620))
        XCTAssertEqual(episode.showArtworkURL, "https://example.com/a160.jpg")
        XCTAssertEqual(episode.notes, "Theseus and Medea.", "Read for whether it matched on its own words")
    }

    func testDirectoryEpisodesAreGroupedUnderTheirShows() {
        func show(_ id: Int64, _ feed: String) -> PodcastSearchResult {
            PodcastSearchResult(id: id, title: "Show \(id)", author: "A", feedURL: feed, artworkURL: nil)
        }
        func episode(_ guid: String, _ feed: String, show: String = "Found by Episode") -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: feed, guid: guid, title: guid, publishedAt: nil, duration: nil,
                showID: 99, showTitle: show, showArtworkURL: nil
            )
        }
        let groups = PodcastDirectory.grouped(
            shows: [show(1, "https://example.com/one"), show(2, "https://example.com/two")],
            episodes: [
                // Another spelling of show 2's address: still its episode.
                episode("a", "http://Example.com/two/"),
                episode("b", "https://example.com/three"),
                episode("c", "https://example.com/two"),
                episode("d", "https://example.com/two"),
                episode("a", "https://example.com/two"),
                episode("e", "https://example.com/three")
            ],
            perShow: 2
        )
        XCTAssertEqual(
            groups.map(\.show.id), [2, 99, 1],
            "The directory's shows with episodes, then one known by an episode, then one by name alone"
        )
        XCTAssertEqual(groups[2].episodes.map(\.guid), [])
        XCTAssertEqual(groups[0].episodes.map(\.guid), ["a", "c"], "Two at most, each once")
        // Every one it matched is kept with the show, for selecting them all.
        XCTAssertEqual(groups[0].matched.count, groups[0].matchCount)
        XCTAssertEqual(Array(groups[0].matched.prefix(2)).map(\.guid), ["a", "c"])
        XCTAssertEqual(groups[1].show.title, "Found by Episode")
        XCTAssertEqual(groups[1].episodes.map(\.guid), ["b", "e"])
        // How many the directory matched for each, past the few shown, each once.
        XCTAssertEqual(groups.map(\.matchCount), [3, 2, 0])
    }

    /// Shows with matched episodes come first, always, each part in the
    /// directory's order; shows matched by name alone follow.
    func testShowsWithEpisodesComeBeforeShowsMatchedByNameAlone() {
        func show(_ id: Int64) -> PodcastSearchResult {
            PodcastSearchResult(id: id, title: "Show \(id)", author: nil, feedURL: "https://example.com/\(id)", artworkURL: nil)
        }
        func episode(_ guid: String, of id: Int64) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/\(id)", guid: guid, title: guid, publishedAt: nil, duration: nil,
                showID: id, showTitle: "Show \(id)", showArtworkURL: nil
            )
        }
        let groups = PodcastDirectory.grouped(
            shows: [show(1), show(2), show(3), show(4), show(5)],
            episodes: [episode("a", of: 4), episode("b", of: 2), episode("c", of: 9), episode("d", of: 4)],
            perShow: 3
        )
        XCTAssertEqual(groups.map(\.show.id), [2, 4, 9, 1, 3, 5])
    }

    /// An episode Apple found only by its show's name is listed among the
    /// show's first few where it falls, but isn't counted past them.
    func testEpisodesMatchedOnlyByTheirShowsNameAreNotCounted() {
        func episode(_ guid: String, title: String, notes: String?) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/fresh", guid: guid, title: title, publishedAt: nil, duration: nil,
                showID: 7, showTitle: "Open Door", showArtworkURL: nil, notes: notes
            )
        }
        let query = EpisodeSearchQuery.parse("open door kqr")
        let ownShow = episode("1", title: "Remembering a poet", notes: "Penny Stone talks with a poet.")
        let onAir = episode("2", title: "A novelist", notes: "This is Open Door.")
        let guest = episode("3", title: "KQR's own reporter on the year", notes: "")
        let unread = episode("4", title: "Another", notes: nil)
        XCTAssertTrue(ownShow.matchesOnlyShowName(query))
        XCTAssertTrue(onAir.matchesOnlyShowName(query), "Its own text holds only words its show's name has")
        XCTAssertFalse(guest.matchesOnlyShowName(query), "Its own title holds a word the show's name doesn't")
        XCTAssertFalse(unread.matchesOnlyShowName(query), "Nothing to read: counted")

        let fairfax = DirectoryEpisodeResult(
            feedURL: "https://example.com/ellis", guid: "m", title: "John Fairfax", publishedAt: nil, duration: nil,
            showID: 8, showTitle: "Ellis Grant Needs a Friend", showArtworkURL: nil, notes: ""
        )
        XCTAssertFalse(fairfax.matchesOnlyShowName(.parse("ellis fairfax")))

        let more = (5 ... 9).map { episode("\($0)", title: "Episode \($0)", notes: "An interview.") }
        let groups = PodcastDirectory.grouped(
            shows: [PodcastSearchResult(id: 7, title: "Open Door", author: "KQR", feedURL: "https://example.com/fresh", artworkURL: nil)],
            episodes: [ownShow, onAir, guest] + more + [unread],
            perShow: 3,
            query: "open door kqr"
        )
        XCTAssertEqual(groups[0].episodes.map(\.guid), ["1", "2", "3"], "Listed where they fall")
        XCTAssertEqual(groups[0].matched.map(\.guid), ["1", "2", "3", "4"], "Past the first few, only those counted")
        XCTAssertEqual(groups[0].matchCount, 4)
    }

    /// New List… from Search's selection is named with the words searched.
    func testANewListFromSearchIsNamedWithTheWords() {
        XCTAssertEqual(EpisodeSearchQuery.suggestedListName(for: "ruth f. hartwell"), "Ruth F Hartwell")
        XCTAssertEqual(EpisodeSearchQuery.suggestedListName(for: "RFH guest"), "RFH Guest")
    }

    /// Podcast Index can't be asked for episodes, and the words go nowhere else.
    func testEpisodeSearchNamesAStoreOnlyWhenGivenOne() throws {
        let own = try XCTUnwrap(iTunesPodcastSearchService.episodeSearchURL(query: " gravel ", limit: 200, store: nil))
        let ownItems = try XCTUnwrap(URLComponents(url: own, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(own.host, "itunes.apple.com")
        XCTAssertNil(ownItems.first { $0.name == "country" })
        XCTAssertEqual(ownItems.first { $0.name == "term" }?.value, "gravel")

        let british = try XCTUnwrap(iTunesPodcastSearchService.episodeSearchURL(query: "gravel", limit: 200, store: "gb"))
        let britishItems = try XCTUnwrap(URLComponents(url: british, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(british.host, "itunes.apple.com")
        XCTAssertEqual(britishItems.first { $0.name == "country" }?.value, "gb")
        XCTAssertEqual(britishItems.first { $0.name == "term" }?.value, "gravel")

        XCTAssertNil(iTunesPodcastSearchService.episodeSearchURL(query: "  ", limit: 200, store: "gb"))
    }

    func testStoresAnswersAreJoinedWithEachEpisodeOnce() {
        func episode(_ guid: String, _ feed: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: feed, guid: guid, title: guid, publishedAt: nil, duration: nil,
                showID: nil, showTitle: "Show", showArtworkURL: nil
            )
        }
        let joined = iTunesPodcastSearchService.joined([
            [episode("a", "https://example.com/one"), episode("b", "https://example.com/one")],
            [],
            // The same episode under another spelling of its feed, and one only this store has.
            [episode("b", "http://example.com/one/"), episode("c", "https://example.com/two"), episode("a", "https://example.com/two")]
        ])
        XCTAssertEqual(joined.map(\.guid), ["a", "b", "c", "a"])
        XCTAssertEqual(joined.map(\.feedURL).last, "https://example.com/two")
    }

    func testTheStoreIsTheReadersChoiceAndTheStandardOneUntilThen() throws {
        let suite = "store-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(ApplePodcastStore.current(in: defaults), "us")
        defaults.set("de", forKey: ApplePodcastStore.defaultsKey)
        XCTAssertEqual(ApplePodcastStore.current(in: defaults), "de")
        defaults.set("zz", forKey: ApplePodcastStore.defaultsKey)
        XCTAssertEqual(ApplePodcastStore.current(in: defaults), "us")

        // A reader who never chose sends no country, as before there was a choice.
        XCTAssertNil(ApplePodcastStore.parameter(for: "us"))
        XCTAssertEqual(ApplePodcastStore.parameter(for: "de"), "de")

        XCTAssertEqual(ApplePodcastStore.asked(first: "us"), ["us", "gb", "au"])
        XCTAssertEqual(ApplePodcastStore.asked(first: "de"), ["de", "us", "gb"])
        XCTAssertEqual(ApplePodcastStore.asked(first: "gb"), ["gb", "us", "au"])

        XCTAssertEqual(Set(ApplePodcastStore.codes).count, ApplePodcastStore.codes.count)
        XCTAssertEqual(ApplePodcastStore.name(of: "de", locale: Locale(identifier: "en_US")), "Germany")
        let listed = ApplePodcastStore.listed(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(listed.count, ApplePodcastStore.codes.count)
        XCTAssertEqual(listed.first, "ar")
    }

    func testPersonSearchTargetsByPersonAndReadsItsEpisodes() throws {
        let request = try PodcastIndexSearchService.makeSearchRequest(
            query: "Ruth F. Hartwell", limit: 100, credentials: credentials,
            now: Date(timeIntervalSince1970: 1_613_713_388), path: "search/byperson"
        )
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "api.podcastindex.org")
        XCTAssertEqual(components.path, "/api/1.0/search/byperson")
        XCTAssertEqual(components.queryItems?.first { $0.name == "q" }?.value, "Ruth F. Hartwell")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))

        let reply = """
        {"status":"true","count":4,"items":[
          {"id":1,"title":"A Guest","guid":"g-1","datePublished":1700000000,"duration":3600,
           "feedId":77,"feedUrl":"https://example.com/feed","feedTitle":"The Show","feedImage":"https://example.com/a.jpg"},
          {"id":2,"title":"No Date","guid":"g-2","datePublished":0,"duration":0,
           "feedUrl":"https://example.com/feed","feedTitle":"The Show","feedImage":"","image":"https://example.com/e.jpg"},
          {"id":3,"title":"No Guid","guid":"","feedUrl":"https://example.com/feed","feedTitle":"The Show"},
          {"id":4,"title":"No Feed","guid":"g-4","feedTitle":"The Show"}
        ]}
        """
        let episodes = try PodcastIndexSearchService.episodes(from: Data(reply.utf8))
        XCTAssertEqual(episodes.map(\.guid), ["g-1", "g-2"])
        XCTAssertEqual(episodes[0].publishedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(episodes[0].duration, 3600)
        XCTAssertEqual(episodes[0].showID, 77)
        XCTAssertEqual(episodes[0].showTitle, "The Show")
        XCTAssertEqual(episodes[0].showArtworkURL, "https://example.com/a.jpg")
        XCTAssertNil(episodes[1].publishedAt)
        XCTAssertNil(episodes[1].duration)
        XCTAssertEqual(episodes[1].showArtworkURL, "https://example.com/e.jpg")

        XCTAssertEqual(try PodcastIndexSearchService.episodes(from: Data(#"{"status":"true"}"#.utf8)), [])
        XCTAssertThrowsError(try PodcastIndexSearchService.episodes(from: Data("nope".utf8))) {
            XCTAssertEqual($0 as? PodcastIndexSearchError, .invalidResponse)
        }
    }

    func testPersonSearchWithoutCredentialsFailsBeforeAnyRequest() async {
        do {
            _ = try await PodcastIndexSearchService.searchEpisodesByPerson(query: "someone", credentials: nil)
            XCTFail("expected notConfigured")
        } catch {
            XCTAssertEqual(error as? PodcastIndexSearchError, .notConfigured)
        }
    }

    func testBothNeedsAKeyAndTakesEachAnswerInTurn() {
        XCTAssertEqual(PodcastDirectory.both.inEffect(podcastIndexAvailable: true), .both)
        XCTAssertEqual(PodcastDirectory.both.inEffect(podcastIndexAvailable: false), .apple)
        XCTAssertTrue(PodcastDirectory.both.asksApple)
        XCTAssertTrue(PodcastDirectory.apple.asksApple)
        XCTAssertFalse(PodcastDirectory.podcastIndex.asksApple)

        func episode(_ guid: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/feed", guid: guid, title: guid, publishedAt: nil,
                duration: nil, showID: nil, showTitle: "Show", showArtworkURL: nil
            )
        }
        let byWords = [episode("a"), episode("b"), episode("c")]
        let byPerson = [episode("x"), episode("a"), episode("y"), episode("z")]
        XCTAssertEqual(PodcastDirectory.alternated(byWords, byPerson).map(\.guid), ["a", "x", "b", "c", "y", "z"])
        XCTAssertEqual(PodcastDirectory.alternated([], byPerson).map(\.guid), ["x", "a", "y", "z"])
        XCTAssertEqual(PodcastDirectory.alternated(byWords, []).map(\.guid), ["a", "b", "c"])
    }

    /// Under Both, a show's own episodes stand newest first, whichever answer named
    /// them; the shows keep the order the turns gave them.
    func testBothKeepsAShowsEpisodesNewestFirst() {
        func episode(_ guid: String, _ feed: String, daysAgo: Double?) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/\(feed)", guid: guid, title: guid,
                publishedAt: daysAgo.map { Date(timeIntervalSince1970: 1_000_000_000 - $0 * 86_400) },
                duration: nil, showID: nil, showTitle: feed, showArtworkURL: nil
            )
        }
        let apple = [episode("647", "msp", daysAgo: 1), episode("646", "msp", daysAgo: 12), episode("g1", "guest", daysAgo: 30), episode("645", "msp", daysAgo: 19)]
        let index = [episode("587", "msp", daysAgo: 370), episode("648", "msp", daysAgo: 0), episode("old", "msp", daysAgo: nil)]
        let joined = PodcastDirectory.inShowOrder(PodcastDirectory.alternated(apple, index))
        XCTAssertEqual(joined.map(\.guid), ["648", "647", "646", "645", "587", "old", "g1"])
        let groups = PodcastDirectory.grouped(shows: [], episodes: joined, perShow: 3)
        XCTAssertEqual(groups.map(\.show.title), ["msp", "guest"])
        XCTAssertEqual(groups[0].episodes.map(\.guid), ["648", "647", "646"])
    }

    /// Every show whose author or owner names the person searched for is their own, folded
    /// after the shows they appear on; a name in a title, or a word that only starts a credit,
    /// is no claim.
    func testAPersonsOwnShowsAreFoldedAfterTheirAppearances() {
        func show(_ feed: String, author: String?, owner: String? = nil) -> PodcastSearchResult {
            PodcastSearchResult(id: Int64(abs(feed.hashValue % 100_000)), title: feed, author: author,
                                feedURL: "https://example.com/\(feed)", artworkURL: nil, ownerName: owner)
        }
        func episode(_ guid: String, _ feed: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/\(feed)", guid: guid, title: guid, publishedAt: nil,
                duration: nil, showID: nil, showTitle: feed, showArtworkURL: nil
            )
        }
        // Spread over several feeds, none holding half: the rule of one feed past half missed it.
        let shows = [
            show("nomargin", author: "Nora Pratt & Hugh B. Lassen"),
            show("marginal", author: "Nora Pratt"),
            show("nightschools", author: "Owen Lyall and Nora Pratt"),
            show("podcasting20", author: "Podcastindex.org", owner: "Nora Pratt"),
            show("notnora", author: "Ellen Marsh"),
            show("vasko", author: "Sam Vasko"),
            show("quiet", author: "Nora Pratt")
        ]
        let episodes = (0 ..< 41).map { episode("na\($0)", "nomargin") }
            + (0 ..< 35).map { episode("mf\($0)", "marginal") }
            + [episode("ts", "nightschools"), episode("p20", "podcasting20"), episode("x", "notnora"),
               episode("svk", "vasko"), episode("only", "byepisode")]
        let groups = PodcastDirectory.grouped(shows: shows, episodes: episodes, perShow: 3, query: "nora pratt")
        XCTAssertEqual(groups.map(\.show.title),
                       ["notnora", "vasko", "byepisode", "nomargin", "marginal", "nightschools", "podcasting20", "quiet"])
        XCTAssertEqual(groups.map(\.isFolded), [false, false, false, true, true, true, true, false])
        XCTAssertEqual(groups[3].matched.count, 41)

        // Full stops, capitals and accents aside; a word starting a credit is no name.
        XCTAssertTrue(PodcastDirectory.isOwnShow(show("trio", author: "Grant Ashworth, Lauren Pelkey, Ruth F Hartwell"), of: "Ruth F. Hartwell"))
        XCTAssertTrue(PodcastDirectory.isOwnShow(show("x", author: "René Aldéco"), of: "rene aldeco"))
        XCTAssertFalse(PodcastDirectory.isOwnShow(show("hist", author: "History Cabinet"), of: "history"))
        XCTAssertFalse(PodcastDirectory.isOwnShow(show("qrad", author: "QRaD"), of: "Kim Salerno"))
        // A publisher of one word, and a show searched for by its own title, aren't folded.
        XCTAssertFalse(PodcastDirectory.isOwnShow(show("morning", author: "KQR"), of: "kqr"))
        let brainonomics = PodcastSearchResult(id: 1, title: "Brainonomics Radio", author: "Brainonomics Radio + Knitters",
                                               feedURL: "https://example.com/f", artworkURL: nil)
        XCTAssertFalse(PodcastDirectory.isOwnShow(brainonomics, of: "Brainonomics Radio"))

        // Their own shows alone: nothing else to stand out, so nothing folds.
        let alone = PodcastDirectory.grouped(shows: Array(shows.prefix(2)), episodes: Array(episodes.prefix(76)), perShow: 3, query: "Nora Pratt")
        XCTAssertEqual(alone.map(\.isFolded), [false, false])
    }

    /// One row a show: two results of one show (one feed at two addresses with the same guid
    /// and title, or the same title and author) are one row, and a followed show known at
    /// another address, or where its feed moved, is listed at its own address, so it reads as
    /// followed and isn't offered again.
    func testAShowIsListedOnceAndAFollowedShowAtItsOwnAddress() {
        func show(_ title: String, _ feed: String, author: String? = nil, guid: String? = nil) -> PodcastSearchResult {
            PodcastSearchResult(id: Int64(abs(feed.hashValue % 100_000)), title: title, author: author,
                                feedURL: "https://\(feed)", artworkURL: nil, podcastGUID: guid)
        }
        func episode(_ guid: String, _ feed: String, show: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(feedURL: "https://\(feed)", guid: guid, title: guid, publishedAt: nil,
                                   duration: nil, showID: nil, showTitle: show, showArtworkURL: nil)
        }
        let apple = [show("Night Schools", "apple.example/ts", author: "Owen Lyall and Nora Pratt"),
                     show("No Margin Show", "nomargin.example/rss", author: "Nora Pratt & Hugh B. Lassen")]
        let index = [show("Night Schools", "index.example/ts", author: "Newsdesk", guid: "G-TS"),
                     show("No Margin Show", "mirror.example/na", author: "Nora Pratt", guid: "G-NA2"),
                     show("Night Schools", "other.example/ts", author: "Someone Else", guid: "G-OTHER")]
        let shows = PodcastDirectory.joined(apple, index)
        XCTAssertEqual(shows.map(\.feedURL), ["https://apple.example/ts", "https://nomargin.example/rss",
                                               "https://index.example/ts", "https://other.example/ts"],
                       "No Margin once by title and a name in its credits; Night Schools with no name in common is kept")

        let followed = [
            FollowedShowIdentity(feedURL: "https://library.example/ts", podcastGUID: "g-ts", title: "night schools", author: "Owen Lyall and Nora Pratt"),
            FollowedShowIdentity(feedURL: "https://old.example/moved", movedToURL: "https://new.example/moved", title: "Moved Show")
        ]
        let episodes = [episode("ts1", "index.example/ts", show: "Night Schools"),
                        episode("ts1", "apple.example/ts", show: "Night Schools"),
                        episode("m1", "new.example/moved", show: "Moved Show"),
                        episode("na1", "mirror.example/na", show: "No Margin Show")]
        // Every address is handed over, the joined-away ones too, so their episodes find the row.
        let groups = PodcastDirectory.grouped(shows: apple + index, episodes: episodes, perShow: 3, followed: followed)
        XCTAssertEqual(groups.map(\.show.feedURL), ["https://library.example/ts", "https://nomargin.example/rss",
                                                     "https://old.example/moved", "https://other.example/ts"])
        XCTAssertEqual(groups[0].episodes.map(\.guid), ["ts1"], "one episode at two addresses is listed once")
        XCTAssertEqual(groups[1].episodes.map(\.guid), ["na1"])
        XCTAssertEqual(groups[2].episodes.map(\.guid), ["m1"])
    }

    func testDirectoryDefaultsToAppleAndHonorsSavedPick() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PodcastIndexSearchTests.\(UUID().uuidString)"))

        XCTAssertEqual(PodcastDirectory.current(in: defaults, podcastIndexAvailable: true), .apple)

        defaults.set(PodcastDirectory.podcastIndex.rawValue, forKey: PodcastDirectory.defaultsKey)
        XCTAssertEqual(PodcastDirectory.current(in: defaults, podcastIndexAvailable: true), .podcastIndex)

        defaults.set("somethingElse", forKey: PodcastDirectory.defaultsKey)
        XCTAssertEqual(PodcastDirectory.current(in: defaults, podcastIndexAvailable: true), .apple)
    }

    func testPodcastIndexPickFallsBackToAppleWithoutAKey() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PodcastIndexSearchTests.\(UUID().uuidString)"))
        defaults.set(PodcastDirectory.podcastIndex.rawValue, forKey: PodcastDirectory.defaultsKey)

        XCTAssertEqual(PodcastDirectory.current(in: defaults, podcastIndexAvailable: false), .apple)
    }
    /// A directory episode is found in its feed by GUID, or where the feed names it afresh
    /// (moved hosts), by its title and a date within a day, if only one fits.
    func testADirectoryEpisodeIsFoundInItsFeedByTitleAndDateWhereTheGUIDsDiffer() {
        func episode(_ guid: String, _ title: String, _ day: Double) -> PodcastEpisode {
            PodcastEpisode(
                id: -1, showID: 0, guid: guid, title: title, showTitle: "Show", episodeDescription: "",
                audioURL: "https://example.com/\(guid).mp3", publishedAt: Date(timeIntervalSince1970: 1_650_000_000 + day * 86_400),
                duration: 60, state: .empty, episodeArtworkURL: nil, showArtworkURL: nil, isHidden: false, isSaved: false
            )
        }
        func result(_ guid: String, _ title: String) -> DirectoryEpisodeResult {
            DirectoryEpisodeResult(
                feedURL: "https://example.com/feed", guid: guid, title: title,
                publishedAt: Date(timeIntervalSince1970: 1_650_000_000 + 3_600), duration: 60,
                showID: nil, showTitle: "Show", showArtworkURL: nil
            )
        }
        let feed = [episode("gid://a", "John Fairfax", 0), episode("gid://b", "Another", 0), episode("gid://c", "Twice", 0), episode("gid://d", "twice", 0.5)]
        XCTAssertEqual(result("gid://b", "Renamed").match(in: feed)?.guid, "gid://b")
        XCTAssertEqual(result("ce2bc53f", "John Fairfax ").match(in: feed)?.guid, "gid://a")
        XCTAssertNil(result("ce2bc53f", "Twice").match(in: feed))
        XCTAssertNil(result("ce2bc53f", "Someone Else").match(in: feed))
        XCTAssertNil(result("ce2bc53f", "John Fairfax").match(in: [episode("gid://a", "John Fairfax", 3)]))
    }
}
