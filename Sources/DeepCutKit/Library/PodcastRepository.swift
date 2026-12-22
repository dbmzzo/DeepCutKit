// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(AVFoundation)
import AVFoundation
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(os)
import os
#endif

public enum PodcastRepositoryError: LocalizedError, Equatable, Sendable {
    case invalidURL
    case feedLoadFailed
    /// The server says the feed isn't there (404 or 410).
    case feedNotFound
    /// Any other HTTP error from the feed's server.
    case feedServerError
    /// A redirect from a public host into the local network, which isn't followed.
    case feedRedirectBlocked
    case feedTooLarge
    case showNotFound
    case invalidOPML
    case opmlContainsNoFeeds
    case opmlImportFailed
    case invalidListeningDataBackup
    case listeningDataVersionUnsupported(Int)
    case invalidListsBackup
    case listsBackupVersionUnsupported(Int)
    case invalidLibraryArchive
    case libraryArchiveMissingFile(String)
    case unsupportedLibraryArchiveCompression
    case episodeNotFound
    case unsupportedEpisodeAudioURL
    case episodeDownloadFailed
    /// Past the download cap: audio that never ends, or a file far past any episode.
    case episodeTooLarge
    /// The feed is a show already followed under another address: the same `<podcast:guid>`, or
    /// the address that show's feed moved to.
    case alreadyFollowing(title: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "Enter a feed URL, like https://example.com/feed.xml.", bundle: .module)
        case .feedLoadFailed:
            return String(localized: "Couldn’t load that feed. Check the URL and try again.", bundle: .module)
        case .feedNotFound:
            return String(localized: "That feed isn’t at that address anymore.", bundle: .module)
        case .feedServerError:
            return String(localized: "The feed’s server had a problem. Try again later.", bundle: .module)
        case .feedRedirectBlocked:
            return String(localized: "That feed points into your local network, which \(EngineHost.name) won’t open.", bundle: .module)
        case .feedTooLarge:
            return String(localized: "That feed is too large.", bundle: .module)
        case .showNotFound:
            return String(localized: "That show is no longer in your library.", bundle: .module)
        case .invalidOPML:
            return String(localized: "That file isn’t an OPML file \(EngineHost.name) can read.", bundle: .module)
        case .opmlContainsNoFeeds:
            return String(localized: "That OPML file has no shows in it.", bundle: .module)
        case .opmlImportFailed:
            return String(localized: "Couldn’t add any of the shows in that OPML file.", bundle: .module)
        case .invalidListeningDataBackup, .invalidListsBackup, .invalidLibraryArchive:
            return String(localized: "That file isn’t a \(EngineHost.name) backup.", bundle: .module)
        case .listeningDataVersionUnsupported, .listsBackupVersionUnsupported:
            return String(localized: "This backup is from a newer version of \(EngineHost.name). Update the app, then try again.", bundle: .module)
        case .libraryArchiveMissingFile:
            return String(localized: "That backup is incomplete. Export it again, then try again.", bundle: .module)
        case .unsupportedLibraryArchiveCompression:
            return String(localized: "\(EngineHost.name) can’t open that backup. Export it again, then try again.", bundle: .module)
        case .episodeNotFound:
            return String(localized: "That episode is no longer in your library.", bundle: .module)
        case .unsupportedEpisodeAudioURL:
            return String(localized: "This episode has no audio file to download.", bundle: .module)
        case .episodeDownloadFailed:
            return String(localized: "Couldn’t download this episode. Try again.", bundle: .module)
        case .episodeTooLarge:
            return String(localized: "That episode is too large to download.", bundle: .module)
        case let .alreadyFollowing(title):
            return String(localized: "You already follow “\(title)” at another address.", bundle: .module, comment: "Following a feed that is a show already followed, under another address.")
        }
    }
}

/// An alert for something that didn't work: a title naming the action ("Couldn’t Add Show"),
/// then what happened in plain words and what to do. Every error an alert or toast shows goes
/// through `message(for:)`, so none shows raw system or database text.
public struct ErrorAlert: Equatable, Sendable {
    public let title: String
    public let message: String

    /// Titles are literals ("Couldn’t Add Show"), so they're typed as resources: the build puts
    /// each in the String Catalog without a `String(localized:)` at every call.
    public init(_ title: LocalizedStringResource, _ error: Error) {
        self.title = String(localized: title)
        message = Self.message(for: error)
    }

    public init(_ title: LocalizedStringResource, message: String) {
        self.title = String(localized: title)
        self.message = message
    }

    public static func message(for error: Error) -> String {
        switch error {
        case let error as PodcastRepositoryError:
            return error.localizedDescription
        case let error as RSSFeedParserError:
            return error.localizedDescription
        case let error as iTunesPodcastSearchError:
            return error.localizedDescription
        case let error as any ReaderFacingError:
            return error.localizedDescription
        case is PodcastDatabaseError:
            return String(localized: "Something went wrong in your library. Try again.", bundle: .module)
        case is DecodingError:
            return String(localized: "That file isn’t a \(EngineHost.name) backup.", bundle: .module)
        default:
            break
        }
        if let urlError = Self.urlError(in: error) {
            return message(for: urlError)
        }
        if (error as NSError).domain == XMLParser.errorDomain {
            return RSSFeedParserError.invalidFeed.localizedDescription
        }
        return String(localized: "Something went wrong. Try again.", bundle: .module)
    }

    public static func message(for urlError: URLError) -> String {
        switch urlError.code {
        case .notConnectedToInternet, .networkConnectionLost, .internationalRoamingOff:
            return String(localized: "You’re not connected to the internet.", bundle: .module)
        case .dataNotAllowed:
            // Connected, but not allowed to use it: a different thing to put right.
            return String(localized: "Cellular data is off for \(EngineHost.name).", bundle: .module)
        case .cannotFindHost, .dnsLookupFailed:
            // Said of a show's refresh and a download too, where there is no URL to check.
            return String(localized: "Couldn’t find that server.", bundle: .module)
        case .badURL, .unsupportedURL:
            return String(localized: "That isn’t a web address \(EngineHost.name) can open.", bundle: .module)
        case .timedOut:
            return String(localized: "The server took too long to respond. Try again.", bundle: .module)
        case .fileDoesNotExist, .badServerResponse, .resourceUnavailable:
            return String(localized: "The server returned an error. Try again later.", bundle: .module)
        default:
            return String(localized: "Couldn’t reach the server. Check your connection, then try again.", bundle: .module)
        }
    }

    /// The network error behind `error`, which Foundation and AVFoundation often wrap.
    private static func urlError(in error: Error) -> URLError? {
        if let urlError = error as? URLError {
            return urlError
        }
        var current: NSError? = error as NSError
        var depth = 0
        while let candidate = current, depth < 6 {
            if candidate.domain == NSURLErrorDomain {
                #if canImport(Darwin)
                return URLError(URLError.Code(rawValue: candidate.code))
                #else
                return URLError.Code(rawValue: candidate.code).map { URLError($0) }
                #endif
            }
            current = candidate.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return nil
    }
}

/// A feed an import or refresh couldn't bring in, named so someone can find it again.
public struct FailedFeed: Sendable, Equatable {
    public let url: String
    /// The OPML outline's or the show's title, when there is one.
    public let title: String?
    public let reason: String

    public var displayName: String { title ?? url }

    /// The feeds by name with the reason, under `heading` if there is one. Capped so an alert
    /// stays readable.
    public static func summary(_ failed: [FailedFeed], heading: String? = nil) -> String {
        // "Name: reason", one a line: VoiceOver read a bullet and a dash aloud as words.
        let shown = failed.prefix(5).map {
            String(localized: "\($0.displayName): \($0.reason)", bundle: .module, comment: "One feed that failed: its name, then why.")
                .inInterfaceDirection
        }
        var lines = (heading.map { [$0] } ?? []) + shown
        if failed.count > shown.count {
            lines.append(String(localized: "and \(failed.count - shown.count) more.", bundle: .module))
        }
        return lines.joined(separator: "\n")
    }

    /// What went wrong, where it is known: for a caller that sorts failures by kind (the
    /// command-line tool's codes), as the reason is words for a person.
    public let cause: (any Error)?

    public init(url: String, title: String?, reason: String, cause: (any Error)? = nil) {
        self.url = url
        self.title = title
        self.reason = reason
        self.cause = cause
    }

    /// The same feed, failed for the same words; the cause isn't compared.
    public static func == (lhs: FailedFeed, rhs: FailedFeed) -> Bool {
        lhs.url == rhs.url && lhs.title == rhs.title && lhs.reason == rhs.reason
    }
}

public struct OPMLImportResult: Sendable {
    public typealias FailedFeed = DeepCutKit.FailedFeed

    /// Feeds saved, whether new or already here.
    public let importedCount: Int
    public let failedFeeds: [FailedFeed]
    /// Of the saved feeds, those the library already had.
    public var alreadyPresentCount = 0

    /// Shows the library didn't have before.
    var addedCount: Int { importedCount - alreadyPresentCount }

    var failedFeedCount: Int { failedFeeds.count }

    public init(importedCount: Int, failedFeeds: [FailedFeed], alreadyPresentCount: Int = 0) {
        self.importedCount = importedCount
        self.failedFeeds = failedFeeds
        self.alreadyPresentCount = alreadyPresentCount
    }
}

/// What a library-wide refresh did.
public struct LibraryRefreshResult: Sendable, Equatable {
    /// Feeds that changed and were written.
    public var updatedCount = 0
    /// Feeds the server said, or whose bytes showed, hadn't changed: nothing was parsed or written.
    public var unchangedCount = 0
    public var failedFeeds: [FailedFeed] = []

    public init(updatedCount: Int = 0, unchangedCount: Int = 0, failedFeeds: [FailedFeed] = []) {
        self.updatedCount = updatedCount
        self.unchangedCount = unchangedCount
        self.failedFeeds = failedFeeds
    }
}

/// What a host calls to work with the library: following and importing shows, refreshing
/// feeds, reading episodes, search, lists, backups and OPML. It fetches and parses feeds and
/// writes through its ``PodcastDatabase`` (`database`, which a host may also read from
/// directly); it holds no interface state.
///
/// An actor: call it with `await`. Make one with `PodcastRepository(database:)` and keep it for
/// the life of the library. The calls to start with are ``importShow(from:carrying:followingSync:)``
/// to follow, ``refreshAllShows(inBackground:)`` and ``refreshShow(showID:)`` to fetch new
/// episodes, and ``loadEpisodes(_:)`` with an ``EpisodeQuerySpec`` to read them. Episode
/// downloads go through ``EpisodeDownloadManager``, which asks the repository to save the
/// file and record it. Changes are announced as the typed messages in `LibraryMessages.swift`,
/// posted on the main actor. It never plays audio and never talks to a server except the feeds,
/// transcripts, chapters and directories the reader's actions name.
public actor PodcastRepository {
    public nonisolated let database: PodcastDatabase
    private var searchIndexTask: Task<Void, Never>?
    /// Asked for while a pass was finishing: it goes round again rather than miss what just landed.
    private var searchIndexNeedsAnotherPass = false
    /// The library-wide refresh running now, which a second caller joins rather than fetching
    /// every feed again.
    private var libraryRefresh: Task<LibraryRefreshResult, Error>?
    /// Moves turned down this run (the new feed didn't load, or wasn't the same show), by show
    /// and new address, so a refresh doesn't fetch the new feed again each time.
    private var refusedFeedMoves: Set<String> = []
    /// How many asks for a refresh joined one under way, for a test to wait on.
    private(set) var libraryRefreshJoins = 0

    /// Where a feed's bytes come from. The default fetches and parses over the
    /// network; tests substitute one so the feed paths — which otherwise reach
    /// `URLSession.shared` and are therefore untestable — can be exercised.
    ///
    /// `nonisolated let` so the task groups below can capture it directly: they
    /// run their work off the actor, which is the whole point of them.
    public typealias FeedLoader = @Sendable (URL, URLRequest.CachePolicy) async throws -> ParsedFeed

    public nonisolated let loadFeed: FeedLoader

    /// Feeds of shows that aren't followed, as last parsed, newest first (`previewFeed`).
    private var previewFeeds: [(key: String, feed: ParsedFeed)] = []
    private static let previewFeedsKept = 3
    /// What the kept feeds may hold between them, in bytes of text, beside the one in use: a
    /// feed may be 64 MB raw, and three held parsed could get the app stopped on a small phone.
    static let previewFeedBudget = 16 * 1024 * 1024

    /// The feeds to keep, newest first: at most `kept`, the newest always, then older ones
    /// while the text they hold together stays within `budget`.
    static func trimmedPreviews(
        _ feeds: [(key: String, feed: ParsedFeed)],
        kept: Int = previewFeedsKept,
        budget: Int = previewFeedBudget
    ) -> [(key: String, feed: ParsedFeed)] {
        var result: [(key: String, feed: ParsedFeed)] = []
        var total = 0
        for entry in feeds.prefix(kept) {
            total += entry.feed.estimatedTextSize
            if !result.isEmpty, total > budget { break }
            result.append(entry)
        }
        return result
    }
    /// A feed being fetched for a preview, by key, so the callers that ask for it at once share
    /// the one fetch.
    private var previewFeedFetches: [String: Task<ParsedFeed, Error>] = [:]

    static let networkFeedLoader: FeedLoader = { url, cachePolicy in
        try await parseFeed(at: url, cachePolicy: cachePolicy)
    }

    /// A fetch that keeps what it saw (`FeedFreshness`): a refresh passes what the last fetch saw,
    /// so an unchanged feed isn't parsed; following and importing pass nil and get the feed,
    /// with what to send on its first refresh. Substituted in tests like `FeedLoader`.
    public typealias FeedFetcher = @Sendable (URL, FeedFreshness?, URLRequest.CachePolicy) async throws -> FeedFetchOutcome

    nonisolated let fetchFeed: FeedFetcher

    static let networkFeedFetcher: FeedFetcher = { url, previous, cachePolicy in
        try await fetchFeedIfChanged(at: url, since: previous, cachePolicy: cachePolicy)
    }

    /// A repository over `database`. `feedLoader` and `feedFetcher` replace how feeds are
    /// fetched, for a host or test that supplies feeds itself; by default they are fetched and
    /// parsed over the network. With a `feedLoader` and no `feedFetcher`, every feed counts as
    /// changed at each refresh.
    public init(
        database: PodcastDatabase,
        feedLoader: FeedLoader? = nil,
        feedFetcher: FeedFetcher? = nil
    ) {
        self.database = database
        self.loadFeed = feedLoader ?? Self.networkFeedLoader
        if let feedFetcher {
            self.fetchFeed = feedFetcher
        } else if let feedLoader {
            self.fetchFeed = { url, _, cachePolicy in
                .changed(try await feedLoader(url, cachePolicy), nil)
            }
        } else {
            self.fetchFeed = Self.networkFeedFetcher
        }
    }

    /// The whole feed, as following and importing need it, with what the response said about
    /// its version so the show's first refresh can already be conditional. From the cache when
    /// there is one: a follow straight after a preview reuses the preview's download.
    nonisolated static func fetchWholeFeed(
        at url: URL,
        using fetchFeed: FeedFetcher
    ) async throws -> (feed: ParsedFeed, freshness: FeedFreshness?) {
        switch try await fetchFeed(url, nil, .returnCacheDataElseLoad) {
        case let .changed(feed, freshness):
            return (feed, freshness)
        case .unchanged:
            // Only an answer to validators, and none were sent.
            throw PodcastRepositoryError.feedLoadFailed
        }
    }

    public func loadShows() async throws -> [PodcastShow] {
        try await database.loadShows()
    }

    /// Lightweight loader used by the per-list filter selector, where the
    /// dropdown does not need episode counts.
    public func loadShowsForSelector() async throws -> [PodcastShow] {
        try await database.loadShowsForSelector()
    }

    public func checkpoint() async {
        await database.checkpoint()
    }

    public func loadShow(showID: Int64) async throws -> PodcastShow? {
        try await database.loadShow(id: showID)
    }

    /// Which of these episode ids still have a row.
    public func existingEpisodeIDs(_ ids: [Int64]) async throws -> Set<Int64> {
        Set(try await database.loadEpisodes(ids: ids).map(\.id))
    }

    /// Whether the show's row is followed: an unfollowed show keeps a row while anything of it is kept.
    public func isFollowed(showID: Int64) async throws -> Bool {
        try await database.isFollowed(showID: showID)
    }

    /// How the show's feed numbers its episodes: its seasons, and whether Episode Order means anything.
    public func showNumbering(showID: Int64, showHidden: Bool = false) async -> ShowNumbering {
        (try? await database.showNumbering(showID: showID, showHidden: showHidden)) ?? .none
    }

    /// The seasons of several shows together, for a list limited to them.
    public func seasons(showIDs: Set<Int64>) async -> [ShowSeason] {
        (try? await database.seasons(showIDs: showIDs)) ?? []
    }

    /// The followed show with this feed, under any spelling of its URL; nil when it isn't in
    /// the library.
    public func loadShow(feedURL: String) async throws -> PodcastShow? {
        guard let showID = try await database.showID(feedURL: feedURL) else { return nil }
        return try await database.loadShow(id: showID)
    }

    public func shareURL(forShowID showID: Int64) async throws -> URL? {
        try await database.shareURL(forShowID: showID)
    }

    public func shareURL(forEpisodeID episodeID: Int64) async throws -> URL? {
        try await database.shareURL(forEpisodeID: episodeID)
    }

    /// Brings the full-text search index up to date in the background: at launch (the first after
    /// the index arrived builds it for the whole library), and after anything that brings in whole
    /// back catalogues. In chunks, each chunk's notes formatted off the database actor, so list
    /// reads keep flowing while it runs. A no-op when there's nothing to index.
    public func buildSearchIndex() {
        guard searchIndexTask == nil else {
            searchIndexNeedsAnotherPass = true
            return
        }
        let database = self.database
        searchIndexTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                let sources: [PodcastDatabase.SearchIndexSource]
                do {
                    sources = try await database.episodesNeedingSearchIndex(limit: 250)
                } catch {
                    IndexingLog.log.error(
                        "Search index read failed: \(error.localizedDescription, privacy: .public)"
                    )
                    break
                }
                guard !sources.isEmpty else {
                    if await self?.takeSearchIndexRerun() == true { continue }
                    break
                }
                let entries = await Task.detached(priority: .utility) {
                    sources.map(PodcastDatabase.SearchIndexEntry.init)
                }.value
                do {
                    try await database.writeSearchIndex(entries)
                } catch {
                    IndexingLog.log.error(
                        "Search index write failed: \(error.localizedDescription, privacy: .public)"
                    )
                    break
                }
            }
            await self?.searchIndexDidFinish()
        }
    }

    private func searchIndexDidFinish() {
        searchIndexTask = nil
        // A pass asked for after the loop's last look and before this ran (the two are separate
        // hops onto the actor) would otherwise be lost, and its episodes wait for the next call.
        if searchIndexNeedsAnotherPass {
            searchIndexNeedsAnotherPass = false
            buildSearchIndex()
        }
    }

    private func takeSearchIndexRerun() -> Bool {
        defer { searchIndexNeedsAnotherPass = false }
        return searchIndexNeedsAnotherPass
    }

    /// Follows to the feed at `feedURLString` (a bare host or a `feed:` address is fixed up):
    /// fetches it, saves the show and its episodes, and returns the show. Following again to a
    /// feed already here refreshes it. Throws if the address or the feed is unusable.
    /// `carrying` says what a list that took what was kept of the show, before it was
    /// followed, takes now (``listsTakingUnfollowedShow(feedURL:)``): only those episodes
    /// unless the reader chose the whole show.
    /// `followingSync`: another device followed; no list field is written for it.
    public func importShow(from feedURLString: String, carrying: UnfollowedPickCarry = .keptEpisodes, followingSync: Bool = false) async throws -> PodcastShow {
        guard let url = FeedIdentity.url(fromTyped: feedURLString) else {
            throw PodcastRepositoryError.invalidURL
        }

        let fetched = try await Self.fetchWholeFeed(at: url, using: fetchFeed)
        // The same show under another address is followed once. Not when following another
        // device's follow: its address is the record's, and it would never come.
        if !followingSync,
           let same = try await database.followedShow(
               sameAs: url.absoluteString, podcastGUID: fetched.feed.podcastGUID, title: fetched.feed.title
           ) {
            throw PodcastRepositoryError.alreadyFollowing(title: same.title)
        }
        let keptBefore = try await database.keptEpisodeGUIDs(feedURL: url.absoluteString)
        let showID = try await database.upsertFeed(
            feedURL: url.absoluteString,
            feed: fetched.feed,
            freshness: fetched.freshness
        )
        buildSearchIndex()

        // What was kept of the show before (its episodes' rows, with their places, saved,
        // bookmarks, downloads and list membership) is the same rows, now a followed show's.
        // What is left is what its lists take of it, and the sessions kept from an earlier
        // follow. The follow stands if this fails, so it's logged rather than thrown.
        do {
            try await database.settleListsAfterFollow(
                feedURL: url.absoluteString, carrying: carrying, carryingPick: !followingSync, kept: keptBefore
            )
            try? await database.adoptKeptListeningSessions(feedURL: url.absoluteString)
        } catch {
            IndexingLog.log.error("Couldn’t settle the lists of a new follow: \(error.localizedDescription, privacy: .public)")
        }
        NotificationCenter.default.announce(EpisodeLibraryDidChange(), ShowFollowed(feedURL: url.absoluteString))
        await logActivity(.followed, showID: showID)

        guard let show = try await database.loadShow(id: showID) else {
            throw PodcastRepositoryError.showNotFound
        }

        return show
    }

    /// Fetches and parses a feed *without* persisting it, so the directory search can
    /// show a show's episode list before the user commits to following. Nothing here
    /// touches the database — an abandoned preview leaves no trace in the library.
    ///
    /// The last few are kept parsed, in memory only: a show's page, each of its episodes' pages
    /// and the player's chapters all ask for the same feed, and a long one is slow to parse.
    /// `refreshing` goes to the network for it again.
    public func previewFeed(from feedURLString: String, refreshing: Bool = false) async throws -> ParsedFeed {
        // Read the way following reads it, so a directory's `file:` or `data:` address is
        // turned away here too rather than reaching URLSession.
        guard let url = FeedIdentity.url(fromTyped: feedURLString) else {
            throw PodcastRepositoryError.invalidURL
        }

        let key = FeedIdentity.key(for: url.absoluteString)
        if !refreshing, let kept = previewFeeds.first(where: { $0.key == key }) {
            return kept.feed
        }

        let fetch: Task<ParsedFeed, Error>
        if !refreshing, let running = previewFeedFetches[key] {
            fetch = running
        } else {
            fetch = Task { try await loadFeed(url, refreshing ? .reloadIgnoringLocalCacheData : .returnCacheDataElseLoad) }
            previewFeedFetches[key] = fetch
        }
        let feed: ParsedFeed
        do {
            feed = try await fetch.value
        } catch {
            if previewFeedFetches[key] == fetch { previewFeedFetches[key] = nil }
            throw error
        }
        if previewFeedFetches[key] == fetch { previewFeedFetches[key] = nil }
        previewFeeds.removeAll { $0.key == key }
        previewFeeds.insert((key, feed), at: 0)
        previewFeeds = Self.trimmedPreviews(previewFeeds)
        return feed
    }

    /// One episode of a show that isn't followed, as its feed has it: its notes, web page,
    /// chapters and transcript links, none of which an audition's record keeps. Nil when the
    /// feed no longer lists it.
    public func previewEpisode(feedURL: String, guid: String) async throws -> ParsedEpisode? {
        try await previewFeed(from: feedURL).episodes.first { $0.guid == guid }
    }

    public func followedFeedURLs() async throws -> Set<String> {
        try await database.followedFeedURLs()
    }

    /// Each followed show's addresses, guid, title and author: what a directory's answer is
    /// read against so a followed show is listed once and never offered again.
    public func followedShowIdentities() async throws -> [FollowedShowIdentity] {
        try await database.followedShowIdentities()
    }

    /// The row of an episode drawn from a feed, made if it has none (`PodcastDatabase
    /// .keepEpisode`): what keeping anything of it starts with. An episode that has a row is
    /// handed back as it is read now.
    @discardableResult
    public func keepEpisode(_ episode: PodcastEpisode) async throws -> PodcastEpisode {
        guard episode.isPreview else { return try await database.keepEpisode(episode) }
        var kept = try await database.keepEpisode(episode)
        // What the feed says of it that the episode in hand doesn't carry (its page, chapters
        // and transcript links), where the feed is to hand: nothing is fetched for it.
        if let feedURL = episode.previewFeedURL {
            let key = FeedIdentity.key(for: feedURL)
            if let parsed = previewFeeds.first(where: { $0.key == key })?.feed.episodes.first(where: { $0.guid == episode.guid }) {
                try? await database.fillKeptEpisode(episodeID: kept.id, from: parsed)
                kept = try await database.loadEpisode(episodeID: kept.id) ?? kept
            }
        }
        NotificationCenter.default.announce(EpisodeKept(drawnID: episode.id, episode: kept))
        return kept
    }

    /// The rows of a feed's episodes this library has, by GUID.
    public func keptEpisodes(feedURL: String) async throws -> [String: PodcastEpisode] {
        try await database.keptEpisodes(feedURL: feedURL)
    }

    /// Saved an episode of a show that isn't followed, or takes the saved mark off.
    public func setPreviewSaved(feedURL: String, episode: PodcastEpisode, isSaved: Bool) async throws {
        try await database.setPreviewSaved(feedURL: feedURL, episode: episode, isSaved: isSaved)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Forgets an auditioned episode: its place and its saved mark.
    public func removePreview(feedURL: String, episodeGUID: String) async throws {
        try await database.removePreview(feedURL: feedURL, episodeGUID: episodeGUID)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    public func previewListeningCount() async -> Int {
        (try? await database.previewListeningCount()) ?? 0
    }

    public func clearPreviewListening() async throws {
        try await database.clearPreviewListening()
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Resolves a feed-level (URL, GUID) pair to the stored episode. Used to hand the player
    /// from a preview episode to the real one the instant its show is followed.
    public func loadEpisode(feedURL: String, episodeGUID: String) async throws -> PodcastEpisode? {
        guard let episodeID = try await database.episodeID(feedURL: feedURL, episodeGUID: episodeGUID) else {
            return nil
        }
        return try await database.loadEpisode(episodeID: episodeID)
    }

    /// Fetches one show's feed again and saves what changed. An unchanged feed is not parsed.
    /// A failure is logged to the activity log and thrown.
    public func refreshShow(showID: Int64) async throws {
        guard let feedURL = try await database.feedURL(forShowID: showID),
              let url = URL(string: (try? await database.movedFeedURLs())?[showID] ?? feedURL) else {
            throw PodcastRepositoryError.showNotFound
        }

        do {
            let previous = try await database.feedFreshness(showID: showID)
            let outcome = try await fetchFeed(url, previous, .reloadIgnoringLocalCacheData)
            // Read before this reply is written: a reply can't speak for the show's guid itself.
            let knownGUID = (try? await database.podcastGUID(showID: showID)) ?? nil
            let applied = try await apply(outcome, feedURL: feedURL, showID: showID)
            let moved = await followFeedMove(showID: showID, feedURL: feedURL, fetchedFrom: url, outcome: outcome, knownGUID: knownGUID)
            guard applied || moved else {
                return
            }
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                await logActivity(.feedFailed(reason: Self.feedFailureReason(error)), showID: showID)
                await noteFeedFailure(error, showID: showID)
            }
            throw error
        }
        buildSearchIndex()
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Refreshes these shows one after another, reporting each to the ring in pull to refresh's
    /// place: a show's page, or a list limited to a few shows. Stops at the first that fails.
    public func refreshShows(showIDs: [Int64]) async throws {
        let byID = Dictionary((try await database.loadShows()).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let progress = await FeedRefreshProgress.shared.begin(showIDs.compactMap { byID[$0].map(FeedRefreshProgress.Show.init) })
        do {
            for showID in showIDs {
                try await refreshShow(showID: showID)
                await FeedRefreshProgress.shared.finish(showID, in: progress)
            }
        } catch {
            await FeedRefreshProgress.shared.end(progress)
            throw error
        }
        await FeedRefreshProgress.shared.end(progress)
    }

    /// Writes a refresh's fetch: the feed when it changed, otherwise just the freshness to send
    /// next time. Returns whether a changed feed was written — not when the show was
    /// unfollowed while its feed downloaded.
    private func apply(_ outcome: FeedFetchOutcome, feedURL: String, showID: Int64) async throws -> Bool {
        // The feed answered: whatever it had been failing with is over.
        try? await database.clearFeedFailure(showID: showID)
        switch outcome {
        case let .unchanged(freshness):
            try await database.saveFeedFreshness(freshness, showID: showID)
            try? await database.noteFeedRefreshed(showID: showID)
            return false
        case let .changed(feed, freshness):
            return try await database.refreshFeed(
                showID: showID,
                feedURL: feedURL,
                feed: feed,
                freshness: freshness
            )
        }
    }

    /// Follows a show's feed to where it says it has moved (`<itunes:new-feed-url>`), read from
    /// what was just fetched, or as last stored where the feed was unchanged. The new feed is
    /// fetched and taken only if it is the same show (``isSameShow(_:podcastGUID:title:)``, by
    /// the guid the show had before this reply, `knownGUID`), is not a step from https down to
    /// http, and does not lead back (``FeedMove``). Then the show is fetched from there from now
    /// on (`moved_to_url`), what it holds is written, and Activity says so. The show's identity
    /// (`feed_url`, every sync record's name) stays as it is, so nothing synced moves: each
    /// device follows the move from the old feed while it still says so. Whether it wrote the
    /// new feed.
    private func followFeedMove(
        showID: Int64, feedURL: String, fetchedFrom: URL, outcome: FeedFetchOutcome, knownGUID: String?
    ) async -> Bool {
        let said: String?
        let guid: String?
        let title: String?
        switch outcome {
        case let .changed(feed, _):
            (said, guid, title) = (feed.newFeedURL, knownGUID ?? feed.podcastGUID, feed.title)
        case .unchanged:
            said = (try? await database.showFeedExtras(showID: showID))?.newFeedURL
            guid = knownGUID
            title = (try? await database.loadShow(id: showID))??.title
        }
        guard let said, let newURL = FeedIdentity.url(fromTyped: said),
              FeedIdentity.key(for: newURL.absoluteString) != FeedIdentity.key(for: fetchedFrom.absoluteString)
        else { return false }
        let refusal = "\(showID) \(FeedIdentity.key(for: newURL.absoluteString))"
        guard !refusedFeedMoves.contains(refusal) else { return false }
        do {
            var target = newURL
            var passed: Set<String> = [FeedIdentity.key(for: fetchedFrom.absoluteString)]
            var hops = 0
            while true {
                guard FeedMove.allows(from: fetchedFrom, to: target),
                      passed.insert(FeedIdentity.key(for: target.absoluteString)).inserted
                else {
                    refusedFeedMoves.insert(refusal)
                    return false
                }
                let fetched = try await Self.fetchWholeFeed(at: target, using: fetchFeed)
                guard Self.isSameShow(fetched.feed, podcastGUID: guid, title: title) else {
                    refusedFeedMoves.insert(refusal)
                    return false
                }
                // The new feed says it moved on: the move is taken to where the chain ends, or
                // not at all where it comes round again.
                if let onward = fetched.feed.newFeedURL.flatMap(FeedIdentity.url(fromTyped:)),
                   FeedIdentity.key(for: onward.absoluteString) != FeedIdentity.key(for: target.absoluteString) {
                    hops += 1
                    guard hops <= FeedMove.mostHops else {
                        refusedFeedMoves.insert(refusal)
                        return false
                    }
                    target = onward
                    continue
                }
                try await database.setMovedFeedURL(showID: showID, to: target.absoluteString)
                _ = try await apply(.changed(fetched.feed, fetched.freshness), feedURL: feedURL, showID: showID)
                await logActivity(.feedMoved(from: fetchedFrom.absoluteString, to: target.absoluteString), showID: showID)
                return true
            }
        } catch {
            refusedFeedMoves.insert(refusal)
            return false
        }
    }

    /// What a feed's move must keep to.
    enum FeedMove {
        /// A feed that moved may itself have moved on: this many times at most.
        static let mostHops = 3

        /// Not from https down to http: a show fetched safely isn't handed to an address anyone
        /// on the path could answer for.
        static func allows(from old: URL, to new: URL) -> Bool {
            !(old.scheme?.lowercased() == "https" && new.scheme?.lowercased() != "https")
        }
    }

    /// Whether `feed` is the show known by `podcastGUID` and `title`. A show with a guid is the
    /// same only as a feed carrying that guid: one that leaves it out is not, whatever its
    /// title, which anyone can copy. A show with no guid goes by its title, letters' case and
    /// the spaces round it aside.
    nonisolated static func isSameShow(_ feed: ParsedFeed, podcastGUID: String?, title: String?) -> Bool {
        func folded(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        if let ours = folded(podcastGUID) {
            return folded(feed.podcastGUID) == ours
        }
        guard let theirs = folded(feed.title), let ours = folded(title) else { return false }
        return theirs == ours
    }

    /// Where a show's feed moved to, once that was taken: the address it is fetched from now.
    /// Nil for a show fetched from its own address.
    public func movedFeedURL(showID: Int64) async -> String? {
        (try? await database.movedFeedURLs())?[showID]
    }

    /// How many feeds a library-wide refresh or an OPML import downloads and
    /// parses at once. Enough to keep the network busy, few enough that peak
    /// memory is set by this number rather than by how many shows the user
    /// follows (or how many an OPML file names).
    static let feedRefreshConcurrency = 4

    /// How many feeds in a row, from the start of a refresh, must fail to reach their servers
    /// before the refresh takes it as no connection and stops.
    static let offlineAfterFailures = 8
    /// How often a refresh shows what's landed so far.
    static let refreshAnnounceInterval: Duration = .seconds(3)
    public nonisolated static var offlineReason: String {
        String(localized: "Couldn’t reach the internet", bundle: .module, comment: "Why a refresh stopped: the first several feeds couldn’t be reached.")
    }

    /// A failure to reach the server at all, as opposed to an answer that was wrong.
    nonisolated static func isNetworkFailure(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .timedOut, .cannotConnectToHost, .notConnectedToInternet, .networkConnectionLost,
             .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed:
            return true
        default:
            return false
        }
    }

    /// Refreshes every show, or joins the refresh already doing so: the launch refresh, pull to
    /// refresh and a list's refresh can all ask at once, and each used to fetch every feed again.
    /// The refresh carries on if the caller that started it goes away; what it fetched is saved.
    /// `inBackground` only words the activity log's entry, and only for the caller that starts it.
    @discardableResult
    public func refreshAllShows(inBackground: Bool = false) async throws -> LibraryRefreshResult {
        if let libraryRefresh {
            libraryRefreshJoins += 1
            return try await libraryRefresh.value
        }
        let refresh = Task { try await self.refreshEveryShow(inBackground: inBackground) }
        libraryRefresh = refresh
        defer { libraryRefresh = nil }
        let result = try await refresh.value
        if result.updatedCount + result.unchangedCount > 0 {
            EngineHost.defaults.set(Date.now, forKey: Self.lastCheckedDefaultsKey)
        }
        return result
    }

    /// When a library refresh last reached a feed.
    static let lastCheckedDefaultsKey = "library.lastCheckedAt"
    public static var lastCheckedAt: Date? {
        EngineHost.defaults.object(forKey: lastCheckedDefaultsKey) as? Date
    }

    /// Stops the library-wide refresh, if one is running: background refresh calls this when its
    /// time is up. Feeds already saved stay saved; the rest wait for the next refresh, and the
    /// refresh returns what it got through without counting them as failures.
    public func stopLibraryRefresh() {
        libraryRefresh?.cancel()
    }

    private func refreshEveryShow(inBackground: Bool) async throws -> LibraryRefreshResult {
        let shows = try await database.loadShows()
        let newestEpisodeBefore = (try? await database.latestEpisodeRowID()) ?? 0
        let freshnessByShowID = try await database.feedFreshnessByShowID()
        let movedByShowID = (try? await database.movedFeedURLs()) ?? [:]

        // Fan out the network work, fold the upserts back into the database actor
        // sequentially. The previous shape relied on actor reentrancy to interleave
        // fetches; this version makes the parallelism explicit.
        //
        // Bounded, and each feed is folded in as it lands rather than after the
        // last one, because a parsed feed is finished with the instant its upsert
        // returns. Real feeds are big: 17.6MB and 835 episodes for one
        // show, 2,910 episodes for another. Parsing a whole
        // library at once and holding every result until the last one landed
        // made peak memory a function of how many shows the user follows —
        // measured at 103MB for 10 feeds, 234MB for 40, 298MB for 61. With the
        // window it is a function of the window instead: 74MB, 173MB, 198MB for
        // the same three, and no slower (the growth that is left is the malloc
        // high-water mark across the run, not feeds held side by side).
        //
        // The window is deliberately not 1. Peak would be lower still, but these
        // numbers come from parsing local files, where nothing waits on the
        // network; in the app the download is the long pole, and serialising it
        // would cost real seconds to save memory nothing is short of.
        //
        // Each fetch is conditional (`fetchFeedIfChanged`), so a feed that hasn't
        // changed since the last refresh costs a 304 and nothing else: no parse,
        // no upsert.
        let targets: [(show: PodcastShow, url: URL, previous: FeedFreshness?)] = shows.compactMap { show in
            // Fetched from where its feed moved, once that was taken.
            guard let url = URL(string: movedByShowID[show.id] ?? show.feedURL) else {
                return nil
            }
            return (show, url, freshnessByShowID[show.id])
        }

        var result = LibraryRefreshResult()
        // The ring in pull to refresh's place moves on as each feed is in.
        let progress = await FeedRefreshProgress.shared.begin(targets.map { FeedRefreshProgress.Show($0.show) })
        // What's landed is shown every few seconds, not only after the slowest feed.
        var lastAnnounced = ContinuousClock.now
        var hasUnannouncedChanges = false
        // The first feeds' outcomes, while every one failed to reach its server.
        var leadingNetworkFailures = 0
        var isOffline = false

        await withTaskGroup(of: (PodcastShow, Result<FeedFetchOutcome, Error>).self) { group in
            var nextTarget = 0

            func addNextTask() {
                guard nextTarget < targets.count else {
                    return
                }
                let target = targets[nextTarget]
                nextTarget += 1
                group.addTask { [fetchFeed] in
                    do {
                        return (target.show, .success(try await fetchFeed(target.url, target.previous, .reloadIgnoringLocalCacheData)))
                    } catch {
                        return (target.show, .failure(error))
                    }
                }
            }

            for _ in 0 ..< min(Self.feedRefreshConcurrency, targets.count) {
                addNextTask()
            }

            while let (show, fetched) = await group.next() {
                let fetchedFrom = URL(string: movedByShowID[show.id] ?? show.feedURL)
                // Stopped (`stopLibraryRefresh`): the fetches still out end cancelled, which says
                // nothing about the feeds, so they aren't recorded.
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if case let .failure(error) = fetched, Self.isNetworkFailure(error) {
                    leadingNetworkFailures += 1
                } else {
                    leadingNetworkFailures = -.max
                }
                // Nothing reached among the first several: the connection, not the feeds. Stops
                // rather than wait out every feed in turn (95 shows on Wi-Fi with no internet
                // behind it was most of half an hour).
                if leadingNetworkFailures >= Self.offlineAfterFailures, targets.count > Self.offlineAfterFailures {
                    isOffline = true
                    group.cancelAll()
                    break
                }

                // Start the next download before waiting on the database, so the
                // window stays full across the upsert.
                addNextTask()

                switch fetched {
                case let .success(outcome):
                    do {
                        let knownGUID = (try? await database.podcastGUID(showID: show.id)) ?? nil
                        let applied = try await apply(outcome, feedURL: show.feedURL, showID: show.id)
                        let moved = if let fetchedFrom {
                            await followFeedMove(
                                showID: show.id, feedURL: show.feedURL, fetchedFrom: fetchedFrom, outcome: outcome, knownGUID: knownGUID
                            )
                        } else { false }
                        if applied || moved {
                            result.updatedCount += 1
                            hasUnannouncedChanges = true
                        } else {
                            result.unchangedCount += 1
                        }
                    } catch {
                        result.failedFeeds.append(FailedFeed(
                            url: show.feedURL, title: show.title,
                            reason: String(localized: "Couldn’t be saved", bundle: .module), cause: error
                        ))
                    }
                case let .failure(error):
                    result.failedFeeds.append(
                        FailedFeed(url: show.feedURL, title: show.title, reason: Self.feedFailureReason(error), cause: error)
                    )
                    await noteFeedFailure(error, showID: show.id)
                }
                await FeedRefreshProgress.shared.finish(show.id, in: progress)

                if hasUnannouncedChanges, ContinuousClock.now - lastAnnounced >= Self.refreshAnnounceInterval {
                    hasUnannouncedChanges = false
                    lastAnnounced = .now
                    buildSearchIndex()
                    NotificationCenter.default.announce(EpisodeLibraryDidChange())
                }
            }
        }
        await FeedRefreshProgress.shared.end(progress)

        if isOffline {
            // One reason for every show, which the alert says in one line.
            result.failedFeeds = targets.map {
                FailedFeed(url: $0.show.feedURL, title: $0.show.title, reason: Self.offlineReason, cause: URLError(.notConnectedToInternet))
            }
            await logActivity(.refreshOffline(inBackground: inBackground))
            return result
        }

        if result.updatedCount > 0 {
            buildSearchIndex()
            NotificationCenter.default.announce(EpisodeLibraryDidChange())
        }
        await logRefresh(result, shows: shows, newestEpisodeBefore: newestEpisodeBefore, inBackground: inBackground)
        return result
    }

    /// One entry for the refresh, and one for each feed that failed, with its reason.
    private func logRefresh(
        _ result: LibraryRefreshResult,
        shows: [PodcastShow],
        newestEpisodeBefore: Int64,
        inBackground: Bool
    ) async {
        let checked = result.updatedCount + result.unchangedCount
        guard checked + result.failedFeeds.count > 0 else { return }
        let showIDByFeedURL = Dictionary(shows.map { ($0.feedURL, $0.id) }, uniquingKeysWith: { first, _ in first })
        for failed in result.failedFeeds {
            await logActivity(
                .feedFailed(reason: failed.reason),
                showID: showIDByFeedURL[failed.url],
                subject: failed.title
            )
        }
        let newEpisodes = result.updatedCount > 0
            ? ((try? await database.episodeCount(afterRowID: newestEpisodeBefore)) ?? 0)
            : 0
        await logActivity(.refreshed(
            checked: checked,
            newEpisodes: newEpisodes,
            failed: result.failedFeeds.count,
            inBackground: inBackground
        ))
    }

    /// Marks the show's feed as failing, unless the failure is the connection's rather than
    /// the feed's: offline, every show fails, and none of them is broken.
    private func noteFeedFailure(_ error: Error, showID: Int64) async {
        guard !Self.isNetworkFailure(error) else { return }
        try? await database.noteFeedFailure(showID: showID)
    }

    /// Since when the show's feed has been failing to refresh; nil while it's fine.
    public func feedFailedSince(showID: Int64) async -> Date? {
        (try? await database.feedFailedSince(showID: showID)) ?? nil
    }

    // MARK: - Activity log

    /// Notes something for Settings → Activity. The log is a record of the work, never part of
    /// it: a failure to write it is logged and goes no further.
    public func logActivity(
        _ event: ActivityEvent,
        showID: Int64? = nil,
        episodeID: Int64? = nil,
        subject: String? = nil
    ) async {
        if let spoken = event.announcement(subject: subject) {
            await SpokenOutcome.say(spoken)
        }
        do {
            try await database.recordActivity(event, showID: showID, episodeID: episodeID, subject: subject)
        } catch {
            IndexingLog.log.error("Couldn’t write the activity log: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func loadActivity() async throws -> [ActivityEntry] {
        try await database.loadActivity()
    }

    public func clearActivity() async throws {
        try await database.clearActivity()
    }

    /// At launch: lists once filtered to Up Next or in its order (`PodcastDatabase.retireUpNextLists`).
    public func retireUpNextLists() async {
        _ = try? await database.retireUpNextLists()
    }


    public func pruneActivity() async {
        try? await database.pruneActivity()
    }

    /// Clears what a killed or hung run left in the temporary directory: clip work folders and
    /// sources, a shared clip's audio, a fetch's partial file, sync's upload files, and an
    /// exported backup or OPML file, which holds private feeds' addresses. Only the app's own, by
    /// name, and only ones a day old, so nothing in use (a share sheet still reading a clip) is
    /// touched. A clip's work folder is read by nothing once its export ends, so one from before
    /// `runStarted` (an export a cancel, a kill or a hang left) goes whatever its age.
    public nonisolated static func sweepStaleTemporaryFiles(
        in directory: URL = FileManager.default.temporaryDirectory,
        olderThan cutoff: Date = Date().addingTimeInterval(-24 * 3600),
        runStarted: Date? = nil
    ) {
        let fileManager = FileManager.default
        func isStale(_ url: URL) -> Bool {
            guard let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else {
                return false
            }
            return modified < cutoff
        }
        for name in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] {
            let url = directory.appendingPathComponent(name)
            if name.hasPrefix("ClipWork-"), let runStarted,
               let modified = (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               modified < runStarted {
                try? fileManager.removeItem(at: url)
                continue
            }
            let isOwnLeftover = name.hasPrefix("ClipWork-")
                || (name.hasPrefix("sync-") && name.hasSuffix(".json"))
                || (name.hasPrefix("CFNetworkDownload_") && name.hasSuffix(".tmp"))
            if isOwnLeftover, isStale(url) {
                try? fileManager.removeItem(at: url)
            } else if name == "Clips" || name == "ClipSources" || name == "ClipAudio" || name == "Exports" {
                for inner in (try? fileManager.contentsOfDirectory(atPath: url.path)) ?? [] {
                    let innerURL = url.appendingPathComponent(inner)
                    if isStale(innerURL) { try? fileManager.removeItem(at: innerURL) }
                }
            }
        }
    }

    /// `keepingHeldProgress`: the unfollow alert's Keep Their Progress
    /// (`PodcastDatabase.deleteShow(showID:keepingHeldProgress:)`).
    /// `removing`: what the reader chose to remove of what they marked in the show; nothing
    /// where nobody is asked.
    public func deleteShow(
        showID: Int64, removing: UnfollowRemoval = [], keepingHeldProgress: Bool = false, followingSync: Bool = false
    ) async throws {
        let feedURL = try await database.feedURL(forShowID: showID)
        let title = try? await database.loadShow(id: showID)?.title
        // The files of the downloads that went with their episodes; a download the reader
        // made by hand keeps its episode, and one a list's rule still wants is the rules'.
        let gone = try await database.deleteShow(
            showID: showID, removing: removing, keepingHeldProgress: keepingHeldProgress, followingSync: followingSync
        )
        RecentFinds.forget(RecentFinds.recentsKey(showID: showID))
        if let title {
            await logActivity(.unfollowed, subject: title)
        }
        for filename in gone {
            Self.removeDownloadedFile(filename: filename)
        }
        if let feedURL {
            NotificationCenter.default.announce(EpisodeLibraryDidChange(), ShowUnfollowed(showID: showID, feedURL: feedURL))
        }
    }

    // MARK: Recently Deleted

    /// What unfollows on this device removed, the latest first.
    public func recentlyDeletedShows() async throws -> [RecentlyDeletedShow] {
        try await database.recentlyDeletedShows()
    }

    /// Puts an entry back (``PodcastDatabase/restoreRecentlyDeleted(id:)``) and says so to
    /// the screens. The episodes whose downloads went are handed back for the host to
    /// download again; this does not start them.
    @discardableResult
    public func restoreRecentlyDeleted(id: Int64) async throws -> RecentlyDeletedRestore {
        let title = try await database.recentlyDeletedShowTitle(id)
        let restore = try await database.restoreRecentlyDeleted(id: id)
        if let title { await logActivity(.restored(.show), subject: title) }
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
        for listID in restore.listIDs { NotificationCenter.default.announce(EpisodeListDidChange(listID: listID)) }
        for episodeID in restore.bookmarkedEpisodeIDs { NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: episodeID)) }
        return restore
    }

    public func deleteRecentlyDeleted(id: Int64) async throws {
        try await database.deleteRecentlyDeleted(id: id)
    }

    public func deleteAllRecentlyDeleted() async throws {
        try await database.deleteAllRecentlyDeleted()
    }

    /// The episodes `spec` selects, in its order and page. Every list of episodes, a show's or a
    /// saved list's, a find, a page of ten or all of them, is read this way.
    public func loadEpisodes(_ spec: EpisodeQuerySpec) async throws -> [PodcastEpisode] {
        try await database.loadEpisodes(spec)
    }

    /// A show's Podcasting 2.0 extras: people, funding, update frequency and podroll, as its
    /// last refresh found them.
    public func showFeedExtras(showID: Int64) async throws -> ShowFeedExtras {
        try await database.showFeedExtras(showID: showID)
    }

    /// The shows a show recommends (`<podcast:podroll>`), read only when asked for, in the
    /// feed's order, each once. An item that names a feed is read from it; one named only by its
    /// `<podcast:guid>` is asked of Podcast Index where this build has its key, and left out
    /// otherwise. One that can't be read is left out. Only the first
    /// ``recommendedMost`` are read, the recommending show's own feed (`ownFeedURL`)
    /// is not among them, and a feed by a public name that leads into the local network is not
    /// fetched.
    public func recommendedShows(of podroll: [FeedRemoteItem], by ownFeedURL: String? = nil) async -> [PodcastSearchResult] {
        var lookUp: GUIDLookup?
        if let credentials = PodcastIndexCredentials.bundled {
            lookUp = { guid in try await PodcastIndexSearchService.podcast(byGUID: guid, credentials: credentials) }
        }
        return await recommendedShows(of: podroll, by: ownFeedURL, findingGUID: lookUp)
    }

    /// The show a `<podcast:guid>` names, from a directory.
    typealias GUIDLookup = @Sendable (String) async throws -> PodcastSearchResult?

    /// How many of a podroll's shows are read: a tap is one publisher's word for all of them.
    public static let recommendedMost = 10

    /// Feeds read at once for a podroll.
    static let recommendedReadsAtOnce = 4

    func recommendedShows(
        of podroll: [FeedRemoteItem],
        by ownFeedURL: String? = nil,
        findingGUID: GUIDLookup?
    ) async -> [PodcastSearchResult] {
        let loadFeed = self.loadFeed
        let ownKey = ownFeedURL.map(FeedIdentity.key(for:))
        // The show's own feed is no recommendation, and isn't read again to learn so.
        let named = podroll.filter { item in
            guard let ownKey, let address = item.feedURL else { return true }
            return FeedIdentity.key(for: address) != ownKey
        }
        let items = Array(named.prefix(Self.recommendedMost).enumerated())
        var found: [Int: PodcastSearchResult] = [:]
        await withTaskGroup(of: (Int, PodcastSearchResult?).self) { group in
            var next = 0
            func addNext() {
                guard next < items.count else { return }
                let (index, item) = items[next]
                next += 1
                group.addTask {
                    (index, await Self.recommendedShow(item, loadFeed: loadFeed, findingGUID: findingGUID))
                }
            }
            for _ in 0 ..< Self.recommendedReadsAtOnce { addNext() }
            for await (index, result) in group {
                found[index] = result
                addNext()
            }
        }
        // A guid's answer from the directory may be the show itself.
        var seen: Set<String> = ownKey.map { [$0] } ?? []
        return items.compactMap { index, _ in
            guard let result = found[index], seen.insert(FeedIdentity.key(for: result.feedURL)).inserted else { return nil }
            return result
        }
    }

    private static func recommendedShow(
        _ item: FeedRemoteItem,
        loadFeed: FeedLoader,
        findingGUID: GUIDLookup?
    ) async -> PodcastSearchResult? {
        // A name public as written that leads into the local network is not asked, as a file a
        // feed links to isn't.
        var leadsIn = false
        if let host = item.feedURL.flatMap(FeedIdentity.url(fromTyped:))?.host() {
            leadsIn = await PrivateAddress.resolvesPrivately(host: host)
        }
        if !leadsIn, let address = item.feedURL, let url = FeedIdentity.url(fromTyped: address),
           let feed = try? await loadFeed(url, .returnCacheDataElseLoad) {
            let title = feed.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                return PodcastSearchResult(
                    id: EphemeralPreviewEpisode.showIdentifier(feedURL: url.absoluteString),
                    title: title,
                    author: feed.author,
                    feedURL: url.absoluteString,
                    artworkURL: feed.artworkURL
                )
            }
        }
        // A feed that wouldn't load is looked up by its guid where there is one.
        guard let guid = item.feedGUID, let findingGUID else { return nil }
        return try? await findingGUID(guid)
    }

    /// An episode's people (its show's where it names none) and own funding.
    public func episodeExtras(episodeID: Int64) async throws -> EpisodeExtras {
        try await database.episodeExtras(episodeID: episodeID)
    }

    /// The library searched whole, a show at a time: shows whose name or author holds the
    /// words first (by name), then shows by their best-matching episode, each with its best
    /// `perShow` matching episodes under it. Nothing leaves the device.
    public func searchLibrary(
        text: String, perShow: Int = 3, showLimit: Int = 50, order: LibrarySearchOrder = .bestMatch
    ) async throws -> [LibrarySearchGroup] {
        let query = EpisodeSearchQuery.parse(text)
        guard !query.isEmpty else { return [] }

        let shows = try await database.loadShows()
        // By date as by best match, a show found by its name still leads: one with no
        // matching episode has no date to stand by.
        let hits = try await database.searchByShow(text: text, perShow: perShow, order: order)
        let hitsByShow = Dictionary(hits.map { ($0.showID, $0) }, uniquingKeysWith: { first, _ in first })

        // A show with no matching episode isn't in the index at all, so names are read here,
        // by the index's own rules: where a word starts, or three letters and more inside one.
        // The people the feed puts on the show (its hosts) count as its author.
        let people = (try? await database.showPeopleNames()) ?? [:]
        let named = shows
            .filter { query.matches(title: $0.title, showTitle: [$0.author ?? "", people[$0.id] ?? ""].joined(separator: " ")) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let namedIDs = Set(named.map(\.id))
        var showsByID = Dictionary(shows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let followedIDs = Set(showsByID.keys)
        // A show that isn't followed, found by an episode the reader kept of it.
        for hit in hits where showsByID[hit.showID] == nil {
            if let show = try await database.loadShow(id: hit.showID) { showsByID[hit.showID] = show }
        }
        let found = hits.compactMap { namedIDs.contains($0.showID) ? nil : showsByID[$0.showID] }
        let ordered = Array((named + found).prefix(showLimit))

        let episodeIDs = Set(ordered.flatMap { hitsByShow[$0.id]?.episodeIDs ?? [] })
        let episodes = episodeIDs.isEmpty
            ? []
            : try await database.loadEpisodes(ids: Array(episodeIDs))
        let episodesByID = Dictionary(episodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        let lines = try await searchMatchLines(text: text, for: episodes)

        return ordered.map { show in
            let hit = hitsByShow[show.id]
            let found = (hit?.episodeIDs ?? []).compactMap { episodesByID[$0] }
            let ids = Set(found.map(\.id))
            var group = LibrarySearchGroup(
                show: show,
                episodes: found,
                matchCount: hit?.matchCount ?? 0,
                matchLines: lines.notes.filter { ids.contains($0.key) },
                titleStretches: lines.titles.filter { ids.contains($0.key) }
            )
            group.isFollowed = followedIDs.contains(show.id)
            return group
        }
    }

    /// How many episodes the library's search finds in all and across how many shows, past the
    /// 50 shows `searchLibrary` lists.
    /// What Search searched of transcripts (`TranscriptCoverage`).
    public func searchTranscriptCoverage() async throws -> TranscriptCoverage {
        try await database.searchTranscriptCoverage()
    }

    /// What a list's or show's find searched of transcripts: the page's query with no find.
    public func transcriptCoverage(_ spec: EpisodeQuerySpec) async throws -> TranscriptCoverage {
        try await database.transcriptCoverage(spec)
    }

    public func searchLibraryTally(text: String) async throws -> (episodes: Int, shows: Int) {
        guard !EpisodeSearchQuery.parse(text).isEmpty else { return (0, 0) }
        return try await database.searchTally(text: text)
    }

    /// The reader's lists whose names hold the words, by the rules a show's name is read by,
    /// in name order whatever the results' order, each with its size counted as the root
    /// counts it: its library episodes and the ones it holds from unfollowed shows.
    public func searchListsByName(text: String, limit: Int = 20) async throws -> [LibrarySearchList] {
        let query = EpisodeSearchQuery.parse(text)
        guard !query.isEmpty else { return [] }
        let named = try await database.loadEpisodeLists()
            .filter { query.matches(title: $0.title, showTitle: "") }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            .prefix(limit)
        var found: [LibrarySearchList] = []
        for list in named {
            let count = try await database.countEpisodes(list.querySpec)
            found.append(LibrarySearchList(list: list, episodeCount: count))
        }
        return found
    }

    /// What Search's rows say they were found by, for every row it lists: the three under
    /// each show and the ones listed past them. An episode found by its
    /// notes says so, as its title alone wouldn't explain it; a list's rows don't carry their
    /// notes, so those few are read here. One found by its transcript quotes the line, with
    /// its time ("12:30  …words…") where the lines are timed. One whose title holds the words has where, for a row
    /// that cuts the title short.
    public func searchMatchLines(
        text: String, for episodes: [PodcastEpisode]
    ) async throws -> (notes: [Int64: String], titles: [Int64: EpisodeSearchQuery.TitleStretch]) {
        let query = EpisodeSearchQuery.parse(text)
        guard !query.isEmpty, !episodes.isEmpty else { return ([:], [:]) }
        var titles: [Int64: EpisodeSearchQuery.TitleStretch] = [:]
        var untitled: [Int64] = []
        for episode in episodes {
            if query.matches(title: episode.title, showTitle: "") {
                if let stretch = query.titleStretch(in: episode.title) { titles[episode.id] = stretch }
            } else {
                untitled.append(episode.id)
            }
        }
        let raw = untitled.isEmpty ? [:] : try await database.loadEpisodeDescriptions(episodeIDs: untitled)
        // A bookmark's note that holds the words is the reader's own, and said before the
        // publisher's notes.
        let bookmarks = untitled.isEmpty ? [:] : try await database.bookmarkNotes(episodeIDs: untitled)
        var notes: [Int64: String] = [:]
        var unquoted: [Int64] = []
        for id in untitled {
            if let line = bookmarks[id]?.lazy.compactMap({ query.snippet(in: $0) }).first {
                notes[id] = line
            } else if let found = raw[id],
               let plain = EpisodeDescriptionFormatter.matchLineText(found),
               let line = query.snippet(in: plain) {
                notes[id] = line
            } else {
                unquoted.append(id)
            }
        }
        // Found by its transcript: the line said there, with its time where the lines have one.
        let transcripts = unquoted.isEmpty ? [:] : try await database.storedTranscripts(episodeIDs: unquoted)
        for id in unquoted {
            guard let found = transcripts[id]?.lazy.compactMap({ query.snippet(in: $0) }).first else { continue }
            notes[id] = found.start.map { BookmarkEntry.timecode($0) + "  " + found.text } ?? found.text
        }
        return (notes, titles)
    }

    /// The shows a find matched by name, where the query folds them (`foldsShowNameMatches`).
    public func showNameMatches(_ spec: EpisodeQuerySpec) async throws -> [ShowNameMatch] {
        try await database.showNameMatches(spec)
    }

    /// How many episodes the query selects with no page, without loading them.
    public func countEpisodes(_ spec: EpisodeQuerySpec) async throws -> Int {
        try await database.countEpisodes(spec)
    }

    @discardableResult
    public func saveEpisodeList(
        title: String,
        showID: Int64?,
        selectedShowIDs: Set<Int64>? = nil,
        selectedListIDs: Set<Int64> = [],
        sort: EpisodeSortOption,
        filter: EpisodeFilterOption,
        downloadedOnly: Bool,
        savedOnly: Bool = false,
        transcriptOnly: Bool = false,
        bookmarksOnly: Bool = false,
        seasonsOnly: Bool = false,
        season: Int? = nil,
        dateFilter: EpisodeDateFilter = .any,
        lengthFilter: EpisodeLengthFilter = .any,
        showHidden: Bool,
        searchText: String,
        randomSeed: UInt64?
    ) async throws -> Int64 {
        try await database.saveEpisodeList(
            title: title,
            showID: showID,
            selectedShowIDs: selectedShowIDs,
            selectedListIDs: selectedListIDs,
            sort: sort,
            filter: filter,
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
            randomSeed: randomSeed
        )
    }

    /// Ids of the episodes a search matches through the full-text index, best first, optionally
    /// among `episodeIDs` only: for lists already in memory (the Recent screens, the add-episodes
    /// picker), so they match exactly as every other list does.
    public func matchingEpisodeIDs(
        searchText: String,
        includingShowTitles: Bool = true,
        among episodeIDs: [Int64]? = nil
    ) async throws -> [Int64] {
        try await database.matchingEpisodeIDs(
            searchText: searchText,
            includingShowTitles: includingShowTitles,
            among: episodeIDs
        )
    }

    /// Every episode of a show that Search's words match, newest first: what its count in
    /// the results stands for. `limit` at most at a time, every one with nil (Select All);
    /// `offset` reads on past them.
    public func matchedEpisodes(
        text: String, showID: Int64, order: LibrarySearchOrder = .newest, limit: Int? = 500, offset: Int = 0
    ) async throws -> [PodcastEpisode] {
        let ids = try await database.searchEpisodeIDs(text: text, showID: showID, order: order, limit: limit, offset: offset)
        guard !ids.isEmpty else { return [] }
        // In one read, not one an episode: thousands at once took seconds.
        let loaded = try await database.loadEpisodes(ids: ids)
        let byID = Dictionary(loaded.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    /// How many episodes of a show Search's words match: all of them, past any limit.
    public func matchedEpisodeCount(text: String, showID: Int64) async throws -> Int {
        try await database.searchEpisodeCount(text: text, showID: showID)
    }

    /// Persists a whole Lists-section reorder, every list's new position, in one transaction.
    public func applyLibraryListOrder(episodeListOrders: [Int64: Int]) async throws {
        try await database.updateListDisplayOrders(episodeListOrders: episodeListOrders)
    }

    func addEpisodeToList(listID: Int64, episodeID: Int64) async throws {
        try await database.addEpisodeToList(listID: listID, episodeID: episodeID)
    }

    /// Batch add in one transaction, so a multi-select can't land partially. Returns how many
    /// the list didn't already hold by hand.
    @discardableResult
    public func addEpisodesToList(listID: Int64, episodeIDs: [Int64], showingAnyway: Set<Int64> = []) async throws -> Int {
        let added = try await database.addEpisodesToList(listID: listID, episodeIDs: episodeIDs, showingAnyway: showingAnyway)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: listID))
        return added
    }

    // MARK: Up Next

    /// Up Next, first to play first.
    func queuedEpisodeIDs() async throws -> [Int64] {
        try await database.queuedEpisodeIDs()
    }

    public func playQueueState() async throws -> PlayQueueState {
        try await database.playQueueState()
    }

    /// Play Next (`atFront`) or Play Last. Says how Up Next stands afterwards.
    @discardableResult
    public func enqueue(episodeIDs: [Int64], atFront: Bool) async throws -> [Int64] {
        try await enqueue(episodeIDs: episodeIDs, keeping: [], atFront: atFront)
    }

    /// As above, for episodes in hand: one of a show that isn't followed is kept with the
    /// queue, so it can be drawn and played from there with no list holding it.
    @discardableResult
    public func enqueue(_ episodes: [PodcastEpisode], atFront: Bool) async throws -> [Int64] {
        try await enqueue(episodeIDs: episodes.map(\.id), keeping: episodes.filter(\.isPreview), atFront: atFront)
    }

    /// Puts episodes up next and says what that did: what was added, what only moved, and
    /// how many Up Next had no room for.
    public func putUpNext(_ episodes: [PodcastEpisode], atFront: Bool) async throws -> UpNextAddition {
        let addition = try await database.putUpNext(
            episodeIDs: episodes.map(\.id), keeping: episodes.filter(\.isPreview), atFront: atFront)
        await announceQueue()
        return addition
    }

    /// The Undo of `putUpNext`: only what it added goes, and what it moved goes back.
    public func takeBackUpNext(_ addition: UpNextAddition) async throws {
        try await database.takeBackUpNext(addition)
        await announceQueue()
    }

    private func enqueue(episodeIDs: [Int64], keeping: [PodcastEpisode], atFront: Bool) async throws -> [Int64] {
        let queue = try await database.enqueue(episodeIDs: episodeIDs, keeping: keeping, atFront: atFront)
        await announceQueue()
        return queue
    }

    @discardableResult
    public func dequeue(episodeIDs: [Int64]) async throws -> [Int64] {
        let before = try await database.playQueueState()
        let queue = try await database.dequeue(episodeIDs: episodeIDs)
        if queue != before.episodeIDs { await announceQueue() }
        return queue
    }

    @discardableResult
    func reorderQueue(to episodeIDs: [Int64], handPicked: Int? = nil, moved: Set<Int64> = []) async throws -> [Int64] {
        let queue = try await database.reorderQueue(to: episodeIDs, handPicked: handPicked, moved: moved)
        await announceQueue()
        return queue
    }

    /// The player's: what follows in the list or show play began in.
    func setQueueFromSource(_ episodeIDs: [Int64]) async throws {
        if try await database.setQueueFromSource(episodeIDs) { await announceQueue() }
    }

    /// Takes out what was put there by hand.
    public func clearQueue() async throws {
        try await database.clearQueue()
        await announceQueue()
    }

    private func announceQueue() async {
        guard let state = try? await database.playQueueState() else { return }
        NotificationCenter.default.announce(PlayQueueDidChange(state: state))
    }

    public func removeEpisodeFromList(listID: Int64, episodeID: Int64) async throws {
        try await database.removeEpisodeFromList(listID: listID, episodeID: episodeID)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: listID))
    }

    // MARK: Episodes of unfollowed shows in lists

    /// Adds an episode of a show that isn't followed a list. One the list's settings
    /// would leave out is shown anyway, as a library episode added from a menu is. Should the
    /// show be in the library after all, it is added as the library's episode. Returns whether
    /// the list didn't hold it yet: false for one it did, and for an episode that isn't an
    /// audition.
    @discardableResult
    public func addHeldEpisode(_ episode: PodcastEpisode, to list: EpisodeList) async throws -> Bool {
        let kept = try await keepEpisode(episode)
        return try await addHeldEpisode(kept, toListID: list.id, shown: try await !admitted(by: list, episodeIDs: [kept.id]).contains(kept.id))
    }

    /// Which of these episodes the list's settings let through, as its query reads them.
    public func admitted(by list: EpisodeList, episodeIDs: [Int64]) async throws -> Set<Int64> {
        guard !episodeIDs.isEmpty else { return [] }
        var spec = EpisodeQuerySpec(settings: list.querySettings)
        spec.scope.followedOnly = false
        spec.onlyEpisodeIDs = Set(episodeIDs)
        return try await database.settingsAdmit(spec)
    }

    @discardableResult
    public func addHeldEpisode(_ episode: PodcastEpisode, toListID listID: Int64, shown: Bool) async throws -> Bool {
        defer { NotificationCenter.default.announce(EpisodeListDidChange(listID: listID)) }
        let kept = try await keepEpisode(episode)
        return try await database.addEpisodesToList(
            listID: listID, episodeIDs: [kept.id], showingAnyway: shown ? [kept.id] : []
        ) > 0
    }

    /// Several episodes into a list in one write, shown whatever its settings for the library's
    /// in `showingAnyway`, and each one of a show that isn't followed kept with it, shown
    /// where its settings would leave it out. Returns how many the list didn't hold yet.
    public func addToList(
        _ list: EpisodeList, episodeIDs: [Int64], showingAnyway: Set<Int64> = [], held: [PodcastEpisode] = []
    ) async throws -> Int {
        // One drawn from a feed gets its row, and is shown anyway where the list's settings
        // would leave it out, as a library episode added from a menu is.
        var kept: [Int64] = []
        for episode in held { kept.append(try await keepEpisode(episode).id) }
        let admitted = try await admitted(by: list, episodeIDs: kept)
        let added = try await database.addToList(
            listID: list.id, episodeIDs: episodeIDs + kept,
            showingAnyway: showingAnyway.union(Set(kept).subtracting(admitted))
        )
        NotificationCenter.default.announce(EpisodeListDidChange(listID: list.id))
        return added
    }

    /// Saved several episodes, or takes the saved mark off them, in one write.
    /// A show's own speed, which syncs: nil takes it away.
    public func setShowPlaybackRate(showID: Int64, rate: Double?) async throws {
        try await database.syncSetShowSpeed(showID: showID, rate: rate)
        // What rows say is left is at the show's speed, and sync has something to send.
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Every show's own speed by show id; `seeding` is what this device held before they synced.
    public func showPlaybackRates(seeding held: [Int64: Double] = [:]) async throws -> [Int64: Double] {
        try await database.syncShowSpeeds(seeding: held)
    }

    public func setSaved(_ episodes: [PodcastEpisode], isSaved: Bool) async throws {
        guard !episodes.isEmpty else { return }
        // One drawn from a feed gets its row when it is saved; with no row it has no
        // save to take off.
        var rows: [PodcastEpisode] = []
        for episode in episodes {
            if !episode.isPreview {
                rows.append(episode)
            } else if isSaved {
                rows.append(try await keepEpisode(episode))
            } else if let feedURL = episode.previewFeedURL,
                      let kept = try await loadEpisode(feedURL: feedURL, episodeGUID: episode.guid) {
                rows.append(kept)
            }
        }
        try await database.setSaved(rows, isSaved: isSaved)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Several episodes out of a list in one write, the library's and those of shows that
    /// aren't followed alike, as Remove from This List takes one.
    public func removeFromList(listID: Int64, episodeIDs: [Int64], held: [PodcastEpisode] = []) async throws {
        guard !episodeIDs.isEmpty || !held.isEmpty else { return }
        try await database.removeFromList(listID: listID, episodeIDs: episodeIDs, held: held)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: listID))
    }

    /// A list's hand-added episodes by row id, in their manual order.
    public func handAddedEpisodeIDs(listID: Int64) async throws -> [Int64] {
        try await database.handAddedEpisodeIDs(listID: listID)
    }

    /// Manual Order: moves a list's hand-added episodes to before or after another of them,
    /// held ones of shows that aren't followed as well as the library's. Returns whether the
    /// order changed; only then is the list said to have changed.
    @discardableResult
    public func moveInList(
        listID: Int64, moving: [ListMemberRef], to placement: ManualOrder.Placement<ListMemberRef>
    ) async throws -> Bool {
        let moved = try await database.moveListMembers(listID: listID, moving, to: placement)
        if moved { NotificationCenter.default.announce(EpisodeListDidChange(listID: listID)) }
        return moved
    }

    /// Puts episodes back into a list in one write, each shown anyway or not as it was: the
    /// way back from `removeFromList`. Given the list's hand-added order from before the
    /// removal (`handAddedEpisodeIDs`), each goes back where it stood in it, after the nearest
    /// one before it still there, rather than last as an add goes. Returns how many the list
    /// didn't hold.
    @discardableResult
    public func putBackInList(
        listID: Int64,
        episodeIDs: [Int64],
        showingAnyway: Set<Int64> = [],
        held: [(episode: PodcastEpisode, shown: Bool)] = [],
        orderBefore: [Int64] = []
    ) async throws -> Int {
        let added = try await database.addToList(
            listID: listID, episodeIDs: episodeIDs, showingAnyway: showingAnyway, held: held
        )
        if !orderBefore.isEmpty {
            try await database.restoreListPlaces(listID: listID, of: Set(episodeIDs), orderBefore: orderBefore)
        }
        NotificationCenter.default.announce(EpisodeListDidChange(listID: listID))
        return added
    }

    public func removeHeldEpisode(_ episode: PodcastEpisode, fromListID listID: Int64) async throws {
        try await database.removeFromList(listID: listID, episodeIDs: [], held: [episode])
        NotificationCenter.default.announce(EpisodeListDidChange(listID: listID))
    }

    /// How many episodes of the show a list holds by hand with a place, a finish or a saved mark:
    /// the unfollow alert asks whether to keep their progress when there are any.
    public func heldEpisodesWithProgressCount(showID: Int64) async throws -> Int {
        try await database.heldEpisodesWithProgress(showID: showID).count
    }

    /// What is kept of a show were it unfollowed now: what an unfollow asks about.
    public func unfollowHoldings(showID: Int64) async throws -> UnfollowHoldings {
        try await database.unfollowHoldings(showID: showID)
    }

    /// The shows that aren't followed and have episodes kept from them, by name.
    public func unfollowedShows() async throws -> [UnfollowedShow] {
        try await database.unfollowedShows()
    }

    /// The lists a follow this show asks about: limited to shows, and taking what is
    /// kept of it as an unfollowed show. Empty when there is nothing to ask. The address as
    /// typed or as the directory gives it.
    public func listsTakingUnfollowedShow(feedURL feedURLString: String) async throws -> [String] {
        guard let url = FeedIdentity.url(fromTyped: feedURLString) else { return [] }
        return try await database.listsTakingUnfollowedShow(feedURL: url.absoluteString)
    }

    public func updateEpisodeListUnfollowedShows(id: Int64, keys: Set<String>) async throws {
        try await database.updateEpisodeListUnfollowedShows(id: id, keys: keys)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: id))
    }

    public func updateEpisodeListIncludesUnfollowed(id: Int64, includes: Bool) async throws {
        try await database.updateEpisodeListIncludesUnfollowed(id: id, includes: includes)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: id))
    }

    public func listMemberPositions(listID: Int64) async throws -> [Int64: Int] {
        try await database.listMemberPositions(listID: listID)
    }

    /// How many of a show's episodes lists hold by hand, and so stay when it is unfollowed.
    func handAddedEpisodeCount(showID: Int64) async throws -> Int {
        try await database.handAddedEpisodeCount(showID: showID)
    }

    /// Freezes an ordered set of episodes as a list's members. Possibly Related was its
    /// only in-app caller and is gone, so this is currently exercised only by tests — kept
    /// because saved snapshot lists still exist in real databases and still read back
    /// through `position`, and because this is general list machinery rather than anything
    /// similarity-specific.
    func snapshotEpisodesIntoList(listID: Int64, orderedEpisodeIDs: [Int64]) async throws {
        try await database.snapshotEpisodesIntoList(listID: listID, orderedEpisodeIDs: orderedEpisodeIDs)
    }

    public func loadEpisodeLists() async throws -> [EpisodeList] {
        try await database.loadEpisodeLists()
    }

    /// One of the lists a library starts with, if it's still there: what an older link to All
    /// Episodes, Latest Episodes or Recently Played opens.
    public func loadDefaultEpisodeList(_ list: DefaultEpisodeList) async throws -> EpisodeList? {
        guard let id = try await database.syncListID(syncID: list.syncID) else { return nil }
        return try await database.loadEpisodeLists().first { $0.id == id }
    }

    public func renameEpisodeList(id: Int64, title: String) async throws {
        try await database.renameEpisodeList(id: id, title: title)
    }

    public func updateEpisodeListFollowedOnly(id: Int64, followedOnly: Bool) async throws {
        try await database.updateEpisodeListFollowedOnly(id: id, followedOnly: followedOnly)
        NotificationCenter.default.announce(EpisodeListDidChange(listID: id))
    }

    public func updateEpisodeListLibraryPreview(id: Int64, amount: Int) async throws {
        try await database.updateEpisodeListLibraryPreview(id: id, amount: amount)
    }

    public func updateEpisodeListLibraryCovers(id: Int64, covers: Bool, size: LibraryCoverSize = .small) async throws {
        try await database.updateEpisodeListLibraryCovers(id: id, covers: covers, size: size)
    }

    public func updateEpisodeListCollapsesFinished(id: Int64, collapses: Bool) async throws {
        try await database.updateEpisodeListCollapsesFinished(id: id, collapses: collapses)
    }

    // MARK: Groups on the root

    /// Every group, in order.
    public func listGroups() async throws -> [ListGroup] {
        try await database.listGroups()
    }

    public func createListGroup(name: String, order: Int) async throws -> ListGroup {
        try await database.createListGroup(name: name, order: order)
    }

    public func renameListGroup(id: String, name: String) async throws {
        try await database.renameListGroup(id: id, name: name)
    }

    /// Ungroup: the group goes; its lists stand where they were, in none.
    public func removeListGroup(id: String) async throws {
        try await database.removeListGroup(id: id)
    }

    public func setListGroup(listID: Int64, groupID: String?) async throws {
        try await database.setListGroup(listID: listID, groupID: groupID)
    }

    /// The root's order written: lists' places, groups' places, and lists moved into or out of
    /// a group.
    public func applyRootOrder(listOrders: [Int64: Int], groupOrders: [String: Int], listGroups: [Int64: String?] = [:]) async throws {
        try await database.applyRootOrder(listOrders: listOrders, groupOrders: groupOrders, listGroups: listGroups)
    }

    /// When each list was last added to by hand (`PodcastDatabase.listsLastAdded`).
    public func listsLastAdded() async throws -> [Int64: Date] {
        try await database.listsLastAdded()
    }

    public func carryOverLibraryPreviews(_ amounts: [Int64: Int]) async throws {
        try await database.carryOverLibraryPreviews(amounts)
    }

    public func updateEpisodeListIcon(id: Int64, icon: ListIcon?) async throws {
        try await database.updateEpisodeListIcon(id: id, icon: icon)
    }

    public func updateEpisodeListQuery(
        id: Int64,
        sort: EpisodeSortOption,
        filter: EpisodeFilterOption,
        downloadedOnly: Bool,
        savedOnly: Bool = false,
        transcriptOnly: Bool = false,
        bookmarksOnly: Bool = false,
        seasonsOnly: Bool = false,
        season: Int? = nil,
        dateFilter: EpisodeDateFilter = .any,
        lengthFilter: EpisodeLengthFilter = .any,
        showHidden: Bool,
        searchText: String,
        randomSeed: UInt64?,
        selectedShowIDs: Set<Int64>? = nil,
        selectedListIDs: Set<Int64> = []
    ) async throws {
        try await database.updateEpisodeListQuery(
            id: id,
            sort: sort,
            filter: filter,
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
            randomSeed: randomSeed,
            selectedShowIDs: selectedShowIDs,
            selectedListIDs: selectedListIDs
        )
        NotificationCenter.default.announce(EpisodeListDidChange(listID: id))
    }

    func updateEpisodeListDisplayOrder(id: Int64, displayOrder: Int) async throws {
        try await database.updateEpisodeListDisplayOrder(id: id, displayOrder: displayOrder)
    }

    /// A reader's delete: the list goes to Recently Deleted for 30 days.
    public func deleteEpisodeList(id: Int64) async throws {
        try await database.deleteEpisodeList(id: id, keeping: true)
        RecentFinds.forget(RecentFinds.recentsKey(listID: id))
        NotificationCenter.default.announce(EpisodeListDidChange(listID: id))
    }

    /// The row ids of the lists a library starts with that are still here.
    public func startingListIDs() async throws -> Set<Int64> {
        let starting = Set(DefaultEpisodeList.allCases.map(\.syncID))
        return Set(try await database.episodeListSyncIDs().filter { starting.contains($0.value) }.keys)
    }

    /// Settings → Restore Default Lists. Returns how many lists it made.
    public func restoreDefaultEpisodeLists() async throws -> Int {
        let made = try await database.restoreDefaultEpisodeLists()
        if made > 0 { NotificationCenter.default.announce(EpisodeLibraryDidChange()) }
        return made
    }

    public func loadShowsViewOptions() async throws -> ShowsViewOptions {
        try await database.loadShowsViewOptions()
    }

    public func saveShowsViewOptions(_ options: ShowsViewOptions) async throws {
        try await database.saveShowsViewOptions(options)
    }

    public func loadRecentEpisodes(limit: Int = 100, showHidden: Bool = false) async throws -> [PodcastEpisode] {
        try await database.loadRecentEpisodes(limit: limit, showHidden: showHidden)
    }

    /// Recently Played spans both sides of the follow line: the episodes of shows that
    /// aren't followed that were started are among it.
    func loadRecentlyPlayedEpisodes(limit: Int = 100, showHidden: Bool = false) async throws -> [PodcastEpisode] {
        try await database.loadRecentlyPlayedEpisodes(limit: limit, showHidden: showHidden)
    }

    public func chaptersURL(forEpisodeID episodeID: Int64) async throws -> URL? {
        try await database.chaptersURL(forEpisodeID: episodeID)
    }

    // MARK: Chapters, transcript and link of any episode
    //
    // For an episode in hand rather than a row id. One in the library is looked up by its row;
    // one auditioned from a show that isn't has no row, and is read from its feed, which is
    // fetched (or taken from the cache) to answer. Nothing of an audition's is kept.

    public func chaptersURL(for episode: PodcastEpisode) async throws -> URL? {
        if !episode.isPreview, let kept = try await chaptersURL(forEpisodeID: episode.id) { return kept }
        guard let feedURL = episode.previewFeedURL else { return nil }
        guard let address = try await previewEpisode(feedURL: feedURL, guid: episode.guid)?.chaptersURL,
              let url = MediaURL.parse(address), !url.isFileURL
        else { return nil }
        return url
    }

    /// An episode's people and own funding: its row's, or, for one drawn from a feed,
    /// the feed's (the show's people where the item names none, as for a row).
    public func episodeExtras(for episode: PodcastEpisode) async -> EpisodeExtras {
        if !episode.isPreview, let kept = try? await episodeExtras(episodeID: episode.id) { return kept }
        guard let feedURL = episode.previewFeedURL,
              let feed = try? await previewFeed(from: feedURL),
              let item = feed.episodes.first(where: { $0.guid == episode.guid })
        else { return .none }
        return EpisodeExtras(episode: item.extras, show: feed.extras)
    }

    public func hasTranscript(for episode: PodcastEpisode) async -> Bool {
        if !episode.isPreview, await hasTranscript(forEpisodeID: episode.id) { return true }
        guard let feedURL = episode.previewFeedURL else { return false }
        return (try? await previewEpisode(feedURL: feedURL, guid: episode.guid))?.transcript != nil
    }

    /// The transcript of an episode with no row (or whose row has no link to one) is read
    /// from its feed each time it's opened and not kept, and so is not in the search index.
    public func transcript(for episode: PodcastEpisode, refreshing: Bool = false) async throws -> EpisodeTranscript? {
        if !episode.isPreview, await hasTranscript(forEpisodeID: episode.id) {
            return try await transcript(forEpisodeID: episode.id, refreshing: refreshing)
        }
        guard let feedURL = episode.previewFeedURL else { return nil }
        guard let link = try await previewEpisode(feedURL: feedURL, guid: episode.guid)?.transcript,
              let url = MediaURL.parse(link.url), !url.isFileURL
        else { return nil }
        return try await TranscriptLoading.load(from: url, type: link.type, reloading: refreshing)
    }

    /// The episode's web page, or its audio when the feed gives no page.
    public func shareURL(for episode: PodcastEpisode) async throws -> URL? {
        if !episode.isPreview, episode.hasPageLink { return try await shareURL(forEpisodeID: episode.id) }
        guard let feedURL = episode.previewFeedURL else {
            return try await shareURL(forEpisodeID: episode.id)
        }
        let page = try? await previewEpisode(feedURL: feedURL, guid: episode.guid)?.linkURL
        // The audio's own address only when there is no secret in it, as for a library episode.
        for (candidate, isPage) in [(page, true), (episode.audioURL as String?, false)] {
            if let candidate, let url = URL(string: candidate.trimmingCharacters(in: .whitespacesAndNewlines)),
               let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
               isPage || !url.looksPrivate {
                return url
            }
        }
        return nil
    }

    /// Whether the episode has a transcript: its feed names one, or one was made on the device. Nothing is fetched to answer.
    public func hasTranscript(forEpisodeID episodeID: Int64) async -> Bool {
        guard episodeID > 0 else { return false }
        if ((try? await database.transcriptLink(forEpisodeID: episodeID)) ?? nil) != nil { return true }
        return await hasGeneratedTranscript(forEpisodeID: episodeID)
    }

    /// Whether the episode's transcript was made on the device (it has no publisher's).
    public func hasGeneratedTranscript(forEpisodeID episodeID: Int64) async -> Bool {
        guard episodeID > 0 else { return false }
        return (try? await database.hasGeneratedTranscript(forEpisodeID: episodeID)) ?? false
    }

    /// The publisher's transcript: the kept copy, or fetched from the address the feed gives
    /// and kept, which also makes its words findable. Nil when the feed names none; throws
    /// when it names one that can't be fetched or read.
    ///
    /// `refreshing` fetches the publisher's file again in place of the kept copy and keeps what
    /// comes; where it can't be fetched, the kept copy stays and the failure is thrown.
    public func transcript(forEpisodeID episodeID: Int64, refreshing: Bool = false) async throws -> EpisodeTranscript? {
        guard episodeID > 0 else { return nil }
        guard let link = try await database.transcriptLink(forEpisodeID: episodeID),
              let url = MediaURL.parse(link.url), !url.isFileURL
        else {
            // The feed names none: the one made on the device, if there is one.
            return try await database.storedGeneratedTranscript(forEpisodeID: episodeID)
        }
        if !refreshing, let stored = try await database.storedTranscript(forEpisodeID: episodeID, sourceURL: link.url) {
            return stored
        }
        do {
            let transcript = try await TranscriptLoading.load(from: url, type: link.type, reloading: refreshing)
            try await database.saveTranscript(transcript, forEpisodeID: episodeID, sourceURL: link.url)
            return transcript
        } catch {
            if refreshing { throw error }
            // The publisher's file can't be had now (offline): a made one still reads.
            if let made = try? await database.storedGeneratedTranscript(forEpisodeID: episodeID) { return made }
            throw error
        }
    }

    /// Makes the episode's transcript on the device from its audio file and keeps it, so it is
    /// read, searched and listed as a publisher's is. Replaces one made before. Throws
    /// `CancellationError` when cancelled and `TranscriptGenerationError` when it can't be made.
    public func generateTranscript(
        forEpisodeID episodeID: Int64,
        from audioFile: URL,
        locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        #if canImport(Speech)
        guard episodeID > 0 else { throw TranscriptGenerationError.failed }
        let transcript = try await TranscriptGeneration.generate(from: audioFile, locale: locale, onProgress: onProgress)
        try await database.saveTranscript(
            transcript,
            forEpisodeID: episodeID,
            sourceURL: TranscriptGeneration.sourceMarker(for: locale)
        )
        await announceTranscriptChange(episodeID: episodeID)
        #else
        throw TranscriptGenerationError.failed
        #endif
    }

    /// The episodes automatic transcripts would make next: audio on the device, no transcript.
    public func episodesAwaitingGeneratedTranscript(limit: Int = 10, everyShow: Bool = true) async -> [PodcastEpisode] {
        guard let ids = try? await database.episodesAwaitingGeneratedTranscript(limit: limit, everyShow: everyShow) else { return [] }
        var episodes: [PodcastEpisode] = []
        for id in ids {
            if let episode = try? await database.loadEpisode(episodeID: id) { episodes.append(episode) }
        }
        return episodes
    }

    /// Takes away the transcript made on the device.
    public func deleteGeneratedTranscript(forEpisodeID episodeID: Int64) async {
        try? await database.deleteGeneratedTranscript(forEpisodeID: episodeID)
        await announceTranscriptChange(episodeID: episodeID)
    }

    @MainActor
    private func announceTranscriptChange(episodeID: Int64) {
        NotificationCenter.default.announce(EpisodeTranscriptDidChange(episodeID: episodeID))
    }

    /// Fetches the episode's transcript if it has one and it isn't here yet, saying nothing
    /// if that fails: for a download, so the transcript is there offline too. Not in Low Data
    /// Mode.
    func keepTranscript(forEpisodeID episodeID: Int64) async {
        // Nobody asked for this fetch, so not in Low Data Mode: it's fetched when it's opened.
        guard await !NetworkConditions.isConstrained() else { return }
        _ = try? await transcript(forEpisodeID: episodeID)
    }

    public func loadEpisode(episodeID: Int64) async throws -> PodcastEpisode? {
        try await database.loadEpisode(episodeID: episodeID)
    }

    /// Episodes by id, whatever show each is of. Not in any order.
    public func loadEpisodes(ids: [Int64]) async throws -> [PodcastEpisode] {
        try await database.loadEpisodes(ids: ids)
    }

    // List queries skip e.description for perf; callers that need it for
    // search or detail rendering fetch via these methods on demand.
    public func loadEpisodeDescriptions(episodeIDs: [Int64]) async throws -> [Int64: String] {
        try await database.loadEpisodeDescriptions(episodeIDs: episodeIDs)
    }

    func loadPlaybackMetadata(episodeID: Int64, sessionLimit: Int = 40) async throws -> EpisodePlaybackMetadata {
        try await database.loadPlaybackMetadata(for: episodeID, sessionLimit: sessionLimit)
    }

    public func loadListeningSamples(since start: Date? = nil) async throws -> [ListeningSample] {
        try await database.loadListeningSamples(since: start)
    }

    public func loadListeningJournal(from start: Date, to end: Date) async throws -> [ListeningJournalRow] {
        try await database.loadListeningJournal(from: start, to: end)
    }

    /// Listening by day, summed over the reader's devices (sync's day totals), each day as
    /// the start of that day in `calendar`.
    public func loadListeningDayTotals(calendar: Calendar = .autoupdatingCurrent) async throws -> [Date: TimeInterval] {
        var out: [Date: TimeInterval] = [:]
        for (day, seconds) in try await database.syncListeningDays() {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3,
                  let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { continue }
            out[calendar.startOfDay(for: date), default: 0] += TimeInterval(seconds)
        }
        return out
    }

    /// Listening by day and by show, summed over the reader's devices (sync's totals).
    public func listeningTotals() async throws -> ListeningTotals {
        try await database.listeningTotals()
    }

    public func loadShowListening() async throws -> [ShowListening] {
        try await database.loadShowListening()
    }

    /// Settings → Listening → Clear Listening History: every session goes, here and (with sync
    /// on) everywhere.
    public func clearListeningHistory() async throws {
        try await database.clearListeningHistory()
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    public func loadKeptShowTitles() async throws -> [Int64: String] {
        try await database.loadKeptShowTitles()
    }

    func recordListeningSession(
        episodeID: Int64,
        startedAt: Date,
        endedAt: Date,
        listenedSeconds: TimeInterval,
        wasCompletion: Bool,
        forwardSkipCount: Int = 0,
        backwardSkipCount: Int = 0,
        heardRanges: [HeardRange] = []
    ) async throws {
        try await database.recordListeningSession(
            episodeID: episodeID,
            startedAt: startedAt,
            endedAt: endedAt,
            listenedSeconds: listenedSeconds,
            wasCompletion: wasCompletion,
            forwardSkipCount: forwardSkipCount,
            backwardSkipCount: backwardSkipCount,
            heardRanges: heardRanges
        )
    }

    func updateProgress(for episodeID: Int64, position: Double, duration: Double?) async throws {
        try await database.updateEpisodeProgress(
            episodeID: episodeID,
            positionSeconds: position,
            duration: duration
        )
    }

    /// Persists duration from `AVPlayer` when the episode row has no RSS duration yet.
    func setEpisodeDurationFromPlaybackIfMissing(episodeID: Int64, durationSeconds: TimeInterval) async throws {
        try await database.setEpisodeDurationFromPlaybackIfMissing(
            episodeID: episodeID,
            durationSeconds: durationSeconds
        )
    }

    /// Persists the duration `AVPlayer` measured for the asset, overriding the feed's figure.
    func setEpisodeDurationFromPlayback(episodeID: Int64, durationSeconds: TimeInterval) async throws {
        try await database.setEpisodeDurationFromPlayback(
            episodeID: episodeID,
            durationSeconds: durationSeconds
        )
    }

    func recordEpisodePlaybackCompleted(episodeID: Int64) async throws {
        try await database.markEpisodeCompleted(episodeID: episodeID)
    }

    /// A list's Mark All as Played, and its Undo.
    public func setPlayed(episodeIDs: [Int64], isPlayed: Bool) async throws {
        try await database.setEpisodesPlayed(episodeIDs, isPlayed: isPlayed)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// Mark All as Finished, as its lasting Undo takes it back (`undoFinishMarks`).
    public func markFinished(episodeIDs: [Int64]) async throws -> FinishMarks {
        let marks = try await database.markEpisodesFinished(episodeIDs)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
        return marks
    }

    /// Mark All's Undo: the finish put back where it is still the mark's, and nothing else.
    public func undoFinishMarks(_ marks: FinishMarks) async throws {
        try await database.undoFinishMarks(marks)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    public func restoreListenStates(_ states: [Int64: EpisodeListenState]) async throws {
        try await database.restoreListenStates(states)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    /// The same for episodes in hand, one drawn from a feed given its row first: a list's Mark
    /// All as Finished on episodes of shows that aren't followed, and its Undo.
    public func setPreviewListenStates(_ states: [(episode: PodcastEpisode, state: EpisodeListenState)]) async throws {
        guard !states.isEmpty else { return }
        try await database.setPreviewListenStates(states)
        NotificationCenter.default.announce(EpisodeLibraryDidChange())
    }

    public func excludedEpisodeCount(listID: Int64) async throws -> Int {
        try await database.excludedEpisodeCount(listID: listID)
    }

    public func restoreExcludedEpisodes(listID: Int64) async throws -> Int {
        let count = try await database.restoreExcludedEpisodes(listID: listID)
        NotificationCenter.default.announce(EpisodeLibraryDidChange(), EpisodeListDidChange(listID: listID))
        return count
    }

    /// The first `limit` episodes of a list that pass `keep`, in its order, read a page at a
    /// time: for an action on "all of them" that mustn't hold the whole library in memory.
    /// With a `side`, only the episodes before or after one of its rows.
    public func episodes(
        in spec: EpisodeQuerySpec,
        limit: Int,
        side: ListSide? = nil,
        where keep: @Sendable (PodcastEpisode) -> Bool
    ) async throws -> [PodcastEpisode] {
        var kept: [PodcastEpisode] = []
        var passedAnchor = false
        /// Takes a page's episodes; false once there is nothing further to read for.
        func take(_ loaded: [PodcastEpisode]) -> Bool {
            for episode in loaded {
                switch side {
                case .above(let anchor)?:
                    if episode.id == anchor { return false }
                case .below(let anchor)?:
                    if !passedAnchor {
                        passedAnchor = episode.id == anchor
                        continue
                    }
                case nil:
                    break
                }
                if keep(episode) { kept.append(episode) }
                if kept.count >= limit { return false }
            }
            return true
        }
        guard spec.isPageable else {
            _ = take(try await loadEpisodes(spec))
            return kept
        }
        // A few rows wanted need no page of 500 decoded; `keep` may drop some, so more than asked.
        let pageSize = limit >= 125 ? 500 : max(limit * 4, 50)
        var page = EpisodeQuerySpec.Page(limit: pageSize)
        while true {
            var paged = spec
            paged.page = page
            let loaded = try await loadEpisodes(paged)
            guard take(loaded), loaded.count == pageSize, let last = loaded.last else { break }
            page = EpisodeQuerySpec.Page(limit: pageSize, offset: page.offset + pageSize, afterEpisodeID: last.id)
        }
        return kept
    }

    public func setPlayed(episodeID: Int64, isPlayed: Bool) async throws {
        try await database.setEpisodePlayed(episodeID: episodeID, isPlayed: isPlayed)
        if isPlayed {
            NotificationCenter.default.announce(EpisodeMarkedPlayed(episodeID: episodeID))
        } else {
            // Said, so a show's unplayed count follows a replay's mark, which lands after the
            // player's own update; and a rule may want it downloaded again.
            NotificationCenter.default.announce(EpisodeMarkedUnplayed(episodeID: episodeID))
            #if canImport(AVFoundation)
            await AutoDownloads.shared.libraryChanged()
            #endif
        }
    }

    public func resetListenState(episodeID: Int64) async throws {
        try await clearListenState(episodeID: episodeID)
        NotificationCenter.default.announce(EpisodeListenStateReset(episodeID: episodeID))
    }

    /// The reset alone, unannounced: for the player, clearing what its own pause just saved.
    func clearListenState(episodeID: Int64) async throws {
        try await database.resetEpisodeState(episodeID: episodeID)
    }

    public func resetCompletionCount(episodeID: Int64) async throws {
        try await database.resetEpisodeCompletionCount(episodeID: episodeID)
    }

    public func setEpisodeHidden(episodeID: Int64, isHidden: Bool) async throws {
        try await database.setEpisodeHidden(episodeID: episodeID, isHidden: isHidden)
    }

    public func setEpisodeSaved(episodeID: Int64, isSaved: Bool) async throws {
        try await database.setEpisodeSaved(episodeID: episodeID, isSaved: isSaved)
    }

    // MARK: Bookmarks

    /// A library episode's bookmarks, in time order; none for an audition.
    public func episodeBookmarks(episodeID: Int64) async throws -> [EpisodeBookmark] {
        guard episodeID > 0 else { return [] }
        return try await database.episodeBookmarks(episodeID: episodeID)
    }

    /// Saves a bookmark at `time` in a library episode: a new one, or the one already in that
    /// second. Throws `EpisodeBookmarkError.full` where it holds the most a save may add, and
    /// `.notInLibrary` for an episode with no row (`keepEpisode` makes one).
    public func saveEpisodeBookmark(episodeID: Int64, at time: Double, note: String = "", end: Double? = nil) async throws -> EpisodeBookmarkSave {
        let saved = try await database.saveEpisodeBookmark(episodeID: episodeID, at: time, note: note, end: end)
        if saved.previous != saved.bookmark { NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: episodeID)) }
        return saved
    }

    /// `saveEpisodeBookmark`'s bookmark.
    @discardableResult
    public func addEpisodeBookmark(episodeID: Int64, at time: Double, note: String = "", end: Double? = nil) async throws -> EpisodeBookmark {
        try await saveEpisodeBookmark(episodeID: episodeID, at: time, note: note, end: end).bookmark
    }

    /// Sets a bookmark's time, note and end as `bookmark` has them, where it is still kept; whether it was.
    @discardableResult
    public func updateEpisodeBookmark(_ bookmark: EpisodeBookmark) async throws -> Bool {
        let edited = try await database.updateEpisodeBookmark(bookmark)
        if edited { NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: bookmark.episodeID)) }
        return edited
    }

    /// Writes `bookmark` back as it was, kept or not: an Undo. Never refused for the count.
    public func restoreEpisodeBookmark(_ bookmark: EpisodeBookmark) async throws {
        try await database.restoreEpisodeBookmark(bookmark)
        try? await database.forgetRecentlyDeletedBookmark(bookmarkID: bookmark.id)
        NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: bookmark.episodeID))
    }

    /// A reader's delete goes to Recently Deleted for 30 days; `keeping: false` for taking
    /// back a bookmark just saved.
    public func removeEpisodeBookmark(_ bookmark: EpisodeBookmark, keeping: Bool = true) async throws {
        try await database.removeEpisodeBookmark(bookmark, keeping: keeping)
        NotificationCenter.default.announce(EpisodeBookmarksDidChange(episodeID: bookmark.episodeID))
    }

    /// Every bookmark with what it is kept in, the most recently written first: of the episodes
    /// `list` holds where one is given (its settings and find as saved, hidden ones too), and
    /// only those whose note, episode title or show name hold `words` where there are any.
    public func bookmarkEntries(in list: EpisodeList? = nil, matching words: String = "") async throws -> [BookmarkEntry] {
        var episodeIDs: Set<Int64>?
        if let list {
            episodeIDs = Set(try await database.loadEpisodes(Self.bookmarksSpec(of: list)).map(\.id))
        }
        let entries = try await database.bookmarkEntries(episodeIDs: episodeIDs)
        let query = EpisodeSearchQuery.parse(words)
        guard !query.isEmpty || query.matchesNothing else { return entries }
        return entries.filter { $0.matches(query) }
    }

    /// How many bookmarks `list`'s episodes hold and how many have a note, counted by the
    /// database: the same episodes `bookmarkEntries(in:)` reads for the list.
    public func bookmarkCount(in list: EpisodeList) async throws -> BookmarkCount {
        try await database.bookmarkCount(Self.bookmarksSpec(of: list))
    }

    /// The query for a list's bookmarked episodes: its settings and find as saved, hidden ones too.
    static func bookmarksSpec(of list: EpisodeList) -> EpisodeQuerySpec {
        var spec = list.querySpec
        spec.settings.bookmarksOnly = true
        spec.settings.showHidden = true
        if spec.settings.sort == .random { spec.settings.sort = .newestFirst }
        return spec
    }

    /// The bookmarks in the episodes of any of `lists` (a group's), matching `words`: Bookmarks in
    /// <group>. Each episode once, however many of the lists hold it.
    public func bookmarkEntries(inLists lists: [EpisodeList], matching words: String = "") async throws -> [BookmarkEntry] {
        var episodeIDs = Set<Int64>()
        for list in lists {
            episodeIDs.formUnion(try await database.loadEpisodes(Self.bookmarksSpec(of: list)).map(\.id))
        }
        let entries = try await database.bookmarkEntries(episodeIDs: episodeIDs)
        let query = EpisodeSearchQuery.parse(words)
        guard !query.isEmpty || query.matchesNothing else { return entries }
        return entries.filter { $0.matches(query) }
    }

    /// The bookmarks whose note holds `text`'s words, the most recently written first: My
    /// Library's search.
    public func searchBookmarks(text: String) async throws -> [BookmarkEntry] {
        let query = EpisodeSearchQuery.parse(text)
        guard !query.isEmpty else { return [] }
        return try await database.bookmarkEntries().filter { $0.noteMatches(query) }
    }

    func downloadEpisode(
        episodeID: Int64,
        automatic: AutomaticDownloadNetwork? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> PodcastEpisode {
        guard let episode = try await loadEpisode(episodeID: episodeID) else {
            throw PodcastRepositoryError.episodeNotFound
        }

        if let download = episode.download,
           FileManager.default.fileExists(atPath: download.localFileURL.path)
        {
            onProgress?(1)
            return episode
        }

        #if canImport(AVFoundation)
        // Saved whole as it streamed: it's downloaded already.
        if let cached = EpisodeStreamCache.fileURL(for: episodeID, in: database.streamCacheDirectory),
           let adopted = try? await adoptStreamCacheFile(cached, episodeID: episodeID) {
            onProgress?(1)
            return adopted
        }
        #endif

        guard let sourceURL = Self.episodeDownloadSourceURL(from: episode.audioURL) else {
            throw PodcastRepositoryError.unsupportedEpisodeAudioURL
        }

        let directoryURL = try EpisodeDownloadStorage.downloadsDirectoryURL()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let localFilename = EpisodeDownloadStorage.makeFilename(episodeID: episodeID, sourceURL: sourceURL)
        let destinationURL = directoryURL.appendingPathComponent(localFilename, isDirectory: false)

        let byteCount: Int64
        do {
            if sourceURL.isFileURL {
                byteCount = try Self.copyDownloadedFile(from: sourceURL, to: destinationURL)
                onProgress?(1)
            } else {
                #if canImport(AVFoundation)
                // On the background session, so it carries on if the app is suspended; the
                // session puts the file at `localFilename` itself.
                byteCount = try await EpisodeDownloadSession.shared.download(
                    from: sourceURL,
                    info: EpisodeDownloadTaskInfo(
                        episodeID: episodeID,
                        originalAudioURL: episode.audioURL,
                        localFilename: localFilename
                    ),
                    automatic: automatic,
                    onProgress: onProgress
                )
                #else
                // No background session here: fetched in this process, straight to its file.
                byteCount = try await EpisodeFileDownload.fetch(sourceURL, to: destinationURL).byteCount
                #endif
                onProgress?(1)
            }
        } catch is CancellationError {
            Self.removeDownloadedFile(url: destinationURL)
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            Self.removeDownloadedFile(url: destinationURL)
            throw error
        } catch {
            Self.removeDownloadedFile(url: destinationURL)
            throw PodcastRepositoryError.episodeDownloadFailed
        }

        return try await recordDownload(
            episodeID: episodeID,
            originalAudioURL: episode.audioURL,
            localFilename: localFilename,
            byteCount: byteCount,
            downloadedAt: Date()
        )
    }

    /// Makes a file `EpisodeStreamCache` saved the episode's download. Linked, not moved: the
    /// player may be playing the cached file, and the cache clears its own name for it in time
    /// without touching the download's.
    func adoptStreamCacheFile(_ fileURL: URL, episodeID: Int64) async throws -> PodcastEpisode {
        guard let episode = try await database.loadEpisode(episodeID: episodeID) else {
            throw PodcastRepositoryError.episodeNotFound
        }
        let directoryURL = try EpisodeDownloadStorage.downloadsDirectoryURL()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let localFilename = EpisodeDownloadStorage.makeFilename(episodeID: episodeID, sourceURL: fileURL)
        let destinationURL = directoryURL.appendingPathComponent(localFilename, isDirectory: false)
        try FileManager.default.linkItem(at: fileURL, to: destinationURL)
        let byteCount = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? NSNumber)?.int64Value
        return try await recordDownload(
            episodeID: episodeID,
            originalAudioURL: episode.audioURL,
            localFilename: localFilename,
            byteCount: byteCount,
            downloadedAt: Date()
        )
    }

    /// Records a download whose file is already in place under `localFilename`, replacing (and
    /// deleting) any earlier download of the episode.
    private func recordDownload(
        episodeID: Int64,
        originalAudioURL: String,
        localFilename: String,
        byteCount: Int64?,
        downloadedAt: Date
    ) async throws -> PodcastEpisode {
        guard let fileURL = EpisodeDownloadStorage.localFileURL(filename: localFilename) else {
            throw PodcastRepositoryError.episodeDownloadFailed
        }
        Self.excludeFromBackup(fileURL)
        let existingRecord = try await database.episodeDownloadRecord(episodeID: episodeID)

        do {
            try await database.saveEpisodeDownload(
                episodeID: episodeID,
                originalAudioURL: originalAudioURL,
                localFilename: localFilename,
                downloadedAt: downloadedAt,
                byteCount: byteCount
            )
        } catch {
            Self.removeDownloadedFile(url: fileURL)
            throw error
        }
        if let existingRecord, existingRecord.localFilename != localFilename {
            Self.removeDownloadedFile(filename: existingRecord.localFilename)
        }

        guard let updated = try await loadEpisode(episodeID: episodeID) else {
            throw PodcastRepositoryError.episodeNotFound
        }
        return updated
    }

    #if canImport(AVFoundation)
    /// Records a download that finished while the app was suspended or not running, whose file
    /// the session has already put in place. Nil when it failed, or its episode is gone (the
    /// file is removed then).
    func recordDetachedDownload(_ download: DetachedEpisodeDownload) async -> PodcastEpisode? {
        let info = download.info
        guard let byteCount = download.byteCount,
              let fileURL = EpisodeDownloadStorage.localFileURL(filename: info.localFilename),
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            return nil
        }
        guard (try? await loadEpisode(episodeID: info.episodeID)) ?? nil != nil else {
            Self.removeDownloadedFile(url: fileURL)
            return nil
        }
        return try? await recordDownload(
            episodeID: info.episodeID,
            originalAudioURL: info.originalAudioURL,
            localFilename: info.localFilename,
            byteCount: byteCount,
            downloadedAt: Date()
        )
    }
    #endif

    // Removes download rows whose backing file is missing on disk. Runs
    // off the list-query hot path so episode list decoding can skip the
    // per-row `fileExists` check.
    public func reconcileEpisodeDownloads() async {
        let records: [(episodeID: Int64, localFilename: String)]
        do {
            records = try await database.loadAllEpisodeDownloadRecords()
        } catch {
            return
        }

        for record in records {
            guard let url = EpisodeDownloadStorage.localFileURL(filename: record.localFilename) else {
                continue
            }
            if !FileManager.default.fileExists(atPath: url.path) {
                try? await database.deleteEpisodeDownload(episodeID: record.episodeID)
            }
        }

        if let directory = try? EpisodeDownloadStorage.downloadsDirectoryURL() {
            await sweepUnrecordedDownloadFiles(in: directory)
        }
    }

    /// Deals with files in the downloads directory that no record points to — left by a
    /// download whose record was never written (the app died between the file landing and the
    /// save), or by two downloads of one episode racing, which older builds allowed. Files are
    /// named for their episode, so one whose episode has no download is adopted as it; any other
    /// is deleted. Files newer than `cutoff` are left alone: a download in this process may have
    /// placed one and not saved its record yet. Only audio that plays is adopted
    /// (`isPlayableAudio`): an empty or partial file, adopted, played as "Operation Stopped" with
    /// no stream to fall back to.
    func sweepUnrecordedDownloadFiles(
        in directory: URL,
        olderThan cutoff: Date = Date().addingTimeInterval(-10 * 60),
        isPlayableAudio: @Sendable (URL) async -> Bool = PodcastRepository.isPlayableAudioFile,
        audioDuration: @Sendable (URL) async -> TimeInterval? = PodcastRepository.audioFileDuration
    ) async {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path),
              let records = try? await database.loadAllEpisodeDownloadRecords()
        else {
            return
        }
        let recordedFilenames = Set(records.map(\.localFilename))
        var downloadedEpisodeIDs = Set(records.map(\.episodeID))

        for name in names.sorted() where !recordedFilenames.contains(name) {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let modified = attributes[.modificationDate] as? Date,
                  modified < cutoff
            else {
                continue
            }

            if let episodeID = EpisodeDownloadStorage.episodeID(fromFilename: name),
               !downloadedEpisodeIDs.contains(episodeID),
               ((attributes[.size] as? NSNumber)?.int64Value ?? 0) > 0,
               await isPlayableAudio(url),
               let episode = try? await database.loadEpisode(episodeID: episodeID),
               await Self.isPlausibleDownload(of: episode, fileDuration: audioDuration(url)),
               (try? await database.saveEpisodeDownload(
                   episodeID: episodeID,
                   originalAudioURL: episode.audioURL,
                   localFilename: name,
                   downloadedAt: modified,
                   byteCount: (attributes[.size] as? NSNumber)?.int64Value
               )) != nil
            {
                downloadedEpisodeIDs.insert(episodeID)
                continue
            }
            Self.removeDownloadedFile(url: url)
        }
    }

    nonisolated static func audioFileDuration(_ url: URL) async -> TimeInterval? {
        #if canImport(AVFoundation)
        guard let duration = try? await AVURLAsset(url: url).load(.duration).seconds, duration.isFinite else {
            return nil
        }
        return duration
        #else
        return nil
        #endif
    }

    /// A file is named for an episode id and nothing else, and ids are only this library's: after
    /// a restore, or a library replaced under the files, the id may be another episode's. Where
    /// both lengths are known, a file far from its episode's isn't adopted as its download.
    nonisolated static func isPlausibleDownload(of episode: PodcastEpisode, fileDuration: TimeInterval?) -> Bool {
        let expected: TimeInterval? = episode.duration
        guard let fileDuration, fileDuration > 0, let expected, expected > 0 else { return true }
        return abs(fileDuration - expected) <= max(120, expected * 0.1)
    }

    /// Whether AVFoundation can play the file and finds it has a length.
    public nonisolated static func isPlayableAudioFile(_ url: URL) async -> Bool {
        #if canImport(AVFoundation)
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let duration = try? await asset.load(.duration).seconds
        else { return false }
        return duration.isFinite && duration > 0
        #else
        // Nothing here reads audio: a file with something in it is taken as it is.
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return size > 0
        #endif
    }

    /// Whether the publisher has pulled this episode from its feed since it was first fetched.
    public func isEpisodeRemovedFromFeed(episodeID: Int64) async -> Bool {
        (try? await database.isEpisodeRemovedFromFeed(episodeID: episodeID)) ?? false
    }

    func deleteEpisodeDownload(episodeID: Int64) async throws -> PodcastEpisode? {
        if let existingRecord = try await database.episodeDownloadRecord(episodeID: episodeID) {
            Self.removeDownloadedFile(filename: existingRecord.localFilename)
        }

        try await database.deleteEpisodeDownload(episodeID: episodeID)
        // One a rule downloaded, removed by anything but the rules, isn't fetched again.
        try? await database.skipAutoDownloadIfMarked(episodeID: episodeID)
        return try await loadEpisode(episodeID: episodeID)
    }

    private nonisolated static func episodeDownloadSourceURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            return nil
        }

        if url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }

        return url
    }

    private nonisolated static func copyDownloadedFile(from sourceURL: URL, to destinationURL: URL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw PodcastRepositoryError.episodeDownloadFailed
        }

        removeDownloadedFile(url: destinationURL)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return fileSize(at: destinationURL)
    }

    private nonisolated static func removeDownloadedFile(filename: String) {
        guard let url = EpisodeDownloadStorage.localFileURL(filename: filename) else {
            return
        }

        removeDownloadedFile(url: url)
    }

    private nonisolated static func removeDownloadedFile(url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value) ?? 0
    }

    private nonisolated static func excludeFromBackup(_ url: URL) {
        var localURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? localURL.setResourceValues(resourceValues)
    }

    /// The network `FeedLoader`: a plain fetch and parse, for previewing a show before
    /// following. Following, importing and refreshing go through `fetchFeedIfChanged`, which
    /// also keeps what the response said about the feed's version.
    nonisolated static func parseFeed(
        at url: URL,
        cachePolicy: URLRequest.CachePolicy = .returnCacheDataElseLoad
    ) async throws -> ParsedFeed {
        let request = URLRequest(
            url: url,
            cachePolicy: cachePolicy,
            timeoutInterval: feedFetchDeadline
        )

        let (data, response) = try await fetchFeedBody(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PodcastRepositoryError.feedLoadFailed
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw httpFailure(status: http.statusCode)
        }

        return try RSSFeedParser.parse(data: data, sourceURL: url)
    }

    /// A refresh's fetch. Sends the validators the last fetch got back, so a server that keeps
    /// them answers an unchanged feed with a 304 and no body; for one that doesn't, an identical
    /// body is caught by its hash before it's parsed. Either way nothing is parsed or written.
    nonisolated static func fetchFeedIfChanged(
        at url: URL,
        since previous: FeedFreshness?,
        cachePolicy: URLRequest.CachePolicy = .reloadIgnoringLocalCacheData,
        keeping keep: (@Sendable (URL, Data, ParsedFeed) -> Void)? = nil
    ) async throws -> FeedFetchOutcome {
        var request = URLRequest(
            url: url,
            cachePolicy: cachePolicy,
            timeoutInterval: feedFetchDeadline
        )
        if let etag = previous?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = previous?.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let (data, response) = try await fetchFeedBody(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw PodcastRepositoryError.feedLoadFailed
        }
        if http.statusCode == 304, let previous {
            return .unchanged(previous)
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            throw httpFailure(status: http.statusCode)
        }

        let freshness = FeedFreshness(
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            contentHash: FeedFreshness.hash(of: data)
        )
        if let previousHash = previous?.contentHash, previousHash == freshness.contentHash {
            return .unchanged(freshness)
        }
        let feed = try RSSFeedParser.parse(data: data, sourceURL: url)
        keep?(url, data, feed)
        return .changed(feed, freshness)
    }

    /// Past this a reply is a mistake or an attack. Most real feeds run to a few MB, but the
    /// biggest seen (about 30 MB) came within 10% of the old 32 MB,
    /// so it's doubled. A broken feed is repaired as text, several copies at once, so a feed near
    /// the cap can briefly take about a gigabyte.
    nonisolated static let maxFeedBytes = 64 * 1024 * 1024

    /// How long one feed gets, all told, before it counts as failed. A request's own timeout only
    /// measures silence, so a server trickling a byte a minute never timed out; and a dead host
    /// held one of a refresh's few fetch slots for a full minute.
    nonisolated static let feedFetchDeadline: TimeInterval = 30

    nonisolated static func httpFailure(status: Int) -> PodcastRepositoryError {
        status == 404 || status == 410 ? .feedNotFound : .feedServerError
    }

    private nonisolated static func fetchFeedBody(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await CappedFetch.data(for: request, limit: maxFeedBytes, deadline: feedFetchDeadline)
        } catch is CappedFetch.TooLarge {
            throw PodcastRepositoryError.feedTooLarge
        } catch is CappedFetch.Compressed {
            throw PodcastRepositoryError.feedLoadFailed
        } catch is CappedFetch.RedirectRefused {
            throw PodcastRepositoryError.feedRedirectBlocked
        }
    }
}

/// A fetch that gives up once the body passes `limit` bytes. URLSession undoes gzip itself, a
/// whole network read at a time and ahead of what it hands over, and says only how much it
/// inflated, so a count of the body can't stop a small compressed reply unpacking into
/// gigabytes. So a fetch asks for its body uncompressed, and one that comes compressed anyway
/// is refused at its response, before any of its body is handed over (`Compressed`), and its
/// host is not asked again for a while (`CompressedHosts`).
public enum CappedFetch: Sendable {
    struct TooLarge: Error, Sendable {
        init() {}
    }
    /// A body that came compressed though it was asked for plain.
    struct Compressed: Error, Sendable {
        init() {}
    }
    /// A redirect `RedirectPolicy` turned down.
    struct RedirectRefused: Error, Sendable {
        init() {}
    }
    /// A link by a public name that DNS points into the local network.
    struct PrivateHost: Error, Sendable {
        init() {}
    }

    /// What is fetched.
    public enum Kind: Sendable {
        /// A feed or a directory's answer.
        case standard
        /// A file a feed links to beside its audio: chapters, a transcript, artwork. Its host's
        /// name is looked up first, and refused where it leads into the local network.
        case linked
    }

    /// The most a cover may be. Publishers post them as made: one real feed's run to 27 MB,
    /// 3000 pt PNGs, and a cap at 20 left those episodes with no art.
    public static let artworkLimit = 64 * 1024 * 1024

    /// For what the reader typed into a directory's search: answers aren't written to the
    /// URL cache on disk, where the shared session left each query's address, and no cookie
    /// is taken or sent.
    static let unkept: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        #if canImport(Darwin)
        return URLSession(configuration: configuration)
        #else
        return TaskDelegateRouter.session(configuration)
        #endif
    }()

    /// Hosts that answered with a compressed body a moment ago, and until when each is not
    /// asked again. Apple's networking unpacks the first of such a body before a delegate hears
    /// of the reply, tens of megabytes of it, and the allocator keeps those blocks once freed:
    /// refused one by one, a run of them from one host still added up. So after one, the host
    /// is left alone for a while, and a run costs only the fetches already under way.
    enum CompressedHosts {
        static let rest: TimeInterval = 30
        private static let until = OSAllocatedUnfairLock(initialState: [String: Date]())

        static func key(_ url: URL?) -> String? {
            guard let host = url?.host()?.lowercased() else { return nil }
            return url?.port.map { "\(host):\($0)" } ?? host
        }

        static func note(_ url: URL?, now: Date = Date()) {
            guard let key = key(url) else { return }
            until.withLock { $0[key] = now.addingTimeInterval(rest) }
        }

        static func isResting(_ url: URL?, now: Date = Date()) -> Bool {
            guard let key = key(url) else { return false }
            return until.withLock { hosts in
                guard let end = hosts[key] else { return false }
                if end <= now {
                    hosts[key] = nil
                    return false
                }
                return true
            }
        }

        static func forgetAll() {
            until.withLock { $0.removeAll() }
        }
    }

    /// `deadline`, when given, bounds the whole fetch, failing it as timed out.
    public static func data(
        for request: URLRequest,
        limit: Int,
        deadline: TimeInterval? = nil,
        session: URLSession = .shared,
        kind: Kind = .standard
    ) async throws -> (Data, URLResponse) {
        if kind == .linked, let host = request.url?.host(), await PrivateAddress.resolvesPrivately(host: host) {
            throw PrivateHost()
        }
        guard !CompressedHosts.isResting(request.url) else {
            throw Compressed()
        }
        var request = request
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        #if !canImport(Darwin)
        // Apple's networking names the host app by itself; the open one names its HTTP
        // library, which some podcast hosts turn away.
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(PodcastIndexSearchService.userAgent, forHTTPHeaderField: "User-Agent")
        }
        #endif
        let delegate = CappedFetchDelegate(limit: limit, checksRedirectHosts: kind == .linked)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                #if canImport(Darwin)
                let task = session.dataTask(with: request)
                task.delegate = delegate
                #else
                // A task's own delegate is never called here: the fetch goes by a session
                // that hands its calls on. A caller's own session is used as it is.
                let task = (session === URLSession.shared ? TaskDelegateRouter.standard : session).dataTask(with: request)
                TaskDelegateRouter.shared.attach(delegate, to: task)
                #endif
                delegate.start(task, continuation: continuation)
                if let deadline {
                    DispatchQueue.global().asyncAfter(deadline: .now() + deadline) { [weak delegate] in
                        delegate?.timeOut()
                    }
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

/// Collects one task's body and finishes it exactly once: at completion, or as soon as the
/// body passes the limit.
private final class CappedFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var body = Data()
    private var response: URLResponse?
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var isCancelled = false
    private let checksRedirectHosts: Bool

    init(limit: Int, checksRedirectHosts: Bool) {
        self.limit = limit
        self.checksRedirectHosts = checksRedirectHosts
    }

    func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        lock.lock()
        // Cancelled before the task existed: never start it.
        if isCancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
    }

    /// Past the fetch's deadline: fails it as timed out, if it hasn't finished.
    func timeOut() {
        finish(.failure(URLError(.timedOut)))
        lock.lock()
        let task = task
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        // A declared length past the limit fails before any body arrives.
        if response.expectedContentLength > Int64(limit) {
            finish(.failure(CappedFetch.TooLarge()))
            completionHandler(.cancel)
            return
        }
        let encoding = ((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding") ?? "")
            .trimmingCharacters(in: .whitespaces).lowercased()
        // Asked for plain bytes and answered with compressed ones: refused here, before any of
        // the body is handed over or unpacked. A reply with no body (an unchanged feed's 304)
        // may still name an encoding.
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if !encoding.isEmpty, encoding != "identity", status != 304, status != 204 {
            CappedFetch.CompressedHosts.note(response.url)
            finish(.failure(CappedFetch.Compressed()))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = response
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard RedirectPolicy.allows(from: response.url, to: request.url) else {
            // Fail outright rather than hand back the 3xx, so no caller mistakes it for a reply.
            finish(.failure(CappedFetch.RedirectRefused()))
            completionHandler(nil)
            task.cancel()
            return
        }
        guard checksRedirectHosts, let host = request.url?.host() else {
            completionHandler(request)
            return
        }
        // Each hop's name is looked up as the first was, so a redirect can't lead in either.
        // URLSession waits on the handler, which is called once, from the lookup's task.
        nonisolated(unsafe) let proceed = completionHandler
        let request = request
        let task = task
        Task {
            if await PrivateAddress.resolvesPrivately(host: host) {
                self.finish(.failure(CappedFetch.PrivateHost()))
                proceed(nil)
                task.cancel()
            } else {
                proceed(request)
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            return
        }
        body.append(data)
        let isTooLarge = body.count > limit
        if isTooLarge {
            body = Data()
        }
        lock.unlock()
        if isTooLarge {
            finish(.failure(CappedFetch.TooLarge()))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Result<(Data, URLResponse), Error>
        if let error {
            result = .failure(error)
        } else if let response = response ?? task.response {
            result = .success((body, response))
        } else {
            result = .failure(URLError(.badServerResponse))
        }
        lock.unlock()
        finish(result)
    }

    private func finish(_ result: Result<(Data, URLResponse), Error>) {
        lock.lock()
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
