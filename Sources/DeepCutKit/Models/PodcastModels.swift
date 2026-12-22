// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public struct PodcastShow: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let feedURL: String
    public var title: String
    public var author: String?
    public var summary: String?
    public var artworkURL: String?
    public var addedAt: Date
    public var episodeCount: Int
    public var unplayedCount: Int
    /// Most recent episode publish date — the feed's last "update". Nil when the show has no episodes.
    public var lastUpdatedAt: Date? = nil
    /// Most recent listen across the show's episodes. Nil when nothing has been played.
    public var lastListenedAt: Date? = nil
    /// The publisher marks it serial (`<itunes:type>serial</itunes:type>`): meant to be heard
    /// first episode first, so its page opens in Episode Order.
    public var isSerial = false
    /// Whether its feed places any episode in a season.
    public var hasSeasons = false

    public init(
        id: Int64,
        feedURL: String,
        title: String,
        author: String? = nil,
        summary: String? = nil,
        artworkURL: String? = nil,
        addedAt: Date,
        episodeCount: Int,
        unplayedCount: Int,
        lastUpdatedAt: Date? = nil,
        lastListenedAt: Date? = nil,
        isSerial: Bool = false,
        hasSeasons: Bool = false
    ) {
        self.isSerial = isSerial
        self.hasSeasons = hasSeasons
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.author = author
        self.summary = summary
        self.artworkURL = artworkURL
        self.addedAt = addedAt
        self.episodeCount = episodeCount
        self.unplayedCount = unplayedCount
        self.lastUpdatedAt = lastUpdatedAt
        self.lastListenedAt = lastListenedAt
    }
}

public struct EpisodeListenState: Hashable, Sendable {
    public var positionSeconds: Double
    public var isPlayed: Bool
    // Number of full start-to-finish completions.
    public var playCount: Int
    public var lastPlayedAt: Date?

    public static let empty = EpisodeListenState(
        positionSeconds: 0,
        isPlayed: false,
        playCount: 0,
        lastPlayedAt: nil
    )

    public var isInProgress: Bool {
        !isPlayed && positionSeconds > 0
    }

    /// Anything a reset would clear. Menus offer the resets only when there's something to reset.
    public var hasListenHistory: Bool {
        isPlayed || playCount > 0 || positionSeconds > 0
    }

    /// True when the episode should show the replay affordance (played flag or scrubbed to the end).
    public func showsReplayControl(duration: TimeInterval?) -> Bool {
        if isPlayed {
            return true
        }
        guard let duration, duration > 2 else {
            return false
        }
        return positionSeconds >= duration - 2
    }

    public func progress(duration: TimeInterval?) -> Double {
        guard let duration, duration > 0 else {
            return 0
        }
        return min(max(positionSeconds / duration, 0), 1)
    }

    public init(positionSeconds: Double, isPlayed: Bool, playCount: Int, lastPlayedAt: Date? = nil) {
        self.positionSeconds = positionSeconds
        self.isPlayed = isPlayed
        self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt
    }
}

extension PodcastEpisode {
    /// Whether tapping the row play control should restart rather than resume.
    public func shouldOfferReplay(isCurrentEpisode: Bool, isPlaying: Bool, playerDuration: TimeInterval = 0) -> Bool {
        let ringDuration: TimeInterval?
        if let duration, duration > 0 {
            ringDuration = duration
        } else if isCurrentEpisode, playerDuration > 0 {
            ringDuration = playerDuration
        } else {
            ringDuration = nil
        }
        let eligible = state.showsReplayControl(duration: ringDuration)
        if isCurrentEpisode {
            return !isPlaying && eligible
        }
        return eligible
    }
}

public struct EpisodeDownload: Hashable, Sendable {
    let localFileURL: URL
    let downloadedAt: Date
    public let byteCount: Int64?

    public init(localFileURL: URL, downloadedAt: Date, byteCount: Int64?) {
        self.localFileURL = localFileURL
        self.downloadedAt = downloadedAt
        self.byteCount = byteCount
    }
}

public struct PodcastEpisode: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let showID: Int64
    public let guid: String
    public var title: String
    public var showTitle: String?
    public var episodeDescription: String
    public var audioURL: String
    public var publishedAt: Date
    /// The length shown: the one the player measured where this device has played it,
    /// else the feed's.
    public var duration: TimeInterval?
    /// The feed's own length, which filters and sorts go by, so a list reads alike on every
    /// device whatever each has measured. The same as `duration` unless a row says otherwise.
    public var feedDuration: TimeInterval?
    public var state: EpisodeListenState

    public var episodeArtworkURL: String?
    public var showArtworkURL: String?

    public var isHidden: Bool
    public var isSaved: Bool
    public var download: EpisodeDownload? = nil
    /// When the publisher pulled this episode from the feed; nil while it's still listed.
    var removedFromFeedAt: Date? = nil
    /// Whether it has a transcript: the feed names one (`<podcast:transcript>`), fetched or not, or one was made on the device.
    public var hasTranscript = false
    /// Whether the feed gives the episode a web page, which is what Share sends.
    public var hasPageLink = false
    /// Whether a bookmark is kept in it.
    public var hasBookmarks = false
    /// The feed's address, for an episode of a show that isn't followed: one drawn from the
    /// feed (a negative id, no row yet) and one kept in the library under such a show alike.
    /// It is what opens the show's page from the episode. Nil for a followed show's.
    public var previewFeedURL: String? = nil
    /// Its season, number and kind, as the feed gives them.
    public var numbering: EpisodeNumbering = .none

    /// True for an episode drawn from a feed, with no row yet: its id is negative, made from
    /// the feed's address and its GUID. Keeping anything of it makes its row
    /// (`PodcastDatabase.keepEpisode`), and it is this no longer.
    public var isPreview: Bool {
        id < 0
    }

    public init(
        id: Int64,
        showID: Int64,
        guid: String,
        title: String,
        showTitle: String? = nil,
        episodeDescription: String,
        audioURL: String,
        publishedAt: Date,
        duration: TimeInterval? = nil,
        state: EpisodeListenState,
        episodeArtworkURL: String? = nil,
        showArtworkURL: String? = nil,
        isHidden: Bool,
        isSaved: Bool,
        download: EpisodeDownload? = nil,
        removedFromFeedAt: Date? = nil,
        hasTranscript: Bool = false,
        hasPageLink: Bool = false,
        hasBookmarks: Bool = false,
        previewFeedURL: String? = nil,
        numbering: EpisodeNumbering = .none,
        feedDuration: TimeInterval?? = nil
    ) {
        self.numbering = numbering
        self.feedDuration = feedDuration ?? duration
        self.id = id
        self.showID = showID
        self.guid = guid
        self.title = title
        self.showTitle = showTitle
        self.episodeDescription = episodeDescription
        self.audioURL = audioURL
        self.publishedAt = publishedAt
        self.duration = duration
        self.state = state
        self.episodeArtworkURL = episodeArtworkURL
        self.showArtworkURL = showArtworkURL
        self.isHidden = isHidden
        self.isSaved = isSaved
        self.download = download
        self.removedFromFeedAt = removedFromFeedAt
        self.hasTranscript = hasTranscript
        self.hasPageLink = hasPageLink
        self.hasBookmarks = hasBookmarks
        self.previewFeedURL = previewFeedURL
    }

    public var displayArtworkURL: String? {
        episodeArtworkURL ?? showArtworkURL
    }

    public var isDownloaded: Bool {
        download != nil
    }

    public var isRemovedFromFeed: Bool {
        removedFromFeedAt != nil
    }

    /// The audio's own address, where it can stand in for a page that isn't there: a plain web
    /// address with no query or credentials, which is where a private feed keeps its token.
    public var publicAudioURL: URL? {
        guard let url = URL(string: audioURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !url.looksPrivate
        else { return nil }
        return url
    }

    /// Pulled from the feed with no download to fall back on: there's nothing left to play.
    public var isUnavailable: Bool {
        isRemovedFromFeed && !isDownloaded
    }
}

struct EpisodeListeningSession: Identifiable, Hashable, Sendable {
    let id: Int64
    let episodeID: Int64
    let startedAt: Date
    let endedAt: Date
    let listenedSeconds: TimeInterval
    let wasCompletion: Bool
    let forwardSkipCount: Int
    let backwardSkipCount: Int
    /// Where in the episode this session played. Empty for sessions recorded before ranges were
    /// tracked, and for sessions imported from a backup that predates them.
    var heardRanges: [HeardRange] = []

    init(
        id: Int64,
        episodeID: Int64,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool,
        forwardSkipCount: Int,
        backwardSkipCount: Int,
        heardRanges: [HeardRange] = []
    ) {
        self.id = id
        self.episodeID = episodeID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.listenedSeconds = listenedSeconds
        self.wasCompletion = wasCompletion
        self.forwardSkipCount = forwardSkipCount
        self.backwardSkipCount = backwardSkipCount
        self.heardRanges = heardRanges
    }
}

struct EpisodePlaybackMetadata: Hashable, Sendable {
    var completionCount: Int
    var totalSessionCount: Int
    var totalListenedSeconds: TimeInterval
    var sessions: [EpisodeListeningSession]
    /// Every session's ranges merged, across all of them rather than just the loaded `sessions`.
    var heardRanges: [HeardRange] = []

    static let empty = EpisodePlaybackMetadata(
        completionCount: 0,
        totalSessionCount: 0,
        totalListenedSeconds: 0,
        sessions: []
    )

    init(
        completionCount: Int,
        totalSessionCount: Int,
        totalListenedSeconds: TimeInterval,
        sessions: [EpisodeListeningSession],
        heardRanges: [HeardRange] = []
    ) {
        self.completionCount = completionCount
        self.totalSessionCount = totalSessionCount
        self.totalListenedSeconds = totalListenedSeconds
        self.sessions = sessions
        self.heardRanges = heardRanges
    }
}

/// A stretch of an episode that played, in seconds from the start of the audio.
public struct HeardRange: Hashable, Sendable, Codable {
    public var start: TimeInterval
    public var end: TimeInterval

    public var length: TimeInterval { max(end - start, 0) }

    /// Sorted, with overlapping ranges (and ones a second or less apart) merged into one.
    public static func union(_ ranges: [HeardRange], joiningGapsUpTo tolerance: TimeInterval = 1) -> [HeardRange] {
        let sorted = ranges.filter { $0.length > 0 }.sorted { $0.start < $1.start }
        var merged: [HeardRange] = []
        for range in sorted {
            if let last = merged.last, range.start <= last.end + tolerance {
                merged[merged.count - 1].end = max(last.end, range.end)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    static func totalLength(of ranges: [HeardRange]) -> TimeInterval {
        union(ranges).reduce(0) { $0 + $1.length }
    }

    /// The `listen_sessions.heard_ranges` column's form: "12.0-340.5,400.0-912.3". Nil when empty.
    public static func encode(_ ranges: [HeardRange]) -> String? {
        guard !ranges.isEmpty else { return nil }
        return ranges
            .map { String(format: "%.1f-%.1f", $0.start, $0.end) }
            .joined(separator: ",")
    }

    /// Lenient: a malformed pair is skipped rather than failing the whole session.
    public static func decode(_ text: String?) -> [HeardRange] {
        guard let text, !text.isEmpty else { return [] }
        return text.split(separator: ",").compactMap { pair in
            let bounds = pair.split(separator: "-", maxSplits: 1)
            guard bounds.count == 2,
                  let start = Double(bounds[0]),
                  let end = Double(bounds[1]),
                  end > start
            else {
                return nil
            }
            return HeardRange(start: start, end: end)
        }
    }

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }
}

public enum ListEntityType: String, CaseIterable, Sendable, Codable {
    case episodes
    case shows
    case smartLists
}

/// The lists a new library starts with. Each is an ordinary list once it's made: renamed, edited
/// and deleted like any other. This is only the recipe, used when a library is first made and by
/// Settings → Restore Default Lists, which puts back the ones that are gone.
public enum DefaultEpisodeList: String, CaseIterable, Sendable {
    case allEpisodes
    case latestEpisodes
    case recentlyPlayed
    /// Somewhere for saved to be found: a newcomer saved an
    /// episode and had nowhere to look for it. Shut to begin with.
    case saved

    /// The same on every device, so two devices' first launches make one list, not two.
    public var syncID: String { "system:\(rawValue)" }

    public var title: String {
        switch self {
        case .allEpisodes: return String(localized: "All Episodes", bundle: .module)
        case .latestEpisodes: return String(localized: "Latest Episodes", bundle: .module)
        case .recentlyPlayed: return String(localized: "In Progress", bundle: .module)
        case .saved: return String(localized: "Saved", bundle: .module)
        }
    }

    var symbol: String {
        switch self {
        case .allEpisodes: return "line.3.horizontal.decrease.circle.fill"
        case .latestEpisodes: return "clock.circle.fill"
        // The system's mark for history. A play glyph named a row that doesn't play.
        case .recentlyPlayed: return "clock.arrow.circlepath"
        case .saved: return "star.circle.fill"
        }
    }

    public var sort: EpisodeSortOption {
        self == .recentlyPlayed ? .recentlyListenedFirst : .newestFirst
    }

    public var filter: EpisodeFilterOption {
        switch self {
        // Started and not finished, the latest listened first. It was
        // everything started, finished or not, under the name Recently Played.
        case .recentlyPlayed: return .inProgress
        // What's new and not heard: as every episode, newest first, it was All Episodes under
        // another name.
        case .latestEpisodes: return .unplayed
        case .allEpisodes, .saved: return .all
        }
    }

    public var dateFilter: EpisodeDateFilter {
        self == .latestEpisodes ? .inLast(2, .weeks) : .any
    }

    public var savedOnly: Bool { self == .saved }

    /// How many of its first episodes the library shows under its name to begin with: the two
    /// that are scanned for what's recent show some, the whole library none.
    public var libraryPreview: Int {
        switch self {
        case .allEpisodes, .saved: return 0
        case .latestEpisodes: return 5
        case .recentlyPlayed: return 3
        }
    }
}

public enum ShowSortOption: String, CaseIterable, Identifiable, Sendable, Codable {
    case titleAZ
    case titleZA
    case dateAddedNewest
    case dateAddedOldest
    case recentlyUpdated
    case leastRecentlyUpdated
    case recentlyListened
    case leastRecentlyListened

    public var id: String { rawValue }

    /// The sort dimension, independent of direction. Drives the field picker in the UI.
    public enum Field: CaseIterable, Identifiable, Sendable {
        case title
        case dateAdded
        case recentlyUpdated
        case recentlyListened

        public var id: Self { self }

        /// Direction applied when the field is freshly selected: title defaults to A→Z, the
        /// date fields to newest-first.
        public var defaultAscending: Bool {
            switch self {
            case .title: return true
            case .dateAdded, .recentlyUpdated, .recentlyListened: return false
            }
        }
    }

    public var field: Field {
        switch self {
        case .titleAZ, .titleZA: return .title
        case .dateAddedNewest, .dateAddedOldest: return .dateAdded
        case .recentlyUpdated, .leastRecentlyUpdated: return .recentlyUpdated
        case .recentlyListened, .leastRecentlyListened: return .recentlyListened
        }
    }

    public var isAscending: Bool {
        switch self {
        case .titleAZ, .dateAddedOldest, .leastRecentlyUpdated, .leastRecentlyListened: return true
        case .titleZA, .dateAddedNewest, .recentlyUpdated, .recentlyListened: return false
        }
    }

    public static func make(field: Field, ascending: Bool) -> ShowSortOption {
        switch field {
        case .title: return ascending ? .titleAZ : .titleZA
        case .dateAdded: return ascending ? .dateAddedOldest : .dateAddedNewest
        case .recentlyUpdated: return ascending ? .leastRecentlyUpdated : .recentlyUpdated
        case .recentlyListened: return ascending ? .leastRecentlyListened : .recentlyListened
        }
    }

    // Tolerate unknown/retired raw values in persisted backups (e.g. an old "mostUnplayed")
    // by falling back to the default rather than failing the decode. Encoding stays synthesized.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ShowSortOption(rawValue: raw) ?? .titleAZ
    }
}

public enum ShowFilterOption: String, CaseIterable, Identifiable, Sendable, Codable {
    case all
    case hasUnplayed
    /// Shows whose feed places episodes in seasons.
    case hasSeasons

    public var id: String { rawValue }

    // A retired raw value in a backup (the old "favorites", from when shows could be favourited) falls
    // back to All rather than failing the decode. Encoding stays synthesized.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ShowFilterOption(rawValue: raw) ?? .all
    }
}

public struct EpisodeList: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let title: String
    public let showID: Int64?
    public let selectedShowIDs: Set<Int64>?
    public let selectedListIDs: Set<Int64>
    public let sortOption: EpisodeSortOption
    public let filterOption: EpisodeFilterOption
    public let downloadedOnly: Bool
    public var savedOnly = false
    /// Has Transcript: keeps only episodes with a transcript: the feed names one, or one was made on the device.
    public var transcriptOnly = false
    public var bookmarksOnly = false
    /// Has Seasons: keeps only episodes the feed places in a season.
    public var seasonsOnly = false
    /// One season, by number, of each of the list's shows; nil for every season.
    public var season: Int?
    public let showHidden: Bool
    public let searchText: String
    public let randomSeed: UInt64?
    public let createdAt: Date
    public let updatedAt: Date
    /// Position in the library's Lists section. `var` so a drag can renumber the in-memory copy
    /// immediately and let the database catch up.
    public var displayOrder: Int

    public let entityType: ListEntityType

    /// Which publish dates the list keeps. Any for a list saved before date filters existed.
    public var dateFilter: EpisodeDateFilter = .any

    /// Which lengths the list keeps. Any for a list saved before length filters existed.
    public var lengthFilter: EpisodeLengthFilter = .any

    /// Leaves out episodes played from shows that aren't followed, which a list of what's
    /// been listened to otherwise includes. Nothing to any other list.
    public var followedOnly = false

    /// Unfollowed Episodes, in the list's shows: the episodes kept from
    /// shows that aren't followed (in any list, saved, or downloaded) are in this list
    /// as a show's are, held to its settings. Off, the list has only the ones added to it.
    public var includesUnfollowed = false
    /// The unfollowed shows picked one by one, by `FeedIdentity` key:
    /// only their kept episodes are in the list, and a show kept from later isn't. Read only
    /// while `includesUnfollowed` is off, which is all of them.
    public var unfollowedShowKeys: Set<String> = []

    /// Which unfollowed shows' kept episodes the list takes in.
    var unfollowedChoice: UnfollowedChoice {
        includesUnfollowed ? .all : (unfollowedShowKeys.isEmpty ? .noShows : .shows(unfollowedShowKeys))
    }

    /// How many of the list's first episodes show under its name in the library: none, 1, 3
    /// or 5 (`LibraryListPreviewPlan.amountChoices`).
    public var libraryPreview = 0

    /// Whether the library shows that preview as one band of covers that scrolls sideways,
    /// not as rows.
    public var libraryCovers = false
    /// How big those covers are. Kept while the list shows rows, for when it shows covers again.
    public var libraryCoverSize: LibraryCoverSize = .small

    /// Collapse Finished, as the reader set it: whether the library's preview gathers the
    /// list's finished episodes into one row ("2 Finished") where they stand. Nil until set,
    /// which is `collapsesFinished`'s default.
    public var libraryCollapsesFinished: Bool? = nil

    /// Whether the preview gathers finished episodes. Unless set, every list does but one
    /// whose status is Started: there, finished episodes are much of what the list is for.
    public var collapsesFinished: Bool {
        libraryCollapsesFinished ?? (filterOption != .listened)
    }

    /// Whether the list is the whole library with nothing left out: no shows or lists chosen, no
    /// status, date, length or text to pass. Every episode is in it already, so adding one by
    /// hand changes nothing, and it isn't offered as somewhere to add to.
    public var holdsWholeLibrary: Bool {
        selectedShowIDs == nil && selectedListIDs.isEmpty && !isSnapshot
            && filterOption == .all && !downloadedOnly && !savedOnly && !transcriptOnly && !bookmarksOnly && !seasonsOnly && season == nil
            && dateFilter == .any && lengthFilter == .any
            && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The list's own icon in the library; nil for its default.
    public var icon: ListIcon? = nil

    /// Per-episode membership overlay layered on the base query. `included` episodes are unioned
    /// into the result (the whole list, for a frozen snapshot); `excluded` episodes are subtracted
    /// (e.g. a base-query episode the user removed by hand). Empty for a pure query list.
    public var includedEpisodeIDs: Set<Int64> = []
    public var excludedEpisodeIDs: Set<Int64> = []
    /// Hand-added members the list shows whatever its own settings say: added with Add Anyway
    /// after being told the settings would filter them out. Also in `includedEpisodeIDs`.
    public var shownEpisodeIDs: Set<Int64> = []

    /// A list whose contents are only its own frozen members (a saved related/ranked snapshot),
    /// with no base query behind them. It carries no show scope — and neither does a
    /// library-wide query list, so without this flag the two are indistinguishable and an
    /// exclusion on a library-wide list would resolve its base to nothing, emptying the list.
    public var isSnapshot: Bool = false

    /// The group it is stored in on the root, by the group's id; nil for none. A group
    /// removed elsewhere still has its id here: read it through `ListGroup.resolve`.
    public var groupID: String? = nil

    /// Whether the list is made by hand: limited to no shows and no lists, or a fixed set,
    /// so all it holds is what was added to it.
    public var isHandMade: Bool {
        isSnapshot || (selectedShowIDs?.isEmpty == true && selectedListIDs.isEmpty)
    }

    /// Whether per-episode membership rows are stored for this list, regardless of whether they
    /// change the load path. Backup/export cares about the rows, not the path.
    var hasMemberOverlayRows: Bool {
        !includedEpisodeIDs.isEmpty || !excludedEpisodeIDs.isEmpty
    }

    /// Whether the list's base resolves to an explicit, bounded set of episodes; see
    /// `EpisodeQuerySpec.Scope.hasBoundedBase`.
    var hasBoundedBase: Bool { queryScope.hasBoundedBase }

    /// Whether the list takes the whole-list resolution path for its hand-edited members rather
    /// than the plain paginated query; see `EpisodeQuerySpec.Scope.hasMembershipOverlay`.
    var hasMembershipOverlay: Bool { queryScope.hasMembershipOverlay }

    public init(
        id: Int64,
        title: String,
        showID: Int64?,
        selectedShowIDs: Set<Int64>?,
        selectedListIDs: Set<Int64>,
        sortOption: EpisodeSortOption,
        filterOption: EpisodeFilterOption,
        downloadedOnly: Bool,
        savedOnly: Bool = false,
        transcriptOnly: Bool = false,
        bookmarksOnly: Bool = false,
        seasonsOnly: Bool = false,
        season: Int? = nil,
        showHidden: Bool,
        searchText: String,
        randomSeed: UInt64?,
        createdAt: Date,
        updatedAt: Date,
        displayOrder: Int,
        entityType: ListEntityType,
        dateFilter: EpisodeDateFilter = .any,
        lengthFilter: EpisodeLengthFilter = .any,
        followedOnly: Bool = false,
        includesUnfollowed: Bool = false,
        unfollowedShowKeys: Set<String> = [],
        libraryPreview: Int = 0,
        libraryCovers: Bool = false,
        libraryCoverSize: LibraryCoverSize = .small,
        libraryCollapsesFinished: Bool? = nil,
        icon: ListIcon? = nil,
        includedEpisodeIDs: Set<Int64> = [],
        excludedEpisodeIDs: Set<Int64> = [],
        shownEpisodeIDs: Set<Int64> = [],
        isSnapshot: Bool = false,
        groupID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.showID = showID
        self.selectedShowIDs = selectedShowIDs
        self.selectedListIDs = selectedListIDs
        self.sortOption = sortOption
        self.filterOption = filterOption
        self.downloadedOnly = downloadedOnly
        self.savedOnly = savedOnly
        self.transcriptOnly = transcriptOnly
        self.bookmarksOnly = bookmarksOnly
        self.seasonsOnly = seasonsOnly
        self.season = season
        self.showHidden = showHidden
        self.searchText = searchText
        self.randomSeed = randomSeed
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.displayOrder = displayOrder
        self.entityType = entityType
        self.dateFilter = dateFilter
        self.lengthFilter = lengthFilter
        self.followedOnly = followedOnly
        self.includesUnfollowed = includesUnfollowed
        self.unfollowedShowKeys = unfollowedShowKeys
        self.libraryPreview = libraryPreview
        self.libraryCovers = libraryCovers
        self.libraryCoverSize = libraryCoverSize
        self.libraryCollapsesFinished = libraryCollapsesFinished
        self.icon = icon
        self.includedEpisodeIDs = includedEpisodeIDs
        self.excludedEpisodeIDs = excludedEpisodeIDs
        self.shownEpisodeIDs = shownEpisodeIDs
        self.isSnapshot = isSnapshot
        self.groupID = groupID
    }
}

/// How the library's Shows section is sorted and filtered. Kept with the library, in
/// `library_prefs`.
public struct ShowsViewOptions: Hashable, Sendable {
    public var sortOption: ShowSortOption = .titleAZ
    public var filterOption: ShowFilterOption = .all
    /// Where Shows sits among the lists on the library's root: how many lists come before it.
    public var libraryPlace = 0
    /// How many shows sit under Shows there while it is open (1, 3 or 5).
    public var libraryPreview = 3
    /// Whether they are one band of covers that scrolls sideways, every show, not rows.
    public var libraryCovers = true
    /// How big those covers are.
    public var libraryCoverSize: LibraryCoverSize = .small
    /// The group Shows stands in on the root, by the group's id; nil for none. `libraryPlace` is
    /// then counted among the group's names.
    public var libraryGroup: String?

    public init(
        sortOption: ShowSortOption = .titleAZ,
        filterOption: ShowFilterOption = .all,
        libraryPlace: Int = 0,
        libraryPreview: Int = 3,
        libraryCovers: Bool = true,
        libraryCoverSize: LibraryCoverSize = .small,
        libraryGroup: String? = nil
    ) {
        self.sortOption = sortOption
        self.filterOption = filterOption
        self.libraryPlace = libraryPlace
        self.libraryPreview = libraryPreview
        self.libraryCovers = libraryCovers
        self.libraryCoverSize = libraryCoverSize
        self.libraryGroup = libraryGroup
    }
}

/// How big a band of covers on the library's root is: the rows' cover, as
/// it was, and one and a half and twice its side.
///
/// Stored in the one place Show As is, so it syncs and is backed up with it and an older
/// library reads as it did: positive for covers (1, 2, 3 for small, medium, large), 0 or
/// negative for rows, the size kept for when covers are chosen again (0 and 1 are what the
/// column held as a yes or no).
public enum LibraryCoverSize: Int, CaseIterable, Hashable, Sendable {
    case small = 1
    case medium = 2
    case large = 3

    /// Show As and the size as one stored number.
    public static func stored(covers: Bool, size: LibraryCoverSize) -> Int {
        covers ? size.rawValue : (size == .small ? 0 : -size.rawValue)
    }

    /// Show As and the size from the stored number; anything out of range is the small size.
    public static func read(_ stored: Int) -> (covers: Bool, size: LibraryCoverSize) {
        (stored > 0, LibraryCoverSize(rawValue: abs(stored)) ?? .small)
    }
}

extension Collection where Element == EpisodeList {
    /// The lists that include `listID` as a source, directly or by way of other lists: the ones it
    /// can't take as a source itself without making a loop.
    public func listIDs(including listID: Int64) -> Set<Int64> {
        var including: Set<Int64> = []
        var reached = [listID]
        while let current = reached.popLast() {
            for list in self where list.selectedListIDs.contains(current) && including.insert(list.id).inserted {
                reached.append(list.id)
            }
        }
        return including
    }
}

/// One line of a transcript: what was said from `start`, and by whom when the file says.
/// An untimed transcript (a web page, bare text) is paragraphs, each with `start` 0.
public struct TranscriptCue: Identifiable, Hashable, Sendable, Codable {
    /// The line's place in the transcript.
    public var id: Int
    public var start: TimeInterval
    public var end: TimeInterval?
    public var speaker: String?
    public var text: String

    public init(
        id: Int,
        start: TimeInterval,
        end: TimeInterval? = nil,
        speaker: String? = nil,
        text: String
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }
}

/// A publisher's transcript as the app keeps it, whichever format it came in.
public struct EpisodeTranscript: Hashable, Sendable {
    public var cues: [TranscriptCue]
    /// Whether the lines carry times: a line can be played from, and the one being said marked.
    public var isTimed: Bool

    /// The line being said at `time`: the last that has started. Nil before the first.
    public func cueIndex(at time: TimeInterval) -> Int? {
        guard isTimed else { return nil }
        var low = 0
        var high = cues.count
        while low < high {
            let middle = (low + high) / 2
            if cues[middle].start <= time { low = middle + 1 } else { high = middle }
        }
        return low == 0 ? nil : low - 1
    }

    public init(cues: [TranscriptCue], isTimed: Bool) {
        self.cues = cues
        self.isTimed = isTimed
    }
}

public struct EpisodeChapter: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval?

    public var duration: TimeInterval? {
        guard let endTime else {
            return nil
        }

        return max(endTime - startTime, 0)
    }

    public func contains(playbackTime: TimeInterval) -> Bool {
        guard playbackTime >= startTime else {
            return false
        }

        guard let endTime else {
            return true
        }

        return playbackTime < endTime
    }

    public init(id: String, title: String, startTime: TimeInterval, endTime: TimeInterval?) {
        self.id = id
        self.title = title
        self.startTime = startTime
        self.endTime = endTime
    }
}

extension Array where Element == EpisodeChapter {
    public func currentChapterIndex(for playbackTime: TimeInterval) -> Int? {
        guard !isEmpty else {
            return nil
        }

        for index in indices.reversed() where self[index].contains(playbackTime: playbackTime) {
            return index
        }

        return nil
    }

    public func currentChapter(for playbackTime: TimeInterval) -> EpisodeChapter? {
        guard let index = currentChapterIndex(for: playbackTime) else {
            return nil
        }

        return self[index]
    }
}

public enum EpisodeSortOption: String, CaseIterable, Identifiable, Sendable, Codable {
    case newestFirst
    case oldestFirst
    case titleAZ
    case titleZA
    case mostPlayed
    case leastPlayed
    case recentlyListenedFirst
    case leastRecentlyListenedFirst
    case longest
    case shortest
    case random
    /// The order episodes were added to the list by hand, first added first; a list's other
    /// episodes after them, newest first. For a hand-picked list used as a queue.
    case asAdded
    /// The publisher's own order: by season, then episode number, first first; an episode the
    /// feed gives no number goes by its date after the numbered ones of its season.
    case episodeOrder
    /// The publisher's order, last first.
    case episodeOrderLastFirst

    /// An order that playing an episode changes, so "the next one" is read from the order
    /// play began in, not from the list as it stands.
    var movesWithPlayback: Bool {
        isByListening || self == .mostPlayed || self == .leastPlayed
    }

    /// Ordered by when each episode was last played: its rows show that date.
    public var isByListening: Bool {
        self == .recentlyListenedFirst || self == .leastRecentlyListenedFirst
    }

    public var id: String { rawValue }

    /// The sort dimension, independent of direction. Drives the field picker in list settings,
    /// like `ShowSortOption.Field` does for shows.
    public enum Field: CaseIterable, Identifiable, Sendable {
        case published
        case title
        case timesPlayed
        case length
        case recentlyListened
        case random
        case added
        case episode

        public var id: Self { self }

        /// Direction applied when the field is freshly selected: title A→Z, everything else
        /// biggest or latest first.
        public var defaultAscending: Bool {
            self == .title || self == .episode
        }

        /// Random has no direction to flip, and the order added is the one way.
        public var hasDirection: Bool {
            self != .random && self != .added
        }
    }

    public var field: Field {
        switch self {
        case .newestFirst, .oldestFirst: return .published
        case .titleAZ, .titleZA: return .title
        case .mostPlayed, .leastPlayed: return .timesPlayed
        case .longest, .shortest: return .length
        case .recentlyListenedFirst, .leastRecentlyListenedFirst: return .recentlyListened
        case .random: return .random
        case .asAdded: return .added
        case .episodeOrder, .episodeOrderLastFirst: return .episode
        }
    }

    public var isAscending: Bool {
        switch self {
        case .oldestFirst, .titleAZ, .leastPlayed, .shortest, .leastRecentlyListenedFirst, .asAdded, .episodeOrder: return true
        case .newestFirst, .titleZA, .mostPlayed, .longest, .recentlyListenedFirst, .random, .episodeOrderLastFirst: return false
        }
    }

    public static func make(field: Field, ascending: Bool) -> EpisodeSortOption {
        switch field {
        case .published: return ascending ? .oldestFirst : .newestFirst
        case .title: return ascending ? .titleAZ : .titleZA
        case .timesPlayed: return ascending ? .leastPlayed : .mostPlayed
        case .length: return ascending ? .shortest : .longest
        case .recentlyListened: return ascending ? .leastRecentlyListenedFirst : .recentlyListenedFirst
        case .random: return .random
        case .added: return .asAdded
        case .episode: return ascending ? .episodeOrder : .episodeOrderLastFirst
        }
    }

    /// Ends in the episode's GUID and then its row id, so episodes that tie on everything else
    /// keep one order: paged with OFFSET, a tie could otherwise land a row on two pages, or on
    /// none. The GUID comes first because it is the feed's, the same on every device and across
    /// an unfollow and a follow; row ids are this library's own. The id settles only two
    /// episodes of different shows with one GUID published in the same second.
    var sqlOrderClause: String {
        switch self {
        case .newestFirst: return "e.published_at DESC, e.guid DESC, e.id DESC"
        case .oldestFirst: return "e.published_at ASC, e.guid ASC, e.id ASC"
        // Episodes of one title newest first, as every other order settles a tie: by row id
        // alone, two devices listed them differently.
        case .titleAZ: return "e.title COLLATE NOCASE ASC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .titleZA: return "e.title COLLATE NOCASE DESC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .mostPlayed: return "COALESCE(ls.play_count, 0) DESC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .leastPlayed: return "COALESCE(ls.play_count, 0) ASC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .recentlyListenedFirst:
            // Episodes never played (NULL last_played_at) sort after anything with a listen time.
            return "(CASE WHEN ls.last_played_at IS NULL THEN 1 ELSE 0 END) ASC, ls.last_played_at DESC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .leastRecentlyListenedFirst:
            // Never-played episodes still go last: they weren't listened to long ago, they weren't
            // listened to at all.
            return "(CASE WHEN ls.last_played_at IS NULL THEN 1 ELSE 0 END) ASC, ls.last_played_at ASC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .longest: return "COALESCE(e.feed_duration, 0) DESC, e.published_at DESC, e.guid DESC, e.id DESC"
        // Unknown lengths last: counted as zero, the episodes with no length led the list.
        case .shortest: return "(e.feed_duration IS NULL OR e.feed_duration <= 0) ASC, e.feed_duration ASC, e.published_at DESC, e.guid DESC, e.id DESC"
        case .random: return "e.published_at DESC, e.guid DESC, e.id DESC"
        // The database puts the members' own order ahead of this (`memberOrderListID`).
        case .asAdded: return "e.published_at DESC, e.guid DESC, e.id DESC"
        // An episode with no season goes after the seasons (a feed numbering its episodes but
        // not its seasons has every one there, which is then simply by number); within a
        // season, one with no number after the numbered ones, by date.
        // One with neither, of a show with seasons, stands by its date among them
        // (`EffectiveNumberingSQL`).
        case .episodeOrder:
            let season = EffectiveNumberingSQL.season, number = EffectiveNumberingSQL.number
            return "(\(season) IS NULL) ASC, \(season) ASC, (\(number) IS NULL) ASC, \(number) ASC, e.published_at ASC, e.guid ASC, e.id ASC"
        case .episodeOrderLastFirst:
            let season = EffectiveNumberingSQL.season, number = EffectiveNumberingSQL.number
            return "(\(season) IS NULL) ASC, \(season) DESC, (\(number) IS NULL) ASC, \(number) DESC, e.published_at DESC, e.guid DESC, e.id DESC"
        }
    }

    /// For the date orders, the comparison that keeps a page to the episodes after a given one,
    /// in this order: a page deep in a long list then starts from that episode through the
    /// index, rather than counting off every row before it. Nil for the other orders.
    var keysetComparison: String? {
        switch self {
        case .newestFirst: "<"
        case .oldestFirst: ">"
        default: nil
        }
    }
}

/// Which slice of listen state a list shows. A single choice — each case is one answer to "where
/// am I with this episode?". Whether it's downloaded is a separate dimension that combines with
/// any of these (`downloadedOnly` on the list), so it isn't a case here.
public enum EpisodeFilterOption: String, CaseIterable, Identifiable, Sendable, Codable {
    case all
    case unplayed
    case inProgress
    case neverStarted
    case played
    case listened

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return String(localized: "Any", bundle: .module)
        case .unplayed: return String(localized: "Unplayed", bundle: .module)
        case .inProgress: return String(localized: "In Progress", bundle: .module)
        case .neverStarted: return String(localized: "Never Started", bundle: .module)
        case .played: return String(localized: "Finished", bundle: .module)
        case .listened: return String(localized: "Started", bundle: .module)
        }
    }

    /// SQL, not copy: plain literals, so none of it reaches the String Catalog.
    var sqlPredicate: String {
        switch self {
        case .all:
            return "1 = 1"
        case .unplayed:
            return "COALESCE(ls.is_played, 0) = 0"
        case .played:
            return "COALESCE(ls.is_played, 0) = 1"
        case .inProgress:
            return "COALESCE(ls.is_played, 0) = 0 AND COALESCE(ls.position_seconds, 0) > 0"
        case .neverStarted:
            return "COALESCE(ls.is_played, 0) = 0 AND COALESCE(ls.position_seconds, 0) = 0"
        case .listened:
            // Parenthesized: the predicate is ANDed with the list's scope and other filters, and
            // a bare OR let played episodes from other shows (and hidden ones) through.
            return "(ls.last_played_at IS NOT NULL OR COALESCE(ls.play_count, 0) > 0)"
        }
    }

    /// `sqlPredicate` in Swift, for the two places the database can't answer: a player update
    /// whose write hasn't landed yet, and an audition, which has no row. Everything that can be
    /// asked of the database is; `EpisodeFilterParityTests` holds the two to the same answers.
    public func admits(_ state: EpisodeListenState) -> Bool {
        switch self {
        case .all:
            return true
        case .unplayed:
            return !state.isPlayed
        case .played:
            return state.isPlayed
        case .inProgress:
            return !state.isPlayed && state.positionSeconds > 0
        case .neverStarted:
            return !state.isPlayed && state.positionSeconds == 0
        case .listened:
            return state.lastPlayedAt != nil || state.playCount > 0
        }
    }

    static let downloadedSQLPredicate = "ed.local_filename IS NOT NULL"

    /// Folds a filter stored before the status/download split into the current shape. Lists used
    /// to pick "Downloaded" as one of the filter choices and carry a separate Hide Played switch
    /// that only ever subtracted played episodes; both now map onto a status plus
    /// `downloadedOnly`. Hide Played on Listened has no exact status, so it lands on the nearest
    /// one, In Progress. Unknown raw values fall back to Any rather than dropping the list.
    ///
    /// The schema migration applies the same mapping in SQL — keep the two in step.
    static func resolvingLegacy(
        rawValue: String?,
        hidePlayed: Bool,
        downloadedOnly: Bool = false
    ) -> (filter: EpisodeFilterOption, downloadedOnly: Bool) {
        let isLegacyDownloaded = rawValue == "downloaded"
        var filter: EpisodeFilterOption = isLegacyDownloaded ? .all : rawValue.flatMap(EpisodeFilterOption.init(rawValue:)) ?? .all
        if hidePlayed {
            switch filter {
            case .all: filter = .unplayed
            case .listened: filter = .inProgress
            case .unplayed, .inProgress, .neverStarted, .played: break
            }
        }
        return (filter, downloadedOnly || isLegacyDownloaded)
    }

    /// Restores a list's per-device filter from UserDefaults, folding the pre-split keys in once:
    /// the migrated values are written back and the old Hide Played key removed, so a later
    /// explicit choice (say, back to Any) isn't overridden by the stale switch on next launch.
    public static func restoreDefaults(
        filterKey: String,
        downloadedOnlyKey: String,
        legacyHidePlayedKey: String,
        in defaults: UserDefaults
    ) -> (filter: EpisodeFilterOption, downloadedOnly: Bool) {
        let raw = defaults.string(forKey: filterKey)
        let restored = resolvingLegacy(
            rawValue: raw,
            hidePlayed: defaults.bool(forKey: legacyHidePlayedKey),
            downloadedOnly: defaults.bool(forKey: downloadedOnlyKey)
        )
        if defaults.object(forKey: legacyHidePlayedKey) != nil || raw == "downloaded" {
            defaults.removeObject(forKey: legacyHidePlayedKey)
            defaults.set(restored.filter.rawValue, forKey: filterKey)
            defaults.set(restored.downloadedOnly, forKey: downloadedOnlyKey)
        }
        return restored
    }
}

/// Which stretch of publish dates a list keeps. Like `downloadedOnly`, it's its own dimension and
/// combines with any status. Fixed dates are whole days in the device's calendar: Before and After
/// leave the chosen day out, Between keeps both ends. Relative ranges count back from now, so a
/// saved "In the Last 2 Weeks" list keeps moving.
public enum EpisodeDateFilter: Hashable, Sendable {
    case any
    case inLast(Int, EpisodeDateUnit)
    case notInLast(Int, EpisodeDateUnit)
    case before(Date)
    case after(Date)
    case between(Date, Date)

    public enum Kind: String, CaseIterable, Identifiable, Sendable {
        case any
        case inLast
        case notInLast
        case before
        case after
        case between

        public var id: String { rawValue }

        var isRelative: Bool { self == .inLast || self == .notInLast }
    }

    public var kind: Kind {
        switch self {
        case .any: return .any
        case .inLast: return .inLast
        case .notInLast: return .notInLast
        case .before: return .before
        case .after: return .after
        case .between: return .between
        }
    }

    /// The count of a relative range; 1 for the other kinds, so a switch to a relative kind has
    /// somewhere to start. Setting it on a non-relative filter does nothing.
    public var amount: Int {
        get {
            switch self {
            case let .inLast(amount, _), let .notInLast(amount, _): return amount
            default: return 1
            }
        }
        set {
            let amount = max(1, newValue)
            switch self {
            case let .inLast(_, unit): self = .inLast(amount, unit)
            case let .notInLast(_, unit): self = .notInLast(amount, unit)
            default: break
            }
        }
    }

    public var unit: EpisodeDateUnit {
        get {
            switch self {
            case let .inLast(_, unit), let .notInLast(_, unit): return unit
            default: return .months
            }
        }
        set {
            switch self {
            case let .inLast(amount, _): self = .inLast(amount, newValue)
            case let .notInLast(amount, _): self = .notInLast(amount, newValue)
            default: break
            }
        }
    }

    /// The fixed day of Before and After, and the first day of Between.
    public var startDay: Date? {
        get {
            switch self {
            case let .before(day), let .after(day), let .between(day, _): return day
            default: return nil
            }
        }
        set {
            guard let newValue else { return }
            switch self {
            case .before: self = .before(newValue)
            case .after: self = .after(newValue)
            case let .between(_, end): self = .between(newValue, end)
            default: break
            }
        }
    }

    /// The last day of Between.
    public var endDay: Date? {
        get {
            if case let .between(_, end) = self { return end }
            return nil
        }
        set {
            guard let newValue, case let .between(start, _) = self else { return }
            self = .between(start, newValue)
        }
    }

    /// The filter switched to another kind, carrying over what still makes sense: a relative
    /// range keeps its count and unit, a fixed one keeps its days, and moving between the two
    /// turns "the last 2 weeks" into the day two weeks ago (and back to a month from scratch).
    public func changingKind(to kind: Kind, now: Date = Date(), calendar: Calendar = .current) -> EpisodeDateFilter {
        guard kind != self.kind else { return self }
        let today = calendar.startOfDay(for: now)
        let anchor: Date = {
            switch self {
            case let .before(day), let .after(day): return day
            case let .between(start, _): return start
            case let .inLast(amount, unit), let .notInLast(amount, unit):
                return calendar.startOfDay(for: calendar.date(byAdding: unit.component, value: -amount, to: now) ?? now)
            case .any:
                return calendar.date(byAdding: .month, value: -1, to: today) ?? today
            }
        }()

        switch kind {
        case .any:
            return .any
        case .inLast:
            return .inLast(amount, unit)
        case .notInLast:
            return .notInLast(amount, unit)
        case .before:
            if case let .between(_, end) = self { return .before(end) }
            return .before(anchor)
        case .after:
            return .after(anchor)
        case .between:
            if case let .before(day) = self {
                return .between(calendar.date(byAdding: .month, value: -1, to: day) ?? day, day)
            }
            return .between(anchor, max(anchor, today))
        }
    }

    /// The publish dates the filter keeps, as a half-open `lower ..< upper`; a nil end is open.
    public func bounds(now: Date = Date(), calendar: Calendar = .current) -> (lower: Date?, upper: Date?) {
        func dayAfter(_ day: Date) -> Date {
            let start = calendar.startOfDay(for: day)
            return calendar.date(byAdding: .day, value: 1, to: start) ?? start
        }

        switch self {
        case .any:
            return (nil, nil)
        case let .inLast(amount, unit):
            return (calendar.date(byAdding: unit.component, value: -amount, to: now), nil)
        case let .notInLast(amount, unit):
            return (nil, calendar.date(byAdding: unit.component, value: -amount, to: now))
        case let .before(day):
            return (nil, calendar.startOfDay(for: day))
        case let .after(day):
            return (dayAfter(day), nil)
        case let .between(start, end):
            return (calendar.startOfDay(for: min(start, end)), dayAfter(max(start, end)))
        }
    }

    public func contains(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let bounds = bounds(now: now, calendar: calendar)
        if let lower = bounds.lower, date < lower { return false }
        if let upper = bounds.upper, date >= upper { return false }
        return true
    }

    /// The WHERE term for `e.published_at`, or nil when every date passes. The bounds are numbers
    /// the app computed, so they go in as literals rather than placeholders.
    func sqlPredicate(now: Date = Date(), calendar: Calendar = .current) -> String? {
        let bounds = bounds(now: now, calendar: calendar)
        var terms: [String] = []
        if let lower = bounds.lower {
            terms.append("e.published_at >= \(lower.timeIntervalSince1970)")
        }
        if let upper = bounds.upper {
            terms.append("e.published_at < \(upper.timeIntervalSince1970)")
        }
        return terms.isEmpty ? nil : "(\(terms.joined(separator: " AND ")))"
    }
}

public enum EpisodeDateUnit: String, CaseIterable, Identifiable, Sendable, Codable {
    case days
    case weeks
    case months
    case years

    public var id: String { rawValue }

    var component: Calendar.Component {
        switch self {
        case .days: return .day
        case .weeks: return .weekOfYear
        case .months: return .month
        case .years: return .year
        }
    }
}

extension EpisodeDateFilter: Codable {
    /// The span List Settings' stepper offers. A backup can carry anything, and a value outside
    /// it (9999 Years) showed a stepper stuck at a number it can't reach.
    public static let amountRange = 1 ... 999

    private enum CodingKeys: String, CodingKey {
        case kind
        case amount
        case unit
        case start
        case end
    }

    // Days are written as seconds since 1970 rather than through the coder's date strategy, so
    // the stored list row, UserDefaults and a backup archive all hold the same thing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kindRaw = try container.decodeIfPresent(String.self, forKey: .kind)
        let amount = try container.decodeIfPresent(Int.self, forKey: .amount) ?? 1
        let unit = try container.decodeIfPresent(String.self, forKey: .unit).flatMap(EpisodeDateUnit.init(rawValue:)) ?? .months
        let start = try container.decodeIfPresent(Double.self, forKey: .start).map(Date.init(timeIntervalSince1970:))
        let end = try container.decodeIfPresent(Double.self, forKey: .end).map(Date.init(timeIntervalSince1970:))

        // An unknown kind, or one missing its days, reads as Any rather than failing the decode.
        let clamped = min(max(amount, Self.amountRange.lowerBound), Self.amountRange.upperBound)
        switch kindRaw.flatMap(Kind.init(rawValue:)) {
        case .inLast: self = .inLast(clamped, unit)
        case .notInLast: self = .notInLast(clamped, unit)
        case .before: self = start.map(EpisodeDateFilter.before) ?? .any
        case .after: self = start.map(EpisodeDateFilter.after) ?? .any
        case .between:
            // Days held in the wrong order are put right, as picking them does.
            if let start, let end {
                self = .between(min(start, end), max(start, end))
            } else {
                self = .any
            }
        case .any, nil: self = .any
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind.rawValue, forKey: .kind)
        switch self {
        case .any:
            break
        case let .inLast(amount, unit), let .notInLast(amount, unit):
            try container.encode(amount, forKey: .amount)
            try container.encode(unit.rawValue, forKey: .unit)
        case let .before(day), let .after(day):
            try container.encode(day.timeIntervalSince1970, forKey: .start)
        case let .between(start, end):
            try container.encode(start.timeIntervalSince1970, forKey: .start)
            try container.encode(end.timeIntervalSince1970, forKey: .end)
        }
    }

    /// The filter as a list row or UserDefaults stores it: nil for Any, so rows written before
    /// date filters existed (or by a build without them) read as Any.
    public var storageString: String? {
        guard self != .any else { return nil }
        // Keys in one order, so the same filter is always the same text: unordered, a list
        // saved again unchanged was a different row to anything comparing or hashing it.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public init(storageString: String?) {
        guard let storageString,
              let filter = try? JSONDecoder().decode(EpisodeDateFilter.self, from: Data(storageString.utf8))
        else {
            self = .any
            return
        }
        self = filter
    }
}

#if DEBUG
extension PodcastShow {
    public static let preview = PodcastShow(
        id: 1,
        feedURL: "https://feeds.example.com/hill",
        title: "On Our Hill",
        author: "Hillside FM",
        summary: "Edmund Crake and guests discuss the history of ideas.",
        artworkURL: nil,
        addedAt: Date(),
        episodeCount: 312,
        unplayedCount: 47
    )

    public static let previewList: [PodcastShow] = [
        .preview,
        PodcastShow(
            id: 2,
            feedURL: "https://feeds.example.com/past",
            title: "The Past Is Weather",
            author: "Tall Ships Podcasts",
            summary: "Ada Lorimer and Phineas Thornbury wander through the oddest storms anyone thought to write down.",
            artworkURL: nil,
            addedAt: Date().addingTimeInterval(-86_400 * 7),
            episodeCount: 89,
            unplayedCount: 12
        ),
    ]
}

extension PodcastEpisode {
    public static let previewUnplayed = PodcastEpisode(
        id: 1,
        showID: 1,
        guid: "ep-1",
        title: "The Salted War",
        showTitle: "On Our Hill",
        episodeDescription: "Edmund Crake and guests discuss the legendary Salted War and its long legacy in coastal cooking, from the first ballads to modern retellings.",
        audioURL: "https://example.com/ep1.mp3",
        publishedAt: Date().addingTimeInterval(-86_400 * 3),
        duration: 2820,
        state: .empty,
        episodeArtworkURL: nil,
        showArtworkURL: nil,
        isHidden: false,
        isSaved: false,
        download: nil
    )

    public static let previewInProgress = PodcastEpisode(
        id: 2,
        showID: 1,
        guid: "ep-2",
        title: "Old Ledgers",
        showTitle: "On Our Hill",
        episodeDescription: "The story of the ledgers kept by a harbour town since 1215 and their enduring legacy for bookkeeping.",
        audioURL: "https://example.com/ep2.mp3",
        publishedAt: Date().addingTimeInterval(-86_400 * 10),
        duration: 3240,
        state: EpisodeListenState(positionSeconds: 1100, isPlayed: false, playCount: 0, lastPlayedAt: nil),
        episodeArtworkURL: nil,
        showArtworkURL: nil,
        isHidden: false,
        isSaved: false,
        download: nil
    )

    public static let previewPlayed = PodcastEpisode(
        id: 3,
        showID: 1,
        guid: "ep-3",
        title: "The Black Frost",
        showTitle: "On Our Hill",
        episodeDescription: "The winter that froze every river in the valley, and what the town built on the ice.",
        audioURL: "https://example.com/ep3.mp3",
        publishedAt: Date().addingTimeInterval(-86_400 * 30),
        duration: 2640,
        state: EpisodeListenState(positionSeconds: 0, isPlayed: true, playCount: 2, lastPlayedAt: Date().addingTimeInterval(-86_400 * 5)),
        episodeArtworkURL: nil,
        showArtworkURL: nil,
        isHidden: false,
        isSaved: false,
        download: nil
    )

    public static let previewList: [PodcastEpisode] = [.previewUnplayed, .previewInProgress, .previewPlayed]
}
#endif

/// Which episode lengths a list keeps: a commute's worth, a long listen. An episode whose
/// length isn't known passes only Any, since nothing says which side of a bound it falls.
public enum EpisodeLengthFilter: String, CaseIterable, Identifiable, Sendable, Codable {
    case any
    case under20
    case from20to45
    case from45to90
    case over90

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .any: String(localized: "Any Length", bundle: .module)
        case .under20: String(localized: "Under 20 min", bundle: .module)
        case .from20to45: String(localized: "20 to 45 min", bundle: .module)
        case .from45to90: String(localized: "45 to 90 min", bundle: .module)
        case .over90: String(localized: "Over 90 min", bundle: .module)
        }
    }

    /// As the list's row keeps it; nil for Any.
    public var storageString: String? { self == .any ? nil : rawValue }

    public init(storageString: String?) {
        self = storageString.flatMap(EpisodeLengthFilter.init(rawValue:)) ?? .any
    }

    /// The lengths kept, in seconds, as a half-open `lower ..< upper`; a nil end is open.
    public var bounds: (lower: TimeInterval?, upper: TimeInterval?) {
        switch self {
        case .any: (nil, nil)
        case .under20: (nil, 20 * 60)
        case .from20to45: (20 * 60, 45 * 60)
        case .from45to90: (45 * 60, 90 * 60)
        case .over90: (90 * 60, nil)
        }
    }

    public func contains(_ duration: TimeInterval?) -> Bool {
        guard self != .any else { return true }
        guard let duration, duration > 0 else { return false }
        if let lower = bounds.lower, duration < lower { return false }
        if let upper = bounds.upper, duration >= upper { return false }
        return true
    }

    /// The WHERE term for the feed's length (`e.feed_duration`), or nil when every length
    /// passes. The bounds are the app's own numbers, so they go in as literals.
    func sqlPredicate() -> String? {
        guard self != .any else { return nil }
        var terms = ["e.feed_duration > 0"]
        if let lower = bounds.lower { terms.append("e.feed_duration >= \(lower)") }
        if let upper = bounds.upper { terms.append("e.feed_duration < \(upper)") }
        return "(\(terms.joined(separator: " AND ")))"
    }
}

/// Which shows that aren't followed a list takes the kept episodes of: none, every one
/// (those kept later too), or the ones picked, by `FeedIdentity` key.
public enum UnfollowedChoice: Equatable, Sendable {
    case noShows
    case all
    case shows(Set<String>)

    /// Whether an episode kept from the show with this key is taken.
    func takes(_ key: String) -> Bool {
        switch self {
        case .noShows: false
        case .all: true
        case .shows(let keys): keys.contains(key)
        }
    }

    /// As a list's column keeps the picked ones: their keys, sorted, a line each.
    static func storage(_ keys: Set<String>) -> String { keys.sorted().joined(separator: "\n") }
    public static func keys(storage: String?) -> Set<String> {
        Set((storage ?? "").split(separator: "\n").map(String.init))
    }
}

/// What a list that took what was kept of an unfollowed show takes once the show is
/// followed: the whole show, where the list is limited to shows, or only
/// the episodes that were kept, as hand-added ones.
public enum UnfollowedPickCarry: Equatable, Sendable {
    case wholeShow
    case keptEpisodes
}

/// A show that isn't followed and has episodes kept from it, as List Settings offers it.
public struct UnfollowedShow: Identifiable, Hashable, Sendable {
    /// The show's `FeedIdentity` key.
    public let id: String
    public let title: String
    public let artworkURL: String?
    /// How many of its episodes are kept.
    public let keptCount: Int

    public init(id: String, title: String, artworkURL: String?, keptCount: Int) {
        self.id = id
        self.title = title
        self.artworkURL = artworkURL
        self.keptCount = keptCount
    }
}

/// What an unfollow removes of what the reader marked in the show: theirs to choose, as
/// the act's input. What isn't removed stays, as ordinary episodes of a show that isn't
/// followed. The place and finish of what stays are the unfollow's `keepingHeldProgress`.
public struct UnfollowRemoval: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// The show's episodes that lists hold by hand, let go of by each list.
    public static let listEpisodes = UnfollowRemoval(rawValue: 1 << 0)
    public static let saved = UnfollowRemoval(rawValue: 1 << 1)
    /// Bookmarks, with their notes.
    public static let bookmarks = UnfollowRemoval(rawValue: 1 << 2)
    /// This device's downloads of the show. A rule's go with their episodes either way.
    public static let downloads = UnfollowRemoval(rawValue: 1 << 3)

    public static let everything: UnfollowRemoval = [.listEpisodes, .saved, .bookmarks, .downloads]
}

/// What is kept of a show were it unfollowed now, counted: with none of it, there is
/// nothing to ask.
public struct UnfollowHoldings: Hashable, Sendable {
    /// Episodes of the show that lists hold by hand, each once.
    public var listEpisodes: Int
    public var saved: Int
    public var bookmarks: Int
    /// Downloads made by hand.
    public var downloads: Int
    /// Of the episodes that would stay, those started or finished.
    public var withProgress: Int

    public init(listEpisodes: Int, saved: Int, bookmarks: Int, downloads: Int, withProgress: Int) {
        self.listEpisodes = listEpisodes
        self.saved = saved
        self.bookmarks = bookmarks
        self.downloads = downloads
        self.withProgress = withProgress
    }

    public var isEmpty: Bool { listEpisodes == 0 && saved == 0 && bookmarks == 0 && downloads == 0 }
}

