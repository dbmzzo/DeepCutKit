// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Portable backup of the saved lists.
enum LibraryListsBackup: Sendable {
    nonisolated static let formatIdentifier = "deepcut-lists"
    // v3 adds the keyword predicate + membership overlay (as portable episode GUIDs). New fields
    // are optional so v2 archives still decode; a v2 archive simply carries no overlay.
    // v4 replaces Hide Played and the "downloaded" filter choice with `downloadedOnly`; older
    // archives are folded into that shape on decode.
    // v5 drops show lists (`showLists`, `defaultShowListTitle`), which the app no longer has; an
    // older archive's are ignored on decode.
    nonisolated static let formatVersion = 5

    struct Envelope: Codable, Sendable {
        let format: String
        let version: Int
        let exportedAt: Date
        let episodeLists: [EpisodeListRow]
        /// Rows that couldn't be read (a wrong type, or an option from a newer app) and were left
        /// out, rather than one failing the whole backup. Not written.
        var unreadableListCount = 0
        /// The library's own preferences (All Episodes' icon and place, the Shows page's sort).
        var libraryPreferences: [String: String]?
        /// The app preferences that sync (`SyncedSettings.keys`), each as a property list.
        var appPreferences: [String: Data]?

        enum CodingKeys: String, CodingKey, Sendable {
            case format, version, exportedAt, episodeLists
            case libraryPreferences, appPreferences
        }

        init(
            format: String,
            version: Int,
            exportedAt: Date,
            episodeLists: [EpisodeListRow],
            libraryPreferences: [String: String]? = nil,
            appPreferences: [String: Data]? = nil
        ) {
            self.libraryPreferences = libraryPreferences
            self.appPreferences = appPreferences
            self.format = format
            self.version = version
            self.exportedAt = exportedAt
            self.episodeLists = episodeLists
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            format = try container.decode(String.self, forKey: .format)
            version = try container.decode(Int.self, forKey: .version)
            exportedAt = try container.decode(Date.self, forKey: .exportedAt)
            let episodeRows = try container.decode([Lossy<EpisodeListRow>].self, forKey: .episodeLists)
            episodeLists = episodeRows.compactMap(\.value)
            unreadableListCount = episodeRows.count - episodeLists.count
            // Extras: one that can't be read is left out, never a reason to refuse the backup.
            libraryPreferences = try? container.decodeIfPresent([String: String].self, forKey: .libraryPreferences)
            appPreferences = try? container.decodeIfPresent([String: Data].self, forKey: .appPreferences)
        }
    }

    /// One row, or nil when it can't be read: the rest of the array still decodes.
    private struct Lossy<Row: Decodable>: Decodable {
        let value: Row?

        init(from decoder: Decoder) throws {
            value = try? Row(from: decoder)
        }
    }

    struct EpisodeListRow: Codable, Sendable {
        let title: String
        /// If present, ties the list to a specific followed show via its feed URL.
        let showFeedURL: String?
        let sortOption: EpisodeSortOption
        let filterOption: EpisodeFilterOption
        /// v4+. Decoded from a pre-v4 archive's `hidePlayed` / "downloaded" filter.
        let downloadedOnly: Bool
        /// Absent from archives made before Saved Only; reads as false.
        var savedOnly: Bool = false
        let showHidden: Bool
        let searchText: String
        let randomSeed: UInt64?
        let sourceListTitles: [String]?
        /// A keyword list's predicate, from v3–v5 archives made while lists could be built on the
        /// keyword index. Read on import only, as `searchTextIncludingKeyword`; never written.
        var keywordNormalizedName: String? = nil
        /// Membership overlay carried as episode GUIDs (stable across devices, unlike row ids).
        /// `included` are hand-added / snapshot members; `excluded` are hand-removed episodes. v3+.
        var includedEpisodeGUIDs: [String]? = nil
        var excludedEpisodeGUIDs: [String]? = nil
        /// Hand-added members the list shows whatever its settings say (Add Anyway); also in
        /// `includedEpisodeGUIDs`. Absent in archives written before it existed.
        var shownEpisodeGUIDs: [String]? = nil
        /// The feed of each member, in step with the GUID lists above: a GUID is unique only
        /// within its show, so one two shows share is told apart by its feed. Absent in
        /// archives written before these existed, which are read by GUID alone.
        var includedEpisodeFeedURLs: [String]? = nil
        var excludedEpisodeFeedURLs: [String]? = nil
        var shownEpisodeFeedURLs: [String]? = nil
        /// Whether the list is a frozen snapshot (its members are its whole contents) rather
        /// than a query whose base is the library. Absent in archives written before the flag
        /// existed; the importer then infers it the way the schema migration does.
        var isSnapshot: Bool? = nil
        /// The publish-date filter. Absent (Any) in archives written before date filters existed.
        var dateFilter: EpisodeDateFilter? = nil
        /// Which lengths the list keeps. Absent for Any, and from backups made before it.
        var lengthFilter: EpisodeLengthFilter? = nil
        /// Whether the list keeps only queued episodes. Absent when it doesn't, and from backups
        /// made before it.
        var queuedOnly: Bool? = nil
        /// Every show the list is limited to, by feed URL; `[]` is a list limited to no shows.
        /// Absent for a library-wide list, and in archives written before lists could hold more
        /// than one show (those carry only `showFeedURL`, which is still written for one show).
        var showFeedURLs: [String]? = nil
        /// The list's own icon as `ListIcon.storageString`. Absent for a list showing its default,
        /// and in archives written before lists had icons; a list already here keeps its icon then.
        var icon: String? = nil
        /// Where the list sits in the Lists section. Absent from backups written before it was
        /// carried: a restored list then goes to the end.
        var displayOrder: Int? = nil
        /// Whether a Listened list leaves out shows not followed. Absent when it doesn't.
        var followedOnly: Bool? = nil
        /// Whether the list takes in Unfollowed Episodes as a group. Absent when it doesn't.
        var includesUnfollowed: Bool? = nil
        /// The unfollowed shows picked one by one, by feed key. Absent with none.
        var unfollowedShows: [String]? = nil
        /// How many episodes the library shows under the list's name. Absent for none, and from
        /// backups made before it.
        var libraryPreview: Int? = nil
        /// Whether the library shows that preview as a band of covers. Absent for rows, and
        /// from backups made before it.
        var libraryCovers: Bool? = nil
        /// How big those covers are (`LibraryCoverSize`'s number), kept while it shows rows too.
        /// Absent for the small size, and from backups made before it.
        var libraryCoverSize: Int? = nil
        /// Collapse Finished, where the reader set it. Absent otherwise.
        var libraryCollapsesFinished: Bool? = nil
        /// Has Transcript: whether the list keeps only episodes whose feed names a transcript.
        /// Absent when it doesn't, and from backups made before it.
        var transcriptOnly: Bool? = nil
        var bookmarksOnly: Bool? = nil
        /// Has Seasons and the list's season. Absent when off, and from backups made before them.
        var seasonsOnly: Bool? = nil
        var season: Int? = nil
        /// The group it stands in on the root, by the group's id (the group itself is in the
        /// library's preferences). Absent for none, and from backups made before groups.
        var groupID: String? = nil
        /// The list's episodes from shows that aren't followed, in the order added, each with
        /// what its row is drawn and played from. Absent when it holds none, and from backups
        /// made before a list could. An older build ignores it.
        var heldEpisodes: [HeldEpisode]? = nil

        /// `followedOnly`, `includesUnfollowed` and `unfollowedShows` keep the keys backups were
        /// written with, from when following was called subscribing.
        enum CodingKeys: String, CodingKey {
            case title
            case showFeedURL
            case sortOption
            case filterOption
            case downloadedOnly
            case savedOnly
            case showHidden
            case searchText
            case randomSeed
            case sourceListTitles
            case keywordNormalizedName
            case includedEpisodeGUIDs
            case excludedEpisodeGUIDs
            case shownEpisodeGUIDs
            case includedEpisodeFeedURLs
            case excludedEpisodeFeedURLs
            case shownEpisodeFeedURLs
            case isSnapshot
            case dateFilter
            case lengthFilter
            case queuedOnly
            case showFeedURLs
            case icon
            case displayOrder
            case followedOnly = "subscribedOnly"
            case includesUnfollowed = "includesUnsubscribed"
            case unfollowedShows = "unsubscribedShows"
            case libraryPreview
            case libraryCovers
            case libraryCoverSize
            case libraryCollapsesFinished
            case transcriptOnly
            case bookmarksOnly
            case seasonsOnly
            case season
            case heldEpisodes
            case groupID
        }

        init(
            title: String,
            showFeedURL: String?,
            sortOption: EpisodeSortOption,
            filterOption: EpisodeFilterOption,
            downloadedOnly: Bool,
            savedOnly: Bool = false,
            showHidden: Bool,
            searchText: String,
            randomSeed: UInt64?,
            sourceListTitles: [String]?,
            keywordNormalizedName: String? = nil,
            includedEpisodeGUIDs: [String]? = nil,
            excludedEpisodeGUIDs: [String]? = nil,
            shownEpisodeGUIDs: [String]? = nil,
            isSnapshot: Bool? = nil,
            dateFilter: EpisodeDateFilter? = nil,
            lengthFilter: EpisodeLengthFilter? = nil,
            queuedOnly: Bool? = nil,
            showFeedURLs: [String]? = nil,
            icon: String? = nil,
            displayOrder: Int? = nil,
            followedOnly: Bool? = nil,
            includesUnfollowed: Bool? = nil,
            unfollowedShows: [String]? = nil,
            libraryPreview: Int? = nil,
            libraryCovers: Bool? = nil,
            libraryCoverSize: Int? = nil,
            libraryCollapsesFinished: Bool? = nil,
            transcriptOnly: Bool? = nil,
            bookmarksOnly: Bool? = nil,
            seasonsOnly: Bool? = nil,
            season: Int? = nil,
            heldEpisodes: [HeldEpisode]? = nil,
            groupID: String? = nil
        ) {
            self.title = title
            self.showFeedURL = showFeedURL
            self.sortOption = sortOption
            self.filterOption = filterOption
            self.downloadedOnly = downloadedOnly
            self.savedOnly = savedOnly
            self.showHidden = showHidden
            self.searchText = searchText
            self.randomSeed = randomSeed
            self.sourceListTitles = sourceListTitles
            self.keywordNormalizedName = keywordNormalizedName
            self.includedEpisodeGUIDs = includedEpisodeGUIDs
            self.excludedEpisodeGUIDs = excludedEpisodeGUIDs
            self.shownEpisodeGUIDs = shownEpisodeGUIDs
            self.isSnapshot = isSnapshot
            self.dateFilter = dateFilter
            self.lengthFilter = lengthFilter
            self.queuedOnly = queuedOnly
            self.showFeedURLs = showFeedURLs
            self.icon = icon
            self.displayOrder = displayOrder
            self.followedOnly = followedOnly
            self.includesUnfollowed = includesUnfollowed
            self.unfollowedShows = unfollowedShows
            self.libraryPreview = libraryPreview
            self.libraryCovers = libraryCovers
            self.libraryCoverSize = libraryCoverSize
            self.libraryCollapsesFinished = libraryCollapsesFinished
            self.transcriptOnly = transcriptOnly
            self.bookmarksOnly = bookmarksOnly
            self.seasonsOnly = seasonsOnly
            self.season = season
            self.heldEpisodes = heldEpisodes
            self.groupID = groupID
        }
    }

    /// An episode a list holds from a show that isn't followed.
    struct HeldEpisode: Codable, Sendable {
        let feedURL: String
        let guid: String
        /// Shown whatever the list's settings say.
        var shown: Bool? = nil
        let title: String
        let audioURL: String
        var publishedAt: Date? = nil
        var duration: Double? = nil
        var artworkURL: String? = nil
        var showTitle: String? = nil
        var showArtworkURL: String? = nil

        init(
            feedURL: String,
            guid: String,
            shown: Bool? = nil,
            title: String,
            audioURL: String,
            publishedAt: Date? = nil,
            duration: Double? = nil,
            artworkURL: String? = nil,
            showTitle: String? = nil,
            showArtworkURL: String? = nil
        ) {
            self.feedURL = feedURL
            self.guid = guid
            self.shown = shown
            self.title = title
            self.audioURL = audioURL
            self.publishedAt = publishedAt
            self.duration = duration
            self.artworkURL = artworkURL
            self.showTitle = showTitle
            self.showArtworkURL = showArtworkURL
        }
    }

    nonisolated static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension LibraryListsBackup.EpisodeListRow {
    private enum LegacyCodingKeys: String, CodingKey {
        case hidePlayed
    }

    /// Decodes the filter loosely so a pre-v4 archive — a "downloaded" filter choice, or Hide
    /// Played — lands on the current status + `downloadedOnly` shape instead of failing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        let filter = EpisodeFilterOption.resolvingLegacy(
            rawValue: try container.decode(String.self, forKey: .filterOption),
            hidePlayed: try legacy.decodeIfPresent(Bool.self, forKey: .hidePlayed) ?? false,
            downloadedOnly: try container.decodeIfPresent(Bool.self, forKey: .downloadedOnly) ?? false
        )

        self.init(
            title: try container.decode(String.self, forKey: .title),
            showFeedURL: try container.decodeIfPresent(String.self, forKey: .showFeedURL),
            sortOption: try container.decode(EpisodeSortOption.self, forKey: .sortOption),
            filterOption: filter.filter,
            downloadedOnly: filter.downloadedOnly,
            savedOnly: try container.decodeIfPresent(Bool.self, forKey: .savedOnly) ?? false,
            showHidden: try container.decode(Bool.self, forKey: .showHidden),
            searchText: try container.decode(String.self, forKey: .searchText),
            randomSeed: try container.decodeIfPresent(UInt64.self, forKey: .randomSeed),
            sourceListTitles: try container.decodeIfPresent([String].self, forKey: .sourceListTitles),
            keywordNormalizedName: try container.decodeIfPresent(String.self, forKey: .keywordNormalizedName),
            includedEpisodeGUIDs: try container.decodeIfPresent([String].self, forKey: .includedEpisodeGUIDs),
            excludedEpisodeGUIDs: try container.decodeIfPresent([String].self, forKey: .excludedEpisodeGUIDs),
            shownEpisodeGUIDs: try container.decodeIfPresent([String].self, forKey: .shownEpisodeGUIDs),
            isSnapshot: try container.decodeIfPresent(Bool.self, forKey: .isSnapshot),
            dateFilter: try container.decodeIfPresent(EpisodeDateFilter.self, forKey: .dateFilter),
            lengthFilter: try? container.decodeIfPresent(EpisodeLengthFilter.self, forKey: .lengthFilter),
            queuedOnly: try? container.decodeIfPresent(Bool.self, forKey: .queuedOnly),
            showFeedURLs: try container.decodeIfPresent([String].self, forKey: .showFeedURLs),
            icon: try container.decodeIfPresent(String.self, forKey: .icon),
            displayOrder: try? container.decodeIfPresent(Int.self, forKey: .displayOrder),
            followedOnly: try? container.decodeIfPresent(Bool.self, forKey: .followedOnly),
            includesUnfollowed: try? container.decodeIfPresent(Bool.self, forKey: .includesUnfollowed),
            unfollowedShows: try? container.decodeIfPresent([String].self, forKey: .unfollowedShows),
            libraryPreview: try? container.decodeIfPresent(Int.self, forKey: .libraryPreview),
            libraryCovers: try? container.decodeIfPresent(Bool.self, forKey: .libraryCovers),
            libraryCoverSize: try? container.decodeIfPresent(Int.self, forKey: .libraryCoverSize),
            libraryCollapsesFinished: try? container.decodeIfPresent(Bool.self, forKey: .libraryCollapsesFinished),
            transcriptOnly: try? container.decodeIfPresent(Bool.self, forKey: .transcriptOnly),
            bookmarksOnly: try? container.decodeIfPresent(Bool.self, forKey: .bookmarksOnly),
            seasonsOnly: try? container.decodeIfPresent(Bool.self, forKey: .seasonsOnly),
            season: try? container.decodeIfPresent(Int.self, forKey: .season),
            heldEpisodes: try? container.decodeIfPresent([LibraryListsBackup.HeldEpisode].self, forKey: .heldEpisodes),
            groupID: try? container.decodeIfPresent(String.self, forKey: .groupID)
        )
        includedEpisodeFeedURLs = try? container.decodeIfPresent([String].self, forKey: .includedEpisodeFeedURLs)
        excludedEpisodeFeedURLs = try? container.decodeIfPresent([String].self, forKey: .excludedEpisodeFeedURLs)
        shownEpisodeFeedURLs = try? container.decodeIfPresent([String].self, forKey: .shownEpisodeFeedURLs)
    }
}

public struct LibraryListsImportResult: Sendable {
    let importedEpisodeLists: Int
    let updatedEpisodeLists: Int
    let skippedEpisodeLists: Int
    /// List sources left out because they'd have made a list include itself.
    var skippedLoopingSources = 0
    /// Lists the backup holds but that couldn't be read.
    var unreadableLists = 0

    public init(
        importedEpisodeLists: Int,
        updatedEpisodeLists: Int,
        skippedEpisodeLists: Int,
        skippedLoopingSources: Int = 0,
        unreadableLists: Int = 0
    ) {
        self.importedEpisodeLists = importedEpisodeLists
        self.updatedEpisodeLists = updatedEpisodeLists
        self.skippedEpisodeLists = skippedEpisodeLists
        self.skippedLoopingSources = skippedLoopingSources
        self.unreadableLists = unreadableLists
    }
}

extension LibraryListsBackup.EpisodeListRow {
    /// The feed URLs the list is limited to, trimmed, or nil for a library-wide list.
    var scopedFeedURLs: [String]? {
        func trimmed(_ url: String) -> String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let showFeedURLs {
            return showFeedURLs.map(trimmed).filter { !$0.isEmpty }
        }
        return showFeedURL.map(trimmed).flatMap { $0.isEmpty ? nil : [$0] }
    }

    /// The list's text search, with an old archive's keyword folded in as a quoted phrase: the
    /// text search that finds what the keyword list did.
    var searchTextIncludingKeyword: String {
        guard let keyword = keywordNormalizedName?
            .replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !keyword.isEmpty
        else {
            return searchText
        }
        return [searchText.trimmingCharacters(in: .whitespacesAndNewlines), "\"\(keyword)\""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
