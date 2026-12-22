// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One episode list's query, as every list load and count takes it: where its episodes come from
/// (`scope`), the settings saved with the list (`settings`), a find narrowing it (`findText`), and
/// which page. A setting is added here and read by the SQL, not threaded through every signature
/// between a list and the database.
///
/// A plain value, cheap to copy and to compare. Pass it to ``PodcastRepository/loadEpisodes(_:)``
/// to read the episodes in the order `settings.sort` gives, or count them through the database.
/// The default spec is every episode of every show, newest first; set `scope.showIDs` to limit
/// it to shows, `settings.filter` to unplayed or started ones, `findText` to words, and `page`
/// to read part of it. It describes a read and never writes anything.
public struct EpisodeQuerySpec: Equatable, Sendable {
    public var scope = Scope()
    public var settings = Settings()
    /// Find in the list: searched along with the list's own text, best match first, and the one
    /// thing that narrows members added with Add Anyway. Never saved with the list.
    public var findText = ""
    /// One page of the result; nil for all of it. Ignored where a page means nothing (`isPageable`).
    public var page: Page?
    /// Narrows the result to these episodes, to ask whether they're in the list now.
    public var onlyEpisodeIDs: Set<Int64>?
    /// During a find, an episode found only because its show's name holds every word is left
    /// out, and its show is one row instead (`showNameMatches`): "kessler" was 6,279 rows of one
    /// show. An episode whose own title, notes or transcript holds the words is still a row,
    /// and so is one found by a show's name and its own words together ("kessler whitlock").
    /// Off unless a list's page asks, so Shortcuts and the rest find as before.
    public var foldsShowNameMatches = false
    /// Exact limits a Shortcuts find puts on the date and the length, so the database leaves
    /// out what the find would only throw away: with none, a find that matched little read the
    /// whole library a page at a time. Numbers only, written into the SQL as numbers. Also when
    /// this library first saw an episode, for what a refresh brought in. Never saved with a list.
    public var bounds = Bounds()

    public struct Bounds: Equatable, Sendable {
        public var publishedAfter: Date?
        public var publishedBefore: Date?
        public var longerThan: TimeInterval?
        public var shorterThan: TimeInterval?
        /// When this library first saw the episode (`added_at`), after the one and up to and
        /// including the other: what a refresh brought in. This device's own fact. With either,
        /// an episode first seen within ten seconds of its show's row being made is left out: that
        /// came with the follow, not with a refresh.
        public var addedAfter: Date?
        public var addedThrough: Date?

        /// As SQL over `episodes e`. A date before 1900 is "undated", which is before nothing;
        /// an episode of no known length is neither longer nor shorter than anything.
        var sqlClauses: [String] {
            var clauses: [String] = []
            if let publishedAfter, publishedAfter.timeIntervalSince1970.isFinite {
                clauses.append("e.published_at > \(publishedAfter.timeIntervalSince1970)")
            }
            if let publishedBefore, publishedBefore.timeIntervalSince1970.isFinite {
                clauses.append("(e.published_at < \(publishedBefore.timeIntervalSince1970) AND e.published_at >= -2208988800)")
            }
            if let longerThan, longerThan.isFinite {
                clauses.append("(e.feed_duration IS NOT NULL AND e.feed_duration > \(longerThan))")
            }
            if let shorterThan, shorterThan.isFinite {
                clauses.append("(e.feed_duration IS NOT NULL AND e.feed_duration < \(shorterThan))")
            }
            if let addedAfter, addedAfter.timeIntervalSince1970.isFinite {
                clauses.append("e.added_at > \(addedAfter.timeIntervalSince1970)")
            }
            if let addedThrough, addedThrough.timeIntervalSince1970.isFinite {
                clauses.append("e.added_at <= \(addedThrough.timeIntervalSince1970)")
            }
            if addedAfter != nil || addedThrough != nil {
                clauses.append("e.added_at > COALESCE((SELECT s.added_at FROM shows s WHERE s.id = e.show_id), 0) + 10")
            }
            return clauses
        }

        public init(
            publishedAfter: Date? = nil,
            publishedBefore: Date? = nil,
            longerThan: TimeInterval? = nil,
            shorterThan: TimeInterval? = nil,
            addedAfter: Date? = nil,
            addedThrough: Date? = nil
        ) {
            self.publishedAfter = publishedAfter
            self.publishedBefore = publishedBefore
            self.longerThan = longerThan
            self.shorterThan = shorterThan
            self.addedAfter = addedAfter
            self.addedThrough = addedThrough
        }
    }

    /// Where a list's episodes come from.
    public struct Scope: Equatable, Sendable {
        /// The chosen shows; nil for every show. Empty is a list limited to no shows.
        public var showIDs: Set<Int64>?
        /// Other lists drawn on as sources, their episodes unioned in.
        var sourceListIDs: Set<Int64> = []
        var members = Membership()
        /// The saved list whose hand-added members lead, in the order added: set with the
        /// As Added sort and no other.
        var memberOrderListID: Int64?
        /// Followed Shows Only: a list of the whole library that is of what was started or
        /// saved reaches the episodes of shows that aren't followed unless this is set.
        public var followedOnly = false
        /// Which unfollowed shows' kept episodes the list takes in besides its own.
        public var unfollowed: UnfollowedChoice = .noShows

        /// Whether the base resolves to a bounded set of episodes: a show or list scope, or a
        /// snapshot. An unbounded base is the whole library, which is never materialised as ids.
        var hasBoundedBase: Bool {
            members.isSnapshot || showIDs != nil || !sourceListIDs.isEmpty
        }

        /// Whether the list resolves as `(base ∪ included) − excluded` rather than as its base
        /// query alone. A library-wide list stays plain even with exclusions: those apply as a
        /// NOT IN on the whole library.
        var hasMembershipOverlay: Bool {
            hasBoundedBase && (!members.included.isEmpty || !members.excluded.isEmpty)
        }

        public init(
            showIDs: Set<Int64>? = nil,
            sourceListIDs: Set<Int64> = [],
            members: Membership = Membership(),
            memberOrderListID: Int64? = nil,
            followedOnly: Bool = false,
            unfollowed: UnfollowedChoice = .noShows
        ) {
            self.showIDs = showIDs
            self.sourceListIDs = sourceListIDs
            self.members = members
            self.memberOrderListID = memberOrderListID
            self.followedOnly = followedOnly
            self.unfollowed = unfollowed
        }
    }

    /// A list's hand-edited members, layered on its base query.
    public struct Membership: Equatable, Sendable {
        /// Added by hand, unioned into the base.
        public var included: Set<Int64> = []
        /// Removed by hand, subtracted from it.
        public var excluded: Set<Int64> = []
        /// Of the included, the ones shown whatever the settings say (Add Anyway).
        public var shown: Set<Int64> = []
        /// Only the frozen members, with no base query behind them.
        public var isSnapshot = false

        public init(
            included: Set<Int64> = [],
            excluded: Set<Int64> = [],
            shown: Set<Int64> = [],
            isSnapshot: Bool = false
        ) {
            self.included = included
            self.excluded = excluded
            self.shown = shown
            self.isSnapshot = isSnapshot
        }
    }

    /// What a list saves: its order, which episodes it keeps, and its words.
    public struct Settings: Equatable, Sendable {
        public var sort: EpisodeSortOption = .newestFirst
        public var filter: EpisodeFilterOption = .all
        public var downloadedOnly = false
        public var savedOnly = false
        /// Has Transcript: only episodes with a transcript: the feed names one, or one was made on the device.
        public var transcriptOnly = false
        public var bookmarksOnly = false
        /// Has Seasons: only episodes the feed places in a season.
        public var seasonsOnly = false
        /// One season, by number: season 2 of each of the list's shows. A show's page narrowed by
        /// its season picker, or a list saved so.
        public var season: Int?
        public var dateFilter: EpisodeDateFilter = .any
        public var lengthFilter: EpisodeLengthFilter = .any
        public var showHidden = false
        /// The list's own text, part of its definition.
        public var searchText = ""
        /// The seed of a shuffled list; nothing for any other order.
        public var randomSeed: UInt64?

        public init(
            sort: EpisodeSortOption = .newestFirst,
            filter: EpisodeFilterOption = .all,
            downloadedOnly: Bool = false,
            savedOnly: Bool = false,
            transcriptOnly: Bool = false,
            bookmarksOnly: Bool = false,
            seasonsOnly: Bool = false,
            season: Int? = nil,
            dateFilter: EpisodeDateFilter = .any,
            lengthFilter: EpisodeLengthFilter = .any,
            showHidden: Bool = false,
            searchText: String = "",
            randomSeed: UInt64? = nil
        ) {
            self.sort = sort
            self.filter = filter
            self.downloadedOnly = downloadedOnly
            self.savedOnly = savedOnly
            self.transcriptOnly = transcriptOnly
            self.bookmarksOnly = bookmarksOnly
            self.seasonsOnly = seasonsOnly
            self.season = season
            self.dateFilter = dateFilter
            self.lengthFilter = lengthFilter
            self.showHidden = showHidden
            self.searchText = searchText
            self.randomSeed = randomSeed
        }
    }

    public struct Page: Equatable, Sendable {
        public var limit: Int
        public var offset = 0
        /// The last episode of the page before, for an order that can start after it
        /// (`EpisodeSortOption.keysetComparison`); `offset` is then ignored.
        public var afterEpisodeID: Int64?

        public init(limit: Int, offset: Int = 0, afterEpisodeID: Int64? = nil) {
            self.limit = limit
            self.offset = offset
            self.afterEpisodeID = afterEpisodeID
        }
    }

    /// Whether a page of the result means anything. A shuffle needs every row to shuffle
    /// consistently; anything else, hand-edited members included, pages in SQL.
    public var isPageable: Bool {
        settings.sort != .random
    }

    public var isFinding: Bool {
        !findText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the load searches for: the list's own text and the find together, every term of both
    /// having to hold. Nil with neither.
    public var searchText: String? {
        let combined = Self.searchText(joining: settings.searchText, find: findText)
        return combined.isEmpty ? nil : combined
    }

    /// Members shown whatever the settings say, less any since removed.
    var exemptEpisodeIDs: Set<Int64> {
        scope.members.shown.subtracting(scope.members.excluded)
    }

    /// Joins a list's own "contains text" with a find: every word has to match, as in the find.
    public static func searchText(joining keyword: String, find: String) -> String {
        [keyword, find]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public init(
        scope: Scope = Scope(),
        settings: Settings = Settings(),
        findText: String = "",
        page: Page? = nil,
        onlyEpisodeIDs: Set<Int64>? = nil,
        foldsShowNameMatches: Bool = false,
        bounds: Bounds = Bounds()
    ) {
        self.scope = scope
        self.settings = settings
        self.findText = findText
        self.page = page
        self.onlyEpisodeIDs = onlyEpisodeIDs
        self.foldsShowNameMatches = foldsShowNameMatches
        self.bounds = bounds
    }
}

/// The part of a list before or after one of its rows, in the list's order.
public enum ListSide: Equatable, Sendable {
    case above(Int64)
    case below(Int64)
}

/// A show a find matched by its name, in place of a row for each of its episodes.
public struct ShowNameMatch: Identifiable, Hashable, Sendable {
    public let showID: Int64
    public let title: String
    public let author: String?
    public let artworkURL: String?
    /// How many of the show's episodes the list holds.
    public let episodeCount: Int

    public var id: Int64 { showID }

    public init(showID: Int64, title: String, author: String?, artworkURL: String?, episodeCount: Int) {
        self.showID = showID
        self.title = title
        self.author = author
        self.artworkURL = artworkURL
        self.episodeCount = episodeCount
    }
}

extension EpisodeList {
    public var queryMembership: EpisodeQuerySpec.Membership {
        EpisodeQuerySpec.Membership(
            included: includedEpisodeIDs,
            excluded: excludedEpisodeIDs,
            shown: shownEpisodeIDs,
            isSnapshot: isSnapshot
        )
    }

    var queryScope: EpisodeQuerySpec.Scope {
        EpisodeQuerySpec.Scope(
            showIDs: selectedShowIDs ?? showID.map { [$0] },
            sourceListIDs: selectedListIDs,
            members: queryMembership,
            memberOrderListID: sortOption == .asAdded ? id : nil,
            followedOnly: followedOnly,
            unfollowed: unfollowedChoice
        )
    }

    var querySettings: EpisodeQuerySpec.Settings {
        EpisodeQuerySpec.Settings(
            sort: sortOption,
            filter: filterOption,
            downloadedOnly: downloadedOnly,
            savedOnly: savedOnly,
            transcriptOnly: transcriptOnly,
            bookmarksOnly: bookmarksOnly,
            seasonsOnly: seasonsOnly,
            season: season,
            dateFilter: dateFilter,
            lengthFilter: lengthFilter,
            showHidden: showHidden,
            searchText: searchText,
            randomSeed: sortOption == .random ? randomSeed : nil
        )
    }

    /// The list as saved, with no find and no page.
    public var querySpec: EpisodeQuerySpec {
        EpisodeQuerySpec(scope: queryScope, settings: querySettings)
    }
}
