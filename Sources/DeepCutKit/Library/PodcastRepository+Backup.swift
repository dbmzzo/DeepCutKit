// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

// Backup, import and export: OPML, the listening-data and custom-list JSON
// envelopes, and the complete-library archive that bundles all three.
//
// Split out of PodcastRepository.swift, which had grown past 2,000 lines. This is
// the most separable quarter of it — nothing here serves a live library read or
// write; it only moves the library in and out of files. Same type, same actor
// isolation, same API; only the file boundary is new, matching the way
// PodcastDatabase is already divided across +Episodes, +Lists and +Shows.

extension PodcastRepository {
    /// Progress through an import, as feeds finish: how many are done, of how many.
    public typealias ImportProgress = @Sendable (_ completed: Int, _ total: Int) -> Void

    public func importShows(fromOPMLData data: Data, progress: ImportProgress? = nil) async throws -> OPMLImportResult {
        let outlines = try OPMLFeedListParser.feeds(from: data)
        guard !outlines.isEmpty else {
            throw PodcastRepositoryError.opmlContainsNoFeeds
        }
        return try await importShows(outlines, progress: progress)
    }

    /// `restoring`: a full backup's shows. One already in the library counts as present
    /// without a fetch, and nothing coming across is not a failure: what follows (listening
    /// data, lists) is restored all the same, and the shows that didn't come are reported.
    private func importShows(
        _ outlines: [OPMLFeedListParser.Outline],
        progress: ImportProgress?,
        restoring: Bool = false
    ) async throws -> OPMLImportResult {

        // Fetch + parse concurrently; the slow part is network I/O, so letting
        // URLSession multiplex is a real win for large OPML files. Then upsert
        // sequentially through the database actor.
        //
        // Bounded, and folded in as each one lands, for the reason given on
        // `refreshAllShows` — more so here, since an OPML file is however many
        // shows someone accumulated in another app, and parsing all of them at
        // once would hold every one of those feeds in memory at the same time.
        //
        // Every failure keeps its feed and a reason: a count alone left someone with a hundred
        // shows no way to tell which ones hadn't come across.
        var importedCount = 0
        var alreadyPresentCount = 0
        var failedFeeds: [OPMLImportResult.FailedFeed] = []

        // An outline whose address isn't a web address is settled before anything loads.
        var loadable = outlines.filter { FeedIdentity.url(fromTyped: $0.url) != nil }
        var settledHere = 0
        if restoring {
            var toFetch: [OPMLFeedListParser.Outline] = []
            for outline in loadable {
                let address = FeedIdentity.url(fromTyped: outline.url)?.absoluteString ?? outline.url
                if (try? await database.showID(feedURL: address)) != nil {
                    importedCount += 1
                    alreadyPresentCount += 1
                    settledHere += 1
                } else {
                    toFetch.append(outline)
                }
            }
            loadable = toFetch
        }
        for outline in outlines where FeedIdentity.url(fromTyped: outline.url) == nil {
            failedFeeds.append(.init(url: outline.url, title: outline.title, reason: String(localized: "Not a web address", bundle: .module)))
        }
        let total = outlines.count
        var completed = failedFeeds.count + settledHere
        progress?(completed, total)

        await withTaskGroup(of: (OPMLFeedListParser.Outline, Result<(feed: ParsedFeed, freshness: FeedFreshness?), Error>)?.self) { group in
            var nextTarget = 0

            func addNextTask() {
                guard nextTarget < loadable.count else {
                    return
                }
                let outline = loadable[nextTarget]
                nextTarget += 1
                group.addTask { [fetchFeed] in
                    guard let url = FeedIdentity.url(fromTyped: outline.url) else {
                        return nil
                    }
                    do {
                        return (outline, .success(try await Self.fetchWholeFeedRetryingOnce(at: url, using: fetchFeed)))
                    } catch {
                        return (outline, .failure(error))
                    }
                }
            }

            for _ in 0 ..< min(Self.feedRefreshConcurrency, loadable.count) {
                addNextTask()
            }

            while let result = await group.next() {
                addNextTask()
                guard let (outline, loaded) = result else { continue }
                completed += 1
                progress?(completed, total)

                switch loaded {
                case let .success(fetched):
                    let address = FeedIdentity.url(fromTyped: outline.url)?.absoluteString ?? outline.url
                    // Counted apart, so the summary says what was new rather than what was read.
                    let wasHere = (try? await database.showID(feedURL: address)) != nil
                    // A show already followed under another address (its guid, or where its
                    // feed moved) is here already.
                    if !wasHere, (try? await database.followedShow(sameAs: address, podcastGUID: fetched.feed.podcastGUID, title: fetched.feed.title)) != nil {
                        importedCount += 1
                        alreadyPresentCount += 1
                        continue
                    }
                    let keptBefore = try? await database.keptEpisodeGUIDs(feedURL: address)
                    if (try? await database.upsertFeed(feedURL: address, feed: fetched.feed, freshness: fetched.freshness)) != nil {
                        importedCount += 1
                        if wasHere { alreadyPresentCount += 1 }
                        // As following does. An import asks nothing, so a list that took what
                        // was kept of the show keeps only those episodes, not the whole show.
                        // The import stands without it.
                        try? await database.settleListsAfterFollow(feedURL: address, carrying: .keptEpisodes, kept: keptBefore)
                        try? await database.adoptKeptListeningSessions(feedURL: address)
                    } else {
                        failedFeeds.append(.init(url: outline.url, title: outline.title, reason: String(localized: "Couldn’t be saved", bundle: .module)))
                    }
                case let .failure(error):
                    failedFeeds.append(.init(url: outline.url, title: outline.title, reason: Self.feedFailureReason(error)))
                }
            }
        }

        guard importedCount > 0 || restoring else {
            throw PodcastRepositoryError.opmlImportFailed
        }

        buildSearchIndex()
        await logActivity(.showsImported(added: importedCount - alreadyPresentCount, failed: failedFeeds.count))
        return OPMLImportResult(importedCount: importedCount, failedFeeds: failedFeeds, alreadyPresentCount: alreadyPresentCount)
    }

    /// Why a feed didn't load, in a few words someone can act on.
    /// An import fetches many feeds at once on whatever link the listener has, so a feed that
    /// times out or drops its connection gets one more try before it's reported. A refresh
    /// doesn't retry: the next refresh will.
    nonisolated static func fetchWholeFeedRetryingOnce(
        at url: URL,
        using fetchFeed: FeedFetcher
    ) async throws -> (feed: ParsedFeed, freshness: FeedFreshness?) {
        do {
            return try await fetchWholeFeed(at: url, using: fetchFeed)
        } catch let error as URLError where isWorthRetrying(error) {
            try Task.checkCancellation()
            return try await fetchWholeFeed(at: url, using: fetchFeed)
        }
    }

    /// A slow or dropped connection, which can clear up; being offline won't by the next try.
    nonisolated static func isWorthRetrying(_ error: URLError) -> Bool {
        [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code)
    }

    nonisolated static func feedFailureReason(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return String(localized: "Took too long to load", bundle: .module)
            case .cannotFindHost, .dnsLookupFailed:
                return String(localized: "Server not found", bundle: .module)
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                return String(localized: "Couldn’t reach the server", bundle: .module)
            default:
                return String(localized: "Couldn’t be loaded", bundle: .module)
            }
        }
        if let repositoryError = error as? PodcastRepositoryError {
            switch repositoryError {
            case .feedLoadFailed: return String(localized: "The server returned an error", bundle: .module)
            case .feedNotFound: return String(localized: "Not found", bundle: .module, comment: "Why a feed didn't refresh: the server has no feed at that address.")
            case .feedServerError: return String(localized: "Server error", bundle: .module, comment: "Why a feed didn't refresh: the server answered with an error.")
            case .feedRedirectBlocked: return String(localized: "Points into local network", bundle: .module, comment: "Why a feed didn't refresh: it redirected to a device on the local network.")
            default: break
            }
        }
        if let repositoryError = error as? PodcastRepositoryError, repositoryError == .feedTooLarge {
            return String(localized: "Feed too large", bundle: .module)
        }
        if let parserError = error as? RSSFeedParserError {
            switch parserError {
            case .noEpisodes: return String(localized: "No episodes in the feed", bundle: .module)
            case .invalidFeed: return String(localized: "Not a feed \(EngineHost.name) can read", bundle: .module)
            }
        }
        if (error as NSError).domain == XMLParser.errorDomain {
            return String(localized: "Not a feed \(EngineHost.name) can read", bundle: .module)
        }
        return String(localized: "Couldn’t be loaded", bundle: .module)
    }

    public func exportShowsAsOPML() async throws -> String {
        let shows = try await database.loadShows()
        return OPMLFollowExporter.document(for: shows)
    }

    func exportListeningDataJSON() async throws -> Data {
        let envelope = try await makeListeningDataBackupEnvelope(exportedAt: Date())
        return try ListeningDataBackup.makeJSONEncoder().encode(envelope)
    }

    func exportLibraryListsJSON() async throws -> Data {
        let envelope = try await makeLibraryListsBackupEnvelope(exportedAt: Date())
        return try LibraryListsBackup.makeJSONEncoder().encode(envelope)
    }

    public func exportCompleteLibraryArchive() async throws -> Data {
        let exportedAt = Date()
        let shows = try await database.loadShows()
        let listeningData = try await makeListeningDataBackupEnvelope(exportedAt: exportedAt)
        let customLists = try await makeLibraryListsBackupEnvelope(exportedAt: exportedAt)

        let archive = try DeepCutLibraryArchive.makeArchive(entries: [
            DeepCutLibraryArchive.Entry(
                filename: DeepCutLibraryArchive.followsFilename,
                data: Data(OPMLFollowExporter.document(for: shows).utf8)
            ),
            DeepCutLibraryArchive.Entry(
                filename: DeepCutLibraryArchive.listeningDataFilename,
                data: try ListeningDataBackup.makeJSONEncoder().encode(listeningData)
            ),
            DeepCutLibraryArchive.Entry(
                filename: DeepCutLibraryArchive.customListsFilename,
                data: try LibraryListsBackup.makeJSONEncoder().encode(customLists)
            )
        ])
        await logActivity(.backupExported)
        return archive
    }

    private func makeListeningDataBackupEnvelope(exportedAt: Date) async throws -> ListeningDataBackup.Envelope {
        let episodeStates = try await database.loadListeningDataEpisodeStatesForExport()
        let sessions = try await database.loadListeningDataSessionsForExport()
        return ListeningDataBackup.Envelope(
            format: ListeningDataBackup.formatIdentifier,
            version: ListeningDataBackup.formatVersion,
            exportedAt: exportedAt,
            episodeStates: episodeStates,
            sessions: sessions,
            savedEpisodes: try await database.loadSavedEpisodeRefsForExport(),
            hiddenEpisodes: try await database.loadHiddenEpisodeRefsForExport(),
            bookmarks: try await database.loadBookmarksForExport()
        )
    }

    private func makeLibraryListsBackupEnvelope(exportedAt: Date) async throws -> LibraryListsBackup.Envelope {
        let savedLists = try await database.loadEpisodeLists()
        var episodeLists: [LibraryListsBackup.EpisodeListRow] = []
        episodeLists.reserveCapacity(savedLists.count)
        for list in savedLists {
            // Every show the list is limited to, not just the legacy single-show column: a list
            // made for two shows used to come back as a list of every show.
            var scopedFeedURLs: [String]?
            if let selectedShowIDs = list.selectedShowIDs {
                var urls: [String] = []
                for showID in selectedShowIDs.sorted() {
                    if let url = try await database.feedURL(forShowID: showID) {
                        urls.append(url)
                    }
                }
                scopedFeedURLs = urls
            }
            let sourceListTitles = list.selectedListIDs
                .compactMap { sourceID in
                    savedLists.first(where: { $0.id == sourceID })?.title
                }
                .sorted {
                    $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
                }

            var includedGUIDs: [String]?
            var excludedGUIDs: [String]?
            var shownGUIDs: [String]?
            var includedFeeds: [String]?
            var excludedFeeds: [String]?
            var shownFeeds: [String]?
            var saved: [LibraryListsBackup.HeldEpisode] = []
            if list.hasMemberOverlayRows {
                let ordered = try await database.orderedListMemberIDs(listID: list.id)
                let ids = Set(ordered.included + ordered.excluded)
                let guidByID = try await database.episodeGUIDs(forIDs: ids)
                let feedByID = try await database.episodeFeedURLs(forIDs: ids)
                // The members of shows that aren't followed go with what each is drawn from
                // (`heldEpisodes`), so a library without the show can hold them; the rest by
                // feed and GUID.
                let outside = Dictionary(
                    try await database.loadEpisodes(ids: ordered.included).filter { $0.previewFeedURL != nil }.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                // Each member with its feed, so the two lists stay in step.
                func members(_ ids: [Int64]) -> [(guid: String, feed: String)] {
                    ids.compactMap { id in outside[id] == nil ? guidByID[id].map { (guid: $0, feed: feedByID[id] ?? "") } : nil }
                }
                let included = members(ordered.included)
                let excluded = members(ordered.excluded)
                let shown = members(ordered.included.filter(list.shownEpisodeIDs.contains))
                includedGUIDs = included.isEmpty ? nil : included.map(\.guid)
                excludedGUIDs = excluded.isEmpty ? nil : excluded.map(\.guid)
                shownGUIDs = shown.isEmpty ? nil : shown.map(\.guid)
                includedFeeds = included.isEmpty ? nil : included.map(\.feed)
                excludedFeeds = excluded.isEmpty ? nil : excluded.map(\.feed)
                shownFeeds = shown.isEmpty ? nil : shown.map(\.feed)
                saved = ordered.included.compactMap { outside[$0] }.map { episode in
                    LibraryListsBackup.HeldEpisode(
                        feedURL: episode.previewFeedURL ?? "",
                        guid: episode.guid,
                        shown: list.shownEpisodeIDs.contains(episode.id) ? true : nil,
                        title: episode.title,
                        audioURL: episode.audioURL,
                        publishedAt: episode.publishedAt,
                        duration: episode.duration,
                        artworkURL: episode.episodeArtworkURL,
                        showTitle: episode.showTitle,
                        showArtworkURL: episode.showArtworkURL
                    )
                }
            }

            var row = LibraryListsBackup.EpisodeListRow(
                title: list.title,
                showFeedURL: scopedFeedURLs?.count == 1 ? scopedFeedURLs?.first : nil,
                sortOption: list.sortOption,
                filterOption: list.filterOption,
                downloadedOnly: list.downloadedOnly,
                savedOnly: list.savedOnly,
                showHidden: list.showHidden,
                searchText: list.searchText,
                randomSeed: list.randomSeed,
                sourceListTitles: sourceListTitles.isEmpty ? nil : sourceListTitles,
                includedEpisodeGUIDs: includedGUIDs,
                excludedEpisodeGUIDs: excludedGUIDs,
                shownEpisodeGUIDs: shownGUIDs,
                isSnapshot: list.isSnapshot,
                dateFilter: list.dateFilter == .any ? nil : list.dateFilter,
                lengthFilter: list.lengthFilter == .any ? nil : list.lengthFilter,
                showFeedURLs: scopedFeedURLs,
                icon: list.icon?.storageString,
                displayOrder: list.displayOrder,
                followedOnly: list.followedOnly ? true : nil,
                includesUnfollowed: list.includesUnfollowed ? true : nil,
                unfollowedShows: list.unfollowedShowKeys.isEmpty ? nil : list.unfollowedShowKeys.sorted(),
                libraryPreview: list.libraryPreview > 0 ? list.libraryPreview : nil,
                libraryCovers: list.libraryCovers ? true : nil,
                libraryCoverSize: list.libraryCoverSize == .small ? nil : list.libraryCoverSize.rawValue,
                libraryCollapsesFinished: list.libraryCollapsesFinished,
                transcriptOnly: list.transcriptOnly ? true : nil,
                bookmarksOnly: list.bookmarksOnly ? true : nil,
                seasonsOnly: list.seasonsOnly ? true : nil,
                season: list.season,
                heldEpisodes: saved.isEmpty ? nil : saved,
                groupID: list.groupID
            )
            row.includedEpisodeFeedURLs = includedFeeds
            row.excludedEpisodeFeedURLs = excludedFeeds
            row.shownEpisodeFeedURLs = shownFeeds
            episodeLists.append(row)
        }

        let libraryPreferences = try await database.allLibraryPreferences()
            .filter { !PodcastDatabase.libraryPrefsKeptOutOfBackups.contains($0.key) }
        let appPreferences = await MainActor.run { Self.appPreferencesForBackup() }

        return LibraryListsBackup.Envelope(
            format: LibraryListsBackup.formatIdentifier,
            version: LibraryListsBackup.formatVersion,
            exportedAt: exportedAt,
            episodeLists: episodeLists,
            libraryPreferences: libraryPreferences,
            appPreferences: appPreferences
        )
    }

    /// The preferences a backup carries: the ones that sync, which describe the reader rather
    /// than the device.
    @MainActor
    private static func appPreferencesForBackup(defaults: UserDefaults = EngineHost.defaults) -> [String: Data] {
        var values: [String: Data] = [:]
        for key in SyncedSettings.keys {
            guard let value = defaults.object(forKey: key),
                  let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            else { continue }
            values[key] = data
        }
        return values
    }

    /// Puts a backup's preferences in place: only the ones on the list, and only a switch, a
    /// number or a name, whatever the file holds.
    @MainActor
    private static func applyAppPreferences(_ preferences: [String: Data], defaults: UserDefaults = EngineHost.defaults) {
        for key in SyncedSettings.keys {
            guard let data = preferences[key], data.count <= 4_096,
                  let value = try? PropertyListSerialization.propertyList(from: data, format: nil),
                  value is String || value is NSNumber
            else { continue }
            defaults.set(value, forKey: key)
        }
    }

    func importLibraryLists(fromJSONData data: Data) async throws -> LibraryListsImportResult {
        let envelope = try Self.decodeLibraryListsEnvelope(data)
        // One transaction on the database's own executor: a backup that fails partway leaves the
        // lists as they were rather than half-imported, and nothing else writes in between.
        let result = try await database.transaction { database in
            try Self.importLibraryLists(envelope, into: database)
        }
        if let appPreferences = envelope.appPreferences {
            await MainActor.run { Self.applyAppPreferences(appPreferences) }
        }
        return result
    }

    private static func importLibraryLists(
        _ envelope: LibraryListsBackup.Envelope,
        into database: isolated PodcastDatabase
    ) throws -> LibraryListsImportResult {
        return try database.withSyncListWrites {
            var existingEpisodeLists = try database.loadEpisodeLists()
            // Rows match lists that were here before the import, each at most once. Two rows sharing
            // a name used to fold into one list — the second overwriting the first, which was lost —
            // and the app lets two lists share a name, so a real backup can hold such a pair. Matching
            // one-to-one keeps both, and importing the same backup again still adds nothing.
            let preexistingEpisodeListIDs = Set(existingEpisodeLists.map(\.id))
            var matchedEpisodeListIDs: Set<Int64> = []

            func sameTitle(_ title: String, _ trimmedTitle: String) -> Bool {
                title.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmedTitle) == .orderedSame
            }

            // Episode lists: match by title alone, as the import's confirmation promises — a list's
            // shows and sources are settings the backup brings, not part of which list it is.
            var importedEpisodeLists = 0
            var updatedEpisodeLists = 0
            var skippedEpisodeLists = 0
            var skippedLoopingSources = 0
            // Which list each row landed on, for wiring sources once every list exists.
            var listIDByRow: [Int: Int64] = [:]

            for (rowIndex, row) in envelope.episodeLists.enumerated() {
                let trimmedTitle = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedTitle.isEmpty else {
                    skippedEpisodeLists += 1
                    continue
                }

                let selectedShowIDs: Set<Int64>?
                if let feedURLs = row.scopedFeedURLs {
                    let resolved = Set(try feedURLs.compactMap { try database.showID(feedURL: $0) })
                    if !feedURLs.isEmpty, resolved.isEmpty {
                        // Limited to shows none of which are here.
                        skippedEpisodeLists += 1
                        continue
                    }
                    selectedShowIDs = resolved
                } else {
                    selectedShowIDs = nil
                }

                let existing = existingEpisodeLists.first(where: { list in
                    sameTitle(list.title, trimmedTitle)
                        && preexistingEpisodeListIDs.contains(list.id)
                        && !matchedEpisodeListIDs.contains(list.id)
                })

                // Sources are set in the pass below, once every list in the backup exists.
                let listID: Int64
                if let existing {
                    matchedEpisodeListIDs.insert(existing.id)
                    try database.updateEpisodeListQuery(
                        id: existing.id,
                        sort: row.sortOption,
                        filter: row.filterOption,
                        downloadedOnly: row.downloadedOnly,
                        savedOnly: row.savedOnly,
                        transcriptOnly: row.transcriptOnly ?? false,
                        bookmarksOnly: row.bookmarksOnly ?? false,
                        seasonsOnly: row.seasonsOnly ?? false,
                        season: row.season,
                        dateFilter: row.dateFilter ?? .any,
                        lengthFilter: row.lengthFilter ?? .any,
                        showHidden: row.showHidden,
                        searchText: row.searchTextIncludingKeyword,
                        randomSeed: row.randomSeed,
                        selectedShowIDs: selectedShowIDs,
                        selectedListIDs: []
                    )
                    listID = existing.id
                    updatedEpisodeLists += 1
                } else {
                    listID = try database.saveEpisodeList(
                        title: trimmedTitle,
                        showID: selectedShowIDs?.count == 1 ? selectedShowIDs?.first : nil,
                        selectedShowIDs: selectedShowIDs,
                        selectedListIDs: [],
                        sort: row.sortOption,
                        filter: row.filterOption,
                        downloadedOnly: row.downloadedOnly,
                        savedOnly: row.savedOnly,
                        transcriptOnly: row.transcriptOnly ?? false,
                        bookmarksOnly: row.bookmarksOnly ?? false,
                        seasonsOnly: row.seasonsOnly ?? false,
                        season: row.season,
                        dateFilter: row.dateFilter ?? .any,
                        lengthFilter: row.lengthFilter ?? .any,
                        showHidden: row.showHidden,
                        searchText: row.searchTextIncludingKeyword,
                        randomSeed: row.randomSeed
                    )
                    importedEpisodeLists += 1
                }
                if let icon = ListIcon(storageString: row.icon) {
                    try database.updateEpisodeListIcon(id: listID, icon: icon)
                }
                if let followedOnly = row.followedOnly {
                    try database.updateEpisodeListFollowedOnly(id: listID, followedOnly: followedOnly)
                }
                if let includes = row.includesUnfollowed {
                    try database.updateEpisodeListIncludesUnfollowed(id: listID, includes: includes)
                }
                if let shows = row.unfollowedShows {
                    try database.updateEpisodeListUnfollowedShows(id: listID, keys: Set(shows))
                }
                // From a backup made while a list could be filtered to Up Next: dealt with below.
                if row.queuedOnly == true {
                    try database.markEpisodeListFilteredToUpNext(listID: listID)
                }
                if let libraryPreview = row.libraryPreview {
                    try database.updateEpisodeListLibraryPreview(id: listID, amount: libraryPreview)
                }
                if row.libraryCovers != nil || row.libraryCoverSize != nil {
                    try database.updateEpisodeListLibraryCovers(
                        id: listID,
                        covers: row.libraryCovers ?? false,
                        size: row.libraryCoverSize.flatMap(LibraryCoverSize.init(rawValue:)) ?? .small
                    )
                }
                if let collapses = row.libraryCollapsesFinished {
                    try database.updateEpisodeListCollapsesFinished(id: listID, collapses: collapses)
                }
                if let displayOrder = row.displayOrder, (0 ... 100_000).contains(displayOrder) {
                    try database.updateEpisodeListDisplayOrder(id: listID, displayOrder: displayOrder)
                }
                // Its group: the group itself comes with the library's preferences, below.
                if let group = row.groupID, group.count <= 64 {
                    try database.setListGroup(listID: listID, groupID: group, checkingGroup: false)
                }
                try applyImportedMembership(
                    row: row,
                    listID: listID,
                    selectedShowIDs: selectedShowIDs,
                    in: database
                )
                listIDByRow[rowIndex] = listID
            }

            existingEpisodeLists = try database.loadEpisodeLists()
            // A source names a list by title: the one this backup's row of that title landed on,
            // else a list already here.
            var listIDByBackupTitle: [String: Int64] = [:]
            for (rowIndex, row) in envelope.episodeLists.enumerated() {
                guard let listID = listIDByRow[rowIndex] else { continue }
                let key = row.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if listIDByBackupTitle[key] == nil {
                    listIDByBackupTitle[key] = listID
                }
            }
            for (rowIndex, row) in envelope.episodeLists.enumerated() {
                let sourceTitles = row.sourceListTitles ?? []
                guard !sourceTitles.isEmpty,
                      let targetID = listIDByRow[rowIndex],
                      let target = existingEpisodeLists.first(where: { $0.id == targetID })
                else {
                    continue
                }

                let wantedListIDs = Set(sourceTitles.compactMap { title -> Int64? in
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return listIDByBackupTitle[trimmed.lowercased()]
                        ?? existingEpisodeLists.first { sameTitle($0.title, trimmed) }?.id
                }).filter { $0 != target.id }
                // A source that would make a loop is left out on its own. Sources resolve by title,
                // so two lists of one name could make one, and it used to abort every list's import.
                var selectedListIDs = Set<Int64>()
                for childID in wantedListIDs {
                    if try database.episodeListSourceWouldLoop(parentID: target.id, childID: childID) {
                        skippedLoopingSources += 1
                    } else {
                        selectedListIDs.insert(childID)
                    }
                }

                try database.updateEpisodeListQuery(
                    id: target.id,
                    sort: target.sortOption,
                    filter: target.filterOption,
                    downloadedOnly: target.downloadedOnly,
                    savedOnly: target.savedOnly,
                    transcriptOnly: target.transcriptOnly,
                    bookmarksOnly: target.bookmarksOnly,
                    seasonsOnly: target.seasonsOnly,
                    season: target.season,
                    dateFilter: target.dateFilter,
                    lengthFilter: target.lengthFilter,
                    showHidden: target.showHidden,
                    searchText: target.searchText,
                    randomSeed: target.randomSeed,
                    selectedShowIDs: target.selectedShowIDs,
                    selectedListIDs: selectedListIDs
                )
            }

            // And the library's own preferences, a bounded number of short strings.
            for (key, value) in (envelope.libraryPreferences ?? [:]).prefix(200)
            where key.count <= 200 && value.count <= 10_000 && !PodcastDatabase.libraryPrefsKeptOutOfBackups.contains(key) {
                try database.saveLibraryPreference(key: key, value: value)
            }
            // A list the backup had filtered to Up Next, which a list can no longer be.
            try database.retireUpNextLists()

            return LibraryListsImportResult(
                importedEpisodeLists: importedEpisodeLists,
                updatedEpisodeLists: updatedEpisodeLists,
                skippedEpisodeLists: skippedEpisodeLists,
                skippedLoopingSources: skippedLoopingSources,
                unreadableLists: envelope.unreadableListCount
            )
        }
    }

    /// Resolves a v3 backup row's GUID-based membership overlay against the local library and
    /// writes it to the list, replacing any prior members so re-import is idempotent. GUIDs that
    /// don't resolve locally (episode not present) are dropped. No-op for v2 rows (nil overlay).
    private static func applyImportedMembership(
        row: LibraryListsBackup.EpisodeListRow,
        listID: Int64,
        selectedShowIDs: Set<Int64>?,
        in database: isolated PodcastDatabase
    ) throws {
        try applyImportedLibraryMembers(row: row, listID: listID, selectedShowIDs: selectedShowIDs, in: database)
        // After those: the episodes held from shows that aren't followed, each with what it
        // is drawn from, so its row is made here if this library has none. They come after
        // the rest: a backup keeps each kind's order, not how the two ran together. A failure
        // here fails the import, which rolls back, rather than leaving a list short of its
        // members.
        for saved in row.heldEpisodes ?? [] where !saved.feedURL.isEmpty {
            let episode = EphemeralPreviewEpisode.make(
                feedURL: saved.feedURL, guid: saved.guid, title: saved.title,
                showTitle: saved.showTitle ?? "", episodeDescription: "", audioURL: saved.audioURL,
                publishedAt: saved.publishedAt ?? .distantPast, duration: saved.duration,
                episodeArtworkURL: saved.artworkURL, showArtworkURL: saved.showArtworkURL, resumePosition: 0
            )
            _ = try database.addHeldEpisode(episode, feedURL: saved.feedURL, toList: listID, shown: saved.shown == true)
        }
    }

    private static func applyImportedLibraryMembers(
        row: LibraryListsBackup.EpisodeListRow,
        listID: Int64,
        selectedShowIDs: Set<Int64>?,
        in database: isolated PodcastDatabase
    ) throws {
        let includedGUIDs = row.includedEpisodeGUIDs ?? []
        let excludedGUIDs = row.excludedEpisodeGUIDs ?? []
        guard !includedGUIDs.isEmpty || !excludedGUIDs.isEmpty else {
            // Nothing to set; clear any stale members from a prior import of this list.
            try database.setEpisodeListMembers(listID: listID, orderedIncludedEpisodeIDs: [], excludedEpisodeIDs: [])
            // A frozen list emptied of its members is still frozen: read as a plain list it
            // would hold the whole library.
            try database.setEpisodeListIsSnapshot(listID: listID, isSnapshot: row.isSnapshot ?? false)
            return
        }

        // GUIDs are unique only per show, so prefer the list's own shows and drop a genuinely
        // ambiguous match rather than attaching the member to another show's episode.
        let idByGUID = try database.episodeIDs(
            forGUIDs: includedGUIDs + excludedGUIDs,
            preferringShowIDs: selectedShowIDs
        )
        // A member that came with its feed is found by both, so a GUID two shows share names
        // the right one; a feed not found here (it moved, or an older backup) goes by GUID.
        func resolve(_ guids: [String], feeds: [String]?) throws -> [Int64] {
            let feeds = feeds?.count == guids.count ? feeds : nil
            return try guids.enumerated().compactMap { index, guid in
                if let feed = feeds?[index], !feed.isEmpty,
                   let id = try database.episodeID(feedURL: feed, episodeGUID: guid) {
                    return id
                }
                return idByGUID[guid]
            }
        }
        let includedIDs = try resolve(includedGUIDs, feeds: row.includedEpisodeFeedURLs)
        let excludedIDs = Set(try resolve(excludedGUIDs, feeds: row.excludedEpisodeFeedURLs))
        let shownIDs = Set(try resolve(row.shownEpisodeGUIDs ?? [], feeds: row.shownEpisodeFeedURLs))
        try database.setEpisodeListMembers(
            listID: listID,
            orderedIncludedEpisodeIDs: includedIDs,
            excludedEpisodeIDs: excludedIDs,
            shownEpisodeIDs: shownIDs
        )
        // Pre-flag archives carry no snapshot bit: infer it the way the schema migration does —
        // members but no base query of any kind meant "members are the whole list".
        let isSnapshot = row.isSnapshot ?? (
            !includedGUIDs.isEmpty
                && row.scopedFeedURLs == nil
                && row.keywordNormalizedName == nil
                && (row.sourceListTitles ?? []).isEmpty
        )
        try database.setEpisodeListIsSnapshot(listID: listID, isSnapshot: isSnapshot)
    }

    public func importCompleteLibraryArchive(
        _ data: Data,
        progress: ImportProgress? = nil
    ) async throws -> DeepCutLibraryArchive.ImportResult {
        let entries: [String: Data]
        do {
            entries = try DeepCutLibraryArchive.readArchive(data)
        } catch DeepCutLibraryArchive.Error.unsupportedCompression {
            throw PodcastRepositoryError.unsupportedLibraryArchiveCompression
        } catch DeepCutLibraryArchive.Error.missingRequiredFile(let filename) {
            throw PodcastRepositoryError.libraryArchiveMissingFile(filename)
        } catch {
            throw PodcastRepositoryError.invalidLibraryArchive
        }

        guard let opmlData = entries[DeepCutLibraryArchive.followsFilename] else {
            throw PodcastRepositoryError.libraryArchiveMissingFile(DeepCutLibraryArchive.followsFilename)
        }
        guard let listeningData = entries[DeepCutLibraryArchive.listeningDataFilename] else {
            throw PodcastRepositoryError.libraryArchiveMissingFile(DeepCutLibraryArchive.listeningDataFilename)
        }
        guard let customLists = entries[DeepCutLibraryArchive.customListsFilename] else {
            throw PodcastRepositoryError.libraryArchiveMissingFile(DeepCutLibraryArchive.customListsFilename)
        }

        // Every file is read and checked before anything is written: a bad lists file used to
        // fail after the shows had already been added. The phases stay separate transactions —
        // the shows phase downloads every feed, too long to hold one open.
        let outlines: [OPMLFeedListParser.Outline]
        do {
            outlines = try OPMLFeedListParser.feeds(from: opmlData)
        } catch {
            throw PodcastRepositoryError.libraryArchiveMissingFile(DeepCutLibraryArchive.followsFilename)
        }
        guard !outlines.isEmpty else {
            throw PodcastRepositoryError.libraryArchiveMissingFile(DeepCutLibraryArchive.followsFilename)
        }
        let listeningEnvelope = try Self.decodeListeningDataEnvelope(listeningData)
        let listsEnvelope = try Self.decodeLibraryListsEnvelope(customLists)

        let opmlResult = try await importShows(outlines, progress: progress, restoring: true)
        let listeningResult = try await database.transaction { database in
            try Self.importListeningData(listeningEnvelope, into: database)
        }
        let listsResult = try await database.transaction { database in
            try Self.importLibraryLists(listsEnvelope, into: database)
        }
        if let appPreferences = listsEnvelope.appPreferences {
            await MainActor.run { Self.applyAppPreferences(appPreferences) }
        }
        await logActivity(.backupImported)

        return DeepCutLibraryArchive.ImportResult(
            opml: opmlResult,
            listeningData: listeningResult,
            customLists: listsResult
        )
    }

    func importListeningData(fromJSONData data: Data) async throws -> ListeningDataImportResult {
        let envelope = try Self.decodeListeningDataEnvelope(data)
        // One transaction, as for the lists. It also stops the player saving a position between
        // an episode's state being read and its merge being written back over it.
        return try await database.transaction { database in
            try Self.importListeningData(envelope, into: database)
        }
    }

    /// One row per episode, the latest listened (the last, on a tie): a backup with two rows for
    /// one episode counted it twice, and applying both reported a change on every re-import.
    private static func oneStatePerEpisode(
        _ rows: [ListeningDataBackup.EpisodeStateRow]
    ) -> [ListeningDataBackup.EpisodeStateRow] {
        var latestIndexByKey: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            let key = row.feedURL.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
                + row.episodeGUID.trimmingCharacters(in: .whitespacesAndNewlines)
            if let kept = latestIndexByKey[key],
               (rows[kept].lastPlayedAt ?? .distantPast) > (row.lastPlayedAt ?? .distantPast) {
                continue
            }
            latestIndexByKey[key] = index
        }
        return latestIndexByKey.values.sorted().map { rows[$0] }
    }

    /// A backup row's feed and GUID as they are looked up: trimmed, and nil where either is empty.
    private static func lookupPair(feedURL: String, guid: String) -> (feedURL: String, guid: String)? {
        let feedURL = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let guid = guid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedURL.isEmpty, !guid.isEmpty else { return nil }
        return (feedURL, guid)
    }

    private static func importListeningData(
        _ envelope: ListeningDataBackup.Envelope,
        into database: isolated PodcastDatabase
    ) throws -> ListeningDataImportResult {
        // One batch: Up Next is projected once, not once a state.
        try database.withSyncEpisodeBatch { try importListeningDataRows(envelope, into: database) }
    }

    private static func importListeningDataRows(
        _ envelope: ListeningDataBackup.Envelope,
        into database: isolated PodcastDatabase
    ) throws -> ListeningDataImportResult {
        let states = Self.oneStatePerEpisode(envelope.episodeStates)

        // Every episode the backup names, found in one pass rather than a few statements a row.
        let named = states.map { ($0.feedURL, $0.episodeGUID) }
            + envelope.sessions.map { ($0.feedURL, $0.episodeGUID) }
            + (envelope.savedEpisodes ?? []).map { ($0.feedURL, $0.episodeGUID) }
            + (envelope.hiddenEpisodes ?? []).map { ($0.feedURL, $0.episodeGUID) }
            + (envelope.bookmarks ?? []).compactMap { row in row.feedURL.flatMap { feed in row.episodeGUID.map { (feed, $0) } } }
        let matches = try database.backupEpisodeMatches(for: named.compactMap { Self.lookupPair(feedURL: $0.0, guid: $0.1) })
        func match(feedURL: String, guid: String) -> PodcastDatabase.BackupEpisodeMatch? {
            guard let pair = Self.lookupPair(feedURL: feedURL, guid: guid) else { return nil }
            return matches[pair.feedURL]?[pair.guid]
        }

        var appliedEpisodeStates = 0
        var changedEpisodeStates = 0
        var skippedEpisodeStates = 0

        for row in states {
            guard let found = match(feedURL: row.feedURL, guid: row.episodeGUID) else {
                skippedEpisodeStates += 1
                continue
            }
            let episodeID = found.id

            // At or past the end, the row read as finished though the backup says it isn't: the
            // start, as a listen that reaches the end is saved.
            var position = BackupValueRange.position(row.positionSeconds)
            if let duration = found.duration, duration > 0,
               position >= max(0, duration - 2) {
                position = 0
            }
            let imported = EpisodeListenState(
                positionSeconds: position,
                isPlayed: row.isPlayed,
                // As the database stores it, so a second import of the same file sees no change.
                playCount: Int(Int32(clamping: max(row.playCount, 0))),
                lastPlayedAt: row.lastPlayedAt.flatMap(BackupValueRange.date)
            )
            let existing = try database.listenState(forEpisodeID: episodeID)
            let merged = Self.mergedListenState(existing: existing, imported: imported)
            appliedEpisodeStates += 1
            guard merged != existing else { continue }
            try database.saveListenState(merged, forEpisodeID: episodeID)
            changedEpisodeStates += 1
        }

        var importedSessions = 0
        var skippedSessions = 0

        for row in envelope.sessions {
            guard let episodeID = match(feedURL: row.feedURL, guid: row.episodeGUID)?.id,
                  BackupValueRange.date(row.startedAt) != nil, BackupValueRange.date(row.endedAt) != nil
            else {
                skippedSessions += 1
                continue
            }

            let alreadyImported = try database.listeningSessionExists(
                episodeID: episodeID,
                startedAt: row.startedAt,
                endedAt: row.endedAt,
                listenedSeconds: BackupValueRange.position(row.listenedSeconds),
                wasCompletion: row.wasCompletion
            )
            if alreadyImported {
                skippedSessions += 1
                continue
            }

            try database.recordListeningSession(
                episodeID: episodeID,
                startedAt: row.startedAt,
                endedAt: row.endedAt,
                listenedSeconds: BackupValueRange.position(row.listenedSeconds),
                wasCompletion: row.wasCompletion,
                forwardSkipCount: BackupValueRange.skipCount(row.forwardSkipCount),
                backwardSkipCount: BackupValueRange.skipCount(row.backwardSkipCount),
                heardRanges: BackupValueRange.heardRanges(row.heardRanges ?? [])
            )
            importedSessions += 1
        }

        // Added, never taken away: a backup can save or hide, but doesn't undo either here.
        for ref in envelope.savedEpisodes ?? [] {
            if let episodeID = match(feedURL: ref.feedURL, guid: ref.episodeGUID)?.id {
                try database.setEpisodeSaved(episodeID: episodeID, isSaved: true)
            }
        }
        for ref in envelope.hiddenEpisodes ?? [] {
            if let episodeID = match(feedURL: ref.feedURL, guid: ref.episodeGUID)?.id {
                try database.setEpisodeHidden(episodeID: episodeID, isHidden: true)
            }
        }
        // The same for bookmarks: one the episode has no bookmark of that id is added.
        for row in envelope.bookmarks ?? [] {
            guard let feedURL = row.feedURL, let guid = row.episodeGUID, let id = row.id, !id.isEmpty, id.count <= 64,
                  id.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) }),
                  let seconds = row.seconds, seconds.isFinite, seconds >= 0,
                  let episodeID = match(feedURL: feedURL, guid: guid)?.id else { continue }
            _ = try database.importBookmark(episodeID: episodeID, id: id, time: BackupValueRange.position(seconds), note: row.note ?? "", end: row.end,
                                       exportedAt: envelope.exportedAt)
        }

        return ListeningDataImportResult(
            appliedEpisodeStates: appliedEpisodeStates,
            skippedEpisodeStates: skippedEpisodeStates,
            importedSessions: importedSessions,
            skippedSessions: skippedSessions,
            changedEpisodeStates: changedEpisodeStates
        )
    }

    private static func decodeListeningDataEnvelope(_ data: Data) throws -> ListeningDataBackup.Envelope {
        guard !data.isEmpty else {
            throw PodcastRepositoryError.invalidListeningDataBackup
        }

        let envelope: ListeningDataBackup.Envelope
        do {
            envelope = try ListeningDataBackup.makeJSONDecoder().decode(ListeningDataBackup.Envelope.self, from: data)
        } catch {
            throw PodcastRepositoryError.invalidListeningDataBackup
        }

        guard envelope.format == ListeningDataBackup.formatIdentifier else {
            throw PodcastRepositoryError.invalidListeningDataBackup
        }

        guard envelope.version == ListeningDataBackup.formatVersion else {
            throw PodcastRepositoryError.listeningDataVersionUnsupported(envelope.version)
        }

        return envelope
    }

    private static func mergedListenState(existing: EpisodeListenState?, imported: EpisodeListenState) -> EpisodeListenState {
        guard let existing else {
            return imported
        }

        let existingBookmark = existing.lastPlayedAt ?? .distantPast
        let importedBookmark = imported.lastPlayedAt ?? .distantPast

        if importedBookmark > existingBookmark {
            return imported
        }
        if importedBookmark < existingBookmark {
            return existing
        }

        return EpisodeListenState(
            positionSeconds: imported.isPlayed ? 0 : max(existing.positionSeconds, imported.positionSeconds),
            isPlayed: existing.isPlayed || imported.isPlayed,
            playCount: max(existing.playCount, imported.playCount),
            lastPlayedAt: existing.lastPlayedAt ?? imported.lastPlayedAt
        )
    }

    private static func decodeLibraryListsEnvelope(_ data: Data) throws -> LibraryListsBackup.Envelope {
        guard !data.isEmpty else {
            throw PodcastRepositoryError.invalidListsBackup
        }

        let envelope: LibraryListsBackup.Envelope
        do {
            envelope = try LibraryListsBackup.makeJSONDecoder().decode(LibraryListsBackup.Envelope.self, from: data)
        } catch {
            throw PodcastRepositoryError.invalidListsBackup
        }

        guard envelope.format == LibraryListsBackup.formatIdentifier else {
            throw PodcastRepositoryError.invalidListsBackup
        }

        guard envelope.version <= LibraryListsBackup.formatVersion else {
            throw PodcastRepositoryError.listsBackupVersionUnsupported(envelope.version)
        }

        return envelope
    }
}

private enum OPMLFollowExporter {
    static func document(for shows: [PodcastShow]) -> String {
        let exportedAt = RFC822.dateFormatter.string(from: Date())
        let sortedShows = shows.sorted {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }

        let outlines = sortedShows.map { show in
            let title = escaped(show.title)
            let feedURL = escaped(show.feedURL)
            return #"    <outline text="\#(title)" title="\#(title)" type="rss" xmlUrl="\#(feedURL)"/>"#
        }.joined(separator: "\n")

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head>
            <title>\(EngineHost.name) Follows</title>
            <dateCreated>\(exportedAt)</dateCreated>
          </head>
          <body>
        \(outlines)
          </body>
        </opml>
        """
    }

    private static func escaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private enum RFC822 {
        static let dateFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
            return formatter
        }()
    }
}

private final class OPMLFeedListParser: NSObject, XMLParserDelegate {
    /// One follow in the file: its feed address, and the title it was listed under.
    struct Outline: Sendable {
        let url: String
        let title: String?
    }

    private var outlines: [Outline] = []
    private var seenFeedURLs: Set<String> = []

    static func feeds(from data: Data) throws -> [Outline] {
        guard !data.isEmpty else {
            throw PodcastRepositoryError.invalidOPML
        }

        let parserDelegate = OPMLFeedListParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate

        guard parser.parse() else {
            throw parser.parserError ?? PodcastRepositoryError.invalidOPML
        }

        return parserDelegate.outlines
    }

    func parser(
        _: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard elementName.caseInsensitiveCompare("outline") == .orderedSame else {
            return
        }

        let feedURL = attributeDict["xmlUrl"]
            ?? attributeDict["xmlURL"]
            ?? attributeDict["url"]

        guard let trimmedFeedURL = feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedFeedURL.isEmpty else {
            return
        }

        let title = (attributeDict["title"] ?? attributeDict["text"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if seenFeedURLs.insert(trimmedFeedURL).inserted {
            outlines.append(Outline(url: trimmedFeedURL, title: title?.isEmpty == false ? title : nil))
        }
    }
}

/// What a backup's listening data may hold, whoever wrote the file: a position of 1e300 made an
/// unplayed episode read as finished, and a last-played date in 9999 won every later merge.
enum BackupValueRange: Sendable {
    /// A week: longer than any episode.
    static let maxPositionSeconds: Double = 7 * 24 * 60 * 60

    /// The position, or the start when it's negative, not a number, or past any episode.
    static func position(_ seconds: Double) -> Double {
        seconds.isFinite && seconds >= 0 && seconds <= maxPositionSeconds ? seconds : 0
    }

    /// Skips in one listen: far past any real one, and nothing a history line would print as a
    /// nineteen-digit number.
    static func skipCount(_ count: Int) -> Int {
        min(max(count, 0), 10_000)
    }

    /// What was heard, as positions in the episode: each end a real position, each range running
    /// forward, and no more of them than a listen could make. A range out at 1e300 scaled the
    /// coverage bar to nothing.
    static func heardRanges(_ ranges: [HeardRange]) -> [HeardRange] {
        ranges.prefix(1_000).compactMap { range in
            guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end <= maxPositionSeconds,
                  range.end > range.start
            else { return nil }
            return range
        }
    }

    /// The date when it could be a real listen: after podcasts began, and within a year of now,
    /// which leaves room for a clock set wrong but not for the year 9999.
    static func date(_ date: Date) -> Date? {
        let earliest = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01
        let latest = Date.now.addingTimeInterval(366 * 24 * 60 * 60)
        return (earliest ... latest).contains(date) ? date : nil
    }
}
