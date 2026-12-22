// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import XCTest
@testable import DeepCutKit

/// Search through the full-text index, end to end: feeds go in through `upsertFeed`, searches
/// come out of the same list queries the app runs.
final class EpisodeSearchIndexTests: XCTestCase {
    private let comedyURL = "https://example.com/comedy.rss"
    private let historyURL = "https://example.com/history.rss"

    private func makeLibrary() async throws -> (database: PodcastDatabase, comedy: Int64, history: Int64) {
        let database = try PodcastDatabase(preview: ())
        let comedy = try await database.upsertFeed(feedURL: comedyURL, feed: comedyFeed(title: "Comedy Clip Clop"))
        let history = try await database.upsertFeed(
            feedURL: historyURL,
            feed: ParsedFeed(
                title: "Natural History",
                author: nil,
                summary: nil,
                artworkURL: nil,
                episodes: [
                    episode("marlow", title: "Marlow's Voyage", notes: "", day: 4),
                    episode("barnaby", title: "Barnaby and the Islands", notes: "", day: 5)
                ]
            )
        )
        try await database.indexAllEpisodesForSearch()
        return (database, comedy, history)
    }

    private func comedyFeed(title: String) -> ParsedFeed {
        ParsedFeed(
            title: title,
            author: nil,
            summary: nil,
            artworkURL: nil,
            episodes: [
                episode("live", title: "Carl Tuna Live", notes: "Recorded at the theatre.", day: 1),
                episode("recipes", title: "Tuna Recipes from Carl", notes: "<p><strong>Baking.</strong></p>", day: 2),
                episode("holiday", title: "Holiday Spectacular", notes: "With Carl Tuna and friends.", day: 3)
            ]
        )
    }

    private func episode(_ guid: String, title: String, notes: String, day: Int) -> ParsedEpisode {
        ParsedEpisode(
            guid: guid,
            title: title,
            description: notes,
            audioURL: "https://example.com/\(guid).mp3",
            publishedAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + day * 86_400)),
            duration: 600,
            artworkURL: nil
        )
    }

    /// Guids of what a list query returns, best match first.
    private func find(
        _ text: String,
        in database: PodcastDatabase,
        showIDs: Set<Int64>? = nil,
        sort: EpisodeSortOption = .newestFirst,
        relevance: Bool = true,
        limit: Int? = nil
    ) async throws -> [String] {
        var spec = EpisodeQuerySpec(scope: .init(showIDs: showIDs), settings: .init(sort: sort))
        if relevance {
            spec.findText = text
        } else {
            spec.settings.searchText = text
        }
        spec.page = limit.map { EpisodeQuerySpec.Page(limit: $0) }
        return try await database.loadEpisodes(spec).map(\.guid)
    }

    /// A match line is anchored on a longer word where there is one, not on an initial that
    /// starts any word.
    func testAMatchLineIsNotAnchoredOnAnInitial() {
        let notes = "Another year has flown by, and here are the best bits, with Ruth F. Hartwell and friends."
        let line = EpisodeSearchQuery.parse("ruth f. hartwell").snippet(in: notes, radius: 20)
        XCTAssertEqual(line?.hasPrefix("…"), true, line ?? "")
        XCTAssertEqual(line?.contains("Ruth"), true, line ?? "")
        XCTAssertEqual(EpisodeSearchQuery.parse("f").snippet(in: "Five fish"), "Five fish")
    }

    func testWordsPhrasesExclusionsAndOr() async throws {
        let library = try await makeLibrary()
        let database = library.database

        let anyOrder = try await find("carl tuna", in: database)
        XCTAssertEqual(Set(anyOrder), ["live", "recipes", "holiday"])

        // Together and in order; the title hit ranks above the one in the notes.
        let phrase = try await find("\"carl tuna\"", in: database)
        XCTAssertEqual(phrase, ["live", "holiday"])

        let leftOut = try await find("\"carl tuna\" -holiday", in: database)
        XCTAssertEqual(leftOut, ["live"])
        let leftOutOfNotes = try await find("carl -theatre -baking", in: database)
        XCTAssertEqual(leftOutOfNotes, ["holiday"])

        let either = try await find("marlow OR barnaby", in: database)
        XCTAssertEqual(Set(either), ["marlow", "barnaby"])

        let onlyLeavingOut = try await find("-carl", in: database)
        XCTAssertEqual(Set(onlyLeavingOut), ["marlow", "barnaby"])
    }

    func testHundredsOfExclusionsStillSearch() async throws {
        let database = try await makeLibrary().database
        let manyLeftOut = (0..<600).map { "-word\($0)" }.joined(separator: " ")

        let found = try await find("carl -holiday " + manyLeftOut, in: database)
        XCTAssertEqual(Set(found), ["live", "recipes"])
    }

    func testWordsInOtherScriptsFindTheirEpisodes() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/hebrew.rss",
            feed: ParsedFeed(
                title: "ספרי גשם",
                author: nil,
                summary: nil,
                artworkURL: nil,
                episodes: [
                    episode("israel", title: "ישראל והעולם", notes: "", day: 1),
                    episode("money", title: "כסף ועבודה", notes: "", day: 2)
                ]
            )
        )
        _ = try await database.upsertFeed(feedURL: historyURL, feed: comedyFeed(title: "Comedy Clip Clop"))
        try await database.indexAllEpisodesForSearch()

        let hebrew = try await find("ישראל", in: database)
        XCTAssertEqual(hebrew, ["israel"])
        let emoji = try await find("🎧", in: database)
        XCTAssertEqual(emoji, [], "Nothing searchable matches nothing, not everything")
    }

    /// Vowel signs and points reach the index as typed, so words that carry them are found; Latin
    /// accents fold away on both sides, so "cafe" and "café" find each other.
    func testWordsWithMarksFindTheirEpisodes() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/marks.rss",
            feed: ParsedFeed(
                title: "Many Tongues",
                author: nil,
                summary: nil,
                artworkURL: nil,
                episodes: [
                    episode("hindi", title: "हिन्दी भाषा का इतिहास", notes: "", day: 1),
                    episode("thai", title: "กินข้าว ด้วยกัน", notes: "", day: 2),
                    episode("pointed", title: "שָׁלוֹם עֲלֵיכֶם", notes: "", day: 3),
                    episode("accented", title: "Café Society", notes: "", day: 4),
                    episode("plain", title: "Cafe Racer", notes: "", day: 5)
                ]
            )
        )
        try await database.indexAllEpisodesForSearch()

        let hindi = try await find("हिन्दी", in: database)
        XCTAssertEqual(hindi, ["hindi"])
        let thai = try await find("กิน", in: database)
        XCTAssertEqual(thai, ["thai"])
        let pointed = try await find("שָׁלוֹם", in: database)
        XCTAssertEqual(pointed, ["pointed"])
        let unaccented = try await find("cafe", in: database)
        XCTAssertEqual(Set(unaccented), ["accented", "plain"])
        let accented = try await find("café", in: database)
        XCTAssertEqual(Set(accented), ["accented", "plain"])
    }

    /// Words match where a word starts — the way a find reads while it's being typed — and
    /// exclusions mean exactly what was typed.
    func testWordStartMatching() async throws {
        let database = try await makeLibrary().database

        // A quote still open is a phrase being typed; closed, its last word is whole.
        let partway = try await find("\"carl tu", in: database)
        XCTAssertEqual(partway, ["live", "holiday"])
        let closedPartway = try await find("\"carl tu\"", in: database)
        XCTAssertEqual(closedPartway, [])
        let closedWhole = try await find("\"carl tuna\"", in: database)
        XCTAssertEqual(closedWhole, ["live", "holiday"])
        let prefixLeftOut = try await find("carl -holi", in: database)
        XCTAssertEqual(Set(prefixLeftOut), ["live", "recipes"])
        let typoLeftOut = try await find("carl -holidya", in: database)
        XCTAssertEqual(Set(typoLeftOut), ["live", "recipes", "holiday"])
    }

    /// Words of three letters or more also match partway into a title word, ranked after matches
    /// where a word starts; shorter ones don't, and notes and show names don't.
    func testMidWordMatchingInTitles() async throws {
        let database = try PodcastDatabase(preview: ())
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/talk.rss",
            feed: ParsedFeed(
                title: "Broadcast Hour",
                author: nil,
                summary: nil,
                artworkURL: nil,
                episodes: [
                    episode("origins", title: "Podcast Origins", notes: "", day: 3),
                    episode("party", title: "Cast Party", notes: "", day: 1),
                    episode("weather", title: "Weather", notes: "Cast iron skies; a forecast.", day: 2)
                ]
            )
        )
        try await database.indexAllEpisodesForSearch()

        let ranked = try await find("cast", in: database)
        XCTAssertEqual(ranked, ["party", "weather", "origins"])
        let count = try await database.countEpisodes(EpisodeQuerySpec(settings: .init(searchText: "cast")))
        XCTAssertEqual(count, 3)

        let leftOut = try await find("-cast", in: database)
        XCTAssertEqual(leftOut, [])
        let tooShort = try await find("as", in: database)
        XCTAssertEqual(tooShort, [])
        // "roadcast" is only inside the show's name; "orecast" only inside the notes.
        let showName = try await find("roadcast", in: database)
        XCTAssertEqual(showName, [])
        let notes = try await find("orecast", in: database)
        XCTAssertEqual(notes, [])
    }

    /// Notes are indexed as text, not markup, so a tag name finds nothing.
    func testNotesAreIndexedWithoutMarkup() async throws {
        let database = try await makeLibrary().database
        let markup = try await find("strong", in: database)
        XCTAssertEqual(markup, [])
        let words = try await find("baking", in: database)
        XCTAssertEqual(words, ["recipes"])
    }

    /// A show's name finds its episodes where the list spans shows; on the show's own list it
    /// would match every row, so it doesn't count there.
    func testShowNamesCountOnlyAcrossShows() async throws {
        let library = try await makeLibrary()

        let everywhere = try await find("clop", in: library.database)
        XCTAssertEqual(Set(everywhere), ["live", "recipes", "holiday"])
        let onItsPage = try await find("clop", in: library.database, showIDs: [library.comedy])
        XCTAssertEqual(onItsPage, [])
        let leftOut = try await find("-clop", in: library.database)
        XCTAssertEqual(Set(leftOut), ["marlow", "barnaby"])
    }

    /// A list with text keeps its own sort and pages like any other; the count covers every match.
    func testTextListsKeepTheirSortAndPage() async throws {
        let database = try await makeLibrary().database

        let oldestFirst = try await find("carl", in: database, sort: .oldestFirst, relevance: false, limit: 2)
        XCTAssertEqual(oldestFirst, ["live", "recipes"])
        let count = try await database.countEpisodes(EpisodeQuerySpec(settings: .init(sort: .oldestFirst, searchText: "carl")))
        XCTAssertEqual(count, 3)
    }

    /// The index follows the library: a renamed show re-indexes its episodes as the refresh lands,
    /// and a removed show's episodes leave it.
    func testIndexFollowsRenamesAndRemovals() async throws {
        let library = try await makeLibrary()
        let database = library.database

        _ = try await database.upsertFeed(feedURL: comedyURL, feed: comedyFeed(title: "Old Archive"))
        let renamed = try await find("archive", in: database)
        XCTAssertEqual(Set(renamed), ["live", "recipes", "holiday"])
        let oldName = try await find("clop", in: database)
        XCTAssertEqual(oldName, [])

        try await database.deleteShow(showID: library.history)
        let removed = try await database.matchingEpisodeIDs(searchText: "marlow OR barnaby")
        XCTAssertEqual(removed, [])
    }

    /// Lists already in memory ask which of their episodes match, best first.
    func testMatchingAmongGivenEpisodes() async throws {
        let library = try await makeLibrary()
        let database = library.database
        let comedyEpisodes = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [library.comedy])))
        let byGUID = Dictionary(uniqueKeysWithValues: comedyEpisodes.map { ($0.guid, $0.id) })

        let ids = try await database.matchingEpisodeIDs(
            searchText: "\"carl tuna\"",
            among: [byGUID["holiday"]!, byGUID["recipes"]!]
        )
        XCTAssertEqual(ids, [byGUID["holiday"]!])
    }

    /// The library's search answers a show at a time: each show's best few matching episodes
    /// and how many matched, hidden ones left out, a show's name not counted as its episodes'.
    func testSearchByShowGroupsCapsAndCounts() async throws {
        let library = try await makeLibrary()
        let database = library.database

        let hits = try await database.searchByShow(text: "carl", perShow: 2)
        XCTAssertEqual(hits.map(\.showID), [library.comedy])
        XCTAssertEqual(hits.first?.episodeIDs.count, 2, "The best two of three")
        XCTAssertEqual(hits.first?.matchCount, 3)

        let across = try await database.searchByShow(text: "carl OR marlow", perShow: 3)
        XCTAssertEqual(Set(across.map(\.showID)), [library.comedy, library.history])
        XCTAssertEqual(across.first { $0.showID == library.history }?.matchCount, 1)

        // "Comedy" is the show's name, in none of its episodes.
        let byName = try await database.searchByShow(text: "comedy", perShow: 3)
        XCTAssertEqual(byName, [])

        let comedyEpisodes = try await database.loadEpisodes(EpisodeQuerySpec(scope: .init(showIDs: [library.comedy])))
        let live = try XCTUnwrap(comedyEpisodes.first { $0.guid == "live" })
        try await database.setEpisodeHidden(episodeID: live.id, isHidden: true)
        let withoutHidden = try await database.searchByShow(text: "carl", perShow: 3)
        XCTAssertEqual(withoutHidden.first?.matchCount, 2)
        XCTAssertFalse(withoutHidden.first?.episodeIDs.contains(live.id) ?? true)

        let nothing = try await database.searchByShow(text: "  ", perShow: 3)
        XCTAssertEqual(nothing, [])
    }

    /// The reader's lists are found by their names, by the rules a show's name is:
    /// where a word starts or three letters inside one, a minus word leaving one
    /// out, in name order, each with its size, its episodes of unfollowed shows counted.
    func testListsAreFoundByName() async throws {
        let library = try await makeLibrary()
        let repository = PodcastRepository(database: library.database)
        func save(_ title: String, shows: Set<Int64>?) async throws -> Int64 {
            try await repository.saveEpisodeList(
                title: title, showID: nil, selectedShowIDs: shows, sort: .newestFirst,
                filter: .all, downloadedOnly: false, showHidden: false, searchText: "", randomSeed: nil
            )
        }
        let keepers = try await save("Keepers", shows: [library.history])
        let comedyKeepers = try await save("Comedy keepers", shows: [library.comedy])
        _ = try await save("Commute", shows: nil)

        let lists = try await repository.loadEpisodeLists()
        let list = try XCTUnwrap(lists.first { $0.id == keepers })
        let held = EphemeralPreviewEpisode.make(
            feedURL: "https://example.com/c.xml", guid: "c1", title: "c1", showTitle: "C",
            episodeDescription: "", audioURL: "https://example.com/c1.mp3",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), duration: 600,
            episodeArtworkURL: nil, showArtworkURL: nil, resumePosition: 0
        )
        _ = try await repository.addHeldEpisode(held, to: list)

        let found = try await repository.searchListsByName(text: "keep")
        XCTAssertEqual(found.map(\.list.id), [comedyKeepers, keepers], "by name")
        XCTAssertEqual(found.last?.episodeCount, 3, "two of the show's and the held one")

        let inside = try await repository.searchListsByName(text: "eeper")
        XCTAssertEqual(inside.count, 2, "three letters and more inside a word")

        let without = try await repository.searchListsByName(text: "keepers -comedy")
        XCTAssertEqual(without.map(\.list.id), [keepers])

        let none = try await repository.searchListsByName(text: "  ")
        XCTAssertEqual(none, [])
    }

    /// By date, the shows stand by their most recent or earliest match and each show's
    /// episodes follow; what matched and how many is the same in every order.
    func testSearchByShowIsOrderedByDateWhenAsked() async throws {
        let library = try await makeLibrary()
        let database = library.database
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        let guids = Dictionary(all.map { ($0.id, $0.guid) }, uniquingKeysWith: { first, _ in first })
        func shape(_ order: LibrarySearchOrder) async throws -> [[String]] {
            try await database.searchByShow(text: "carl OR marlow", perShow: 2, order: order)
                .map { $0.episodeIDs.compactMap { guids[$0] } }
        }

        // Marlow is the newest match of all, the comedy show's the three days before it.
        let newest = try await shape(.newest)
        XCTAssertEqual(newest, [["marlow"], ["holiday", "recipes"]])
        let oldest = try await shape(.oldest)
        XCTAssertEqual(oldest, [["live", "recipes"], ["marlow"]])

        for order in LibrarySearchOrder.allCases {
            let hits = try await database.searchByShow(text: "carl OR marlow", perShow: 2, order: order)
            XCTAssertEqual(hits.first { $0.showID == library.comedy }?.matchCount, 3, "\(order)")
            XCTAssertEqual(hits.first { $0.showID == library.history }?.matchCount, 1, "\(order)")
        }
        let asBefore = try await database.searchByShow(text: "carl OR marlow", perShow: 2)
        let best = try await database.searchByShow(text: "carl OR marlow", perShow: 2, order: .bestMatch)
        XCTAssertEqual(asBefore, best)

        // A show found by its name leads whatever the order: it has no episode to date it by.
        let repository = PodcastRepository(database: database)
        for order in LibrarySearchOrder.allCases {
            let groups = try await repository.searchLibrary(text: "natural OR carl", order: order)
            XCTAssertEqual(groups.map(\.show.id), [library.history, library.comedy], "\(order)")
        }
    }

    /// Selecting a show in Search takes every episode of it that matched, which is what
    /// its count is of, not only the few listed.
    func testEveryMatchOfAShowIsReadForSelectingIt() async throws {
        let library = try await makeLibrary()
        let database = library.database
        let all = try await database.loadEpisodes(EpisodeQuerySpec())
        let guids = Dictionary(all.map { ($0.id, $0.guid) }, uniquingKeysWith: { first, _ in first })

        let hits = try await database.searchByShow(text: "carl OR marlow", perShow: 1)
        let comedy = try XCTUnwrap(hits.first { $0.showID == library.comedy })
        XCTAssertEqual(comedy.episodeIDs.count, 1)

        let ids = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.comedy)
        XCTAssertEqual(ids.count, comedy.matchCount)
        // Newest first, and only this show's.
        XCTAssertEqual(ids.compactMap { guids[$0] }, ["holiday", "recipes", "live"])
        // In the order asked for, and the first of them the ones `searchByShow` lists.
        let oldest = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.comedy, order: .oldest)
        XCTAssertEqual(oldest.compactMap { guids[$0] }, ["live", "recipes", "holiday"])
        for order in LibrarySearchOrder.allCases {
            let listed = try await database.searchByShow(text: "carl OR marlow", perShow: 2, order: order)
                .first { $0.showID == library.comedy }?.episodeIDs
            let all = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.comedy, order: order)
            XCTAssertEqual(Array(all.prefix(2)), listed, "\(order)")
        }
        let history = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.history)
        XCTAssertEqual(history.compactMap { guids[$0] }, ["marlow"])
        let none = try await database.searchEpisodeIDs(text: "   ", showID: library.comedy)
        XCTAssertEqual(none, [])

        // Read a page at a time past a limit, and counted whole.
        let firstPage = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.comedy, limit: 2)
        let secondPage = try await database.searchEpisodeIDs(text: "carl OR marlow", showID: library.comedy, limit: 2, offset: 2)
        XCTAssertEqual((firstPage + secondPage).compactMap { guids[$0] }, ["holiday", "recipes", "live"])
        let count = try await database.searchEpisodeCount(text: "carl OR marlow", showID: library.comedy)
        XCTAssertEqual(count, comedy.matchCount)
        let noneCounted = try await database.searchEpisodeCount(text: "   ", showID: library.comedy)
        XCTAssertEqual(noneCounted, 0)

        let repository = PodcastRepository(database: database)
        let episodes = try await repository.matchedEpisodes(text: "carl OR marlow", showID: library.comedy)
        XCTAssertEqual(episodes.map(\.guid), ["holiday", "recipes", "live"])
    }

    /// A show's matches listed past its first few say what they were found
    /// by, as those do; and one whose title holds the words says where, for a row that cuts
    /// the title short.
    func testEveryListedMatchSaysWhatItWasFoundBy() async throws {
        let library = try await makeLibrary()
        let repository = PodcastRepository(database: library.database)

        // Listed past the first: what "N more" lists.
        let groups = try await repository.searchLibrary(text: "carl", perShow: 1)
        let first = try XCTUnwrap(groups.first?.episodes.first)
        let all = try await repository.matchedEpisodes(text: "carl", showID: library.comedy)
        let past = all.filter { $0.id != first.id }
        XCTAssertEqual(past.count, 2)
        let lines = try await repository.searchMatchLines(text: "carl", for: past)
        let holiday = try XCTUnwrap(all.first { $0.guid == "holiday" })
        let recipes = try XCTUnwrap(all.first { $0.guid == "recipes" })
        let live = try XCTUnwrap(all.first { $0.guid == "live" })
        if past.contains(holiday) {
            XCTAssertEqual(lines.notes[holiday.id], "With Carl Tuna and friends.", "Found by its notes")
        }
        XCTAssertNil(lines.notes[recipes.id], "Its title says it")

        // Where the words end in a title: near its start, or at its end.
        let all3 = try await repository.searchMatchLines(text: "carl", for: [live, recipes, holiday])
        XCTAssertEqual(all3.titles[live.id]?.text, "Carl Tuna Live")
        XCTAssertEqual(try XCTUnwrap(all3.titles[live.id]?.matchEnd), 4.0 / 14.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(all3.titles[recipes.id]?.matchEnd), 1.0, accuracy: 0.001)
        XCTAssertNil(all3.titles[holiday.id], "Not in its title")
        XCTAssertEqual(all3.notes[holiday.id], "With Carl Tuna and friends.")

        // A long title gives the stretch round the words, with where it was cut.
        let query = EpisodeSearchQuery.parse("ruth f. hartwell")
        let stretch = try XCTUnwrap(query.titleStretch(
            in: "Mint Shop Delirium (Simon Bellingham, Rosa Kemp, Ruth F. Hartwell)"
        ))
        XCTAssertTrue(stretch.text.hasPrefix("…"), stretch.text)
        XCTAssertTrue(stretch.text.contains("Ruth F. Hartwell"), stretch.text)
        XCTAssertGreaterThan(stretch.matchEnd, 0.95)
    }

    /// What Search says over its results: every episode the words find and across how many
    /// shows, by the same rules as the results, past the shows they list.
    func testTheLibrarySearchIsTalliedAsItsResultsAre() async throws {
        let library = try await makeLibrary()
        let repository = PodcastRepository(database: library.database)

        for text in ["carl", "friends", "history OR tuna", "natural", "zebra"] {
            let groups = try await repository.searchLibrary(text: text, perShow: 1)
            let tally = try await repository.searchLibraryTally(text: text)
            XCTAssertEqual(tally.episodes, groups.map(\.matchCount).reduce(0, +), text)
            XCTAssertEqual(tally.shows, groups.filter { $0.matchCount > 0 }.count, text)
        }
        // A show found by its name alone holds no episode the words found.
        let byName = try await repository.searchLibraryTally(text: "natural")
        XCTAssertEqual(byName.episodes, 0)
        XCTAssertEqual(byName.shows, 0)
        let blank = try await repository.searchLibraryTally(text: "")
        XCTAssertEqual(blank.episodes, 0)
    }

    /// Search's library tab: shows found by name first, then shows found by their episodes,
    /// each with its matching episodes under it.
    func testLibrarySearchListsShowsWithTheirEpisodes() async throws {
        let library = try await makeLibrary()
        let repository = PodcastRepository(database: library.database)

        // A show by its name alone: the show, with nothing under it.
        let byName = try await repository.searchLibrary(text: "natural")
        XCTAssertEqual(byName.map(\.show.id), [library.history])
        XCTAssertEqual(byName.first?.episodes.count, 0)
        XCTAssertEqual(byName.first?.matchCount, 0)

        // By its episodes: the show, with them under it, best first, the rest counted.
        let byEpisode = try await repository.searchLibrary(text: "carl", perShow: 2)
        XCTAssertEqual(byEpisode.map(\.show.id), [library.comedy])
        XCTAssertEqual(byEpisode.first?.episodes.count, 2)
        XCTAssertEqual(byEpisode.first?.matchCount, 3)
        XCTAssertTrue(byEpisode.first?.episodes.allSatisfy { $0.showID == library.comedy } ?? false)

        // One found by its notes carries the words it was found by; one found by its title
        // needs none.
        let byNotes = try await repository.searchLibrary(text: "friends")
        let holiday = try XCTUnwrap(byNotes.first?.episodes.first { $0.guid == "holiday" })
        XCTAssertEqual(byNotes.first?.matchLines[holiday.id], "With Carl Tuna and friends.")
        let byTitle = try await repository.searchLibrary(text: "holiday")
        XCTAssertEqual(byTitle.first?.matchLines, [:])

        // A word in one show's name and another's episode: the named show comes first.
        let both = try await repository.searchLibrary(text: "history OR tuna")
        XCTAssertEqual(both.map(\.show.id), [library.history, library.comedy])

        let none = try await repository.searchLibrary(text: "zebra")
        XCTAssertTrue(none.isEmpty)
        let blank = try await repository.searchLibrary(text: "")
        XCTAssertTrue(blank.isEmpty)
    }

    /// The launch pass indexes what a refresh left for later, and stops when there's nothing.
    func testRepositoryBuildsTheRestOfTheIndex() async throws {
        let database = try PodcastDatabase(preview: ())
        let manyEpisodes = (0..<260).map { episode("e\($0)", title: "Episode \($0)", notes: "", day: $0) }
        _ = try await database.upsertFeed(
            feedURL: "https://example.com/long.rss",
            feed: ParsedFeed(title: "Long Show", author: nil, summary: nil, artworkURL: nil, episodes: manyEpisodes)
        )
        // A refresh indexes a bounded batch inline; the rest is the background pass's.
        let waiting = try await database.episodesNeedingSearchIndex(limit: 1_000)
        XCTAssertEqual(waiting.count, 60)

        let repository = PodcastRepository(database: database)
        await repository.buildSearchIndex()
        let deadline = Date().addingTimeInterval(5)
        while try await !database.episodesNeedingSearchIndex(limit: 1).isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let remaining = try await database.episodesNeedingSearchIndex(limit: 1)
        XCTAssertTrue(remaining.isEmpty)
    }
}
