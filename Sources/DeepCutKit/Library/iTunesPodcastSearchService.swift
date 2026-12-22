// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct PodcastSearchResult: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let title: String
    public let author: String?
    public let feedURL: String
    public let artworkURL: String?
    /// The feed's `<podcast:guid>`, where the directory gives it (Podcast Index does).
    public let podcastGUID: String?
    /// The feed's owner where the directory gives it apart from the author (Podcast Index's
    /// `ownerName`).
    public let ownerName: String?

    public init(
        id: Int64, title: String, author: String?, feedURL: String, artworkURL: String?,
        podcastGUID: String? = nil, ownerName: String? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.feedURL = feedURL
        self.artworkURL = artworkURL
        self.podcastGUID = podcastGUID
        self.ownerName = ownerName
    }

    /// The same result at another address: a followed show's own, so it reads as followed.
    func at(_ feedURL: String) -> PodcastSearchResult {
        PodcastSearchResult(id: id, title: title, author: author, feedURL: feedURL, artworkURL: artworkURL,
                            podcastGUID: podcastGUID, ownerName: ownerName)
    }
}

extension PodcastSearchResult {
    /// Rebuilds a directory result from an episode being auditioned in the show preview, so the
    /// dock can push back to that show's preview page without re-running a search. The show
    /// title and artwork already ride along on the ephemeral episode for the lock screen's
    /// sake; the id is derived from the feed URL because there's no iTunes collection id here.
    public init?(previewEpisode: PodcastEpisode, feedURL: String) {
        guard let showTitle = previewEpisode.showTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !showTitle.isEmpty
        else {
            return nil
        }

        self.init(
            id: EphemeralPreviewEpisode.showIdentifier(feedURL: feedURL),
            title: showTitle,
            author: nil,
            feedURL: feedURL,
            artworkURL: previewEpisode.showArtworkURL
        )
    }
}

enum iTunesPodcastSearchError: LocalizedError, Sendable {
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return String(localized: "Apple Podcasts sent a reply \(EngineHost.name) couldn’t read. Try again.", bundle: .module)
        case .requestFailed:
            return String(localized: "Apple Podcasts search isn’t responding. Try again later.", bundle: .module)
        }
    }
}

enum iTunesPodcastSearchService: Sendable {
    static func search(
        query: String,
        limit: Int = 25,
        store: String = ApplePodcastStore.current()
    ) async throws -> [PodcastSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }

        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "entity", value: "podcast"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "term", value: trimmed)
        ]
        if let country = ApplePodcastStore.parameter(for: store) {
            components.queryItems?.append(URLQueryItem(name: "country", value: country))
        }

        guard let url = components.url else {
            throw iTunesPodcastSearchError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadRevalidatingCacheData

        // A page of 25 results is tens of KB; more than this is not a reply to read whole.
        let (data, response) = try await CappedFetch.data(for: request, limit: 4 * 1024 * 1024, session: CappedFetch.unkept)

        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw iTunesPodcastSearchError.requestFailed(http.statusCode)
        }

        let payload = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
        return payload.results.compactMap { raw in
            guard let feed = raw.feedUrl, !feed.isEmpty else {
                return nil
            }

            let title = raw.collectionName ?? raw.trackName ?? ""
            guard !title.isEmpty else {
                return nil
            }

            let id = raw.collectionId ?? raw.trackId ?? Int64.random(in: 1 ... Int64.max)
            let artwork = raw.artworkUrl600 ?? raw.artworkUrl100 ?? raw.artworkUrl60

            return PodcastSearchResult(
                id: id,
                title: title,
                author: raw.artistName,
                feedURL: feed,
                artworkURL: artwork
            )
        }
    }

    /// Episodes the directory matched by the same words, each with the show it is from. The
    /// same host and the same text as `search`, asked only when that is.
    ///
    /// The directory gives 100 at most whatever is asked for, and takes no offset (200
    /// is its documented most, so that is still what is asked). A show's
    /// count of matches is only how many of these are its own. `store` is the country whose
    /// store answers, the United States' when nil; each store answers with a different
    /// hundred.
    static func searchEpisodes(
        query: String,
        limit: Int = 200,
        store: String? = nil
    ) async throws -> [DirectoryEpisodeResult] {
        guard let url = episodeSearchURL(query: query, limit: limit, store: store) else {
            return []
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadRevalidatingCacheData

        let (data, response) = try await CappedFetch.data(for: request, limit: 4 * 1024 * 1024, session: CappedFetch.unkept)

        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw iTunesPodcastSearchError.requestFailed(http.statusCode)
        }
        return try episodes(from: data)
    }

    /// Where an episode search is sent; nil for words that are blank.
    static func episodeSearchURL(query: String, limit: Int, store: String?) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "media", value: "podcast"),
            URLQueryItem(name: "entity", value: "podcastEpisode"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "term", value: trimmed)
        ]
        if let store {
            components.queryItems?.append(URLQueryItem(name: "country", value: store))
        }
        return components.url
    }

    /// The episode search put to the reader's store and to two more at once
    /// (`ApplePodcastStore.asked`): the same words to the same host. The reader's store's
    /// answer comes first and is the one that must succeed; a further store that fails just
    /// adds nothing.
    static func searchEpisodesAcrossStores(
        query: String,
        store: String = ApplePodcastStore.current()
    ) async throws -> [DirectoryEpisodeResult] {
        let further = Array(ApplePodcastStore.asked(first: store).dropFirst())
        async let own = searchEpisodes(query: query, store: ApplePodcastStore.parameter(for: store))
        let others = await withTaskGroup(of: (Int, [DirectoryEpisodeResult]).self) { group in
            for (place, other) in further.enumerated() {
                group.addTask {
                    (place, (try? await searchEpisodes(query: query, store: ApplePodcastStore.parameter(for: other))) ?? [])
                }
            }
            var answers = [[DirectoryEpisodeResult]](repeating: [], count: further.count)
            for await (place, answer) in group { answers[place] = answer }
            return answers
        }
        return joined([try await own] + others)
    }

    /// Several stores' answers as one, each episode once, the first answer's order kept and
    /// what the later ones add after it.
    static func joined(_ answers: [[DirectoryEpisodeResult]]) -> [DirectoryEpisodeResult] {
        var seen = Set<String>()
        return answers.flatMap { $0 }.filter { seen.insert($0.id).inserted }
    }

    /// An episode answer read: one without a feed, a GUID or a title is left out, as there
    /// would be no finding it in its feed.
    static func episodes(from data: Data) throws -> [DirectoryEpisodeResult] {
        let payload = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
        let dates = ISO8601DateFormatter()
        return payload.results.compactMap { raw in
            guard let feed = raw.feedUrl, !feed.isEmpty,
                  let guid = raw.episodeGuid, !guid.isEmpty,
                  let title = raw.trackName, !title.isEmpty,
                  let showTitle = raw.collectionName, !showTitle.isEmpty
            else {
                return nil
            }
            return DirectoryEpisodeResult(
                feedURL: feed,
                guid: guid,
                title: title,
                publishedAt: raw.releaseDate.flatMap(dates.date(from:)),
                duration: raw.trackTimeMillis.map { TimeInterval($0) / 1000 },
                showID: raw.collectionId,
                showTitle: showTitle,
                showArtworkURL: raw.artworkUrl600 ?? raw.artworkUrl160 ?? raw.artworkUrl60,
                notes: raw.description ?? raw.shortDescription ?? ""
            )
        }
    }
}

/// The country whose Apple Podcasts store answers a search first: the reader's choice in
/// Settings, this device's, the United States' until one is made. Apple's directory answers
/// from one country's store at a time, and ranks that country's shows first.
public enum ApplePodcastStore {
    public static let defaultsKey = "podcastDirectory.appleStore"
    /// The store the directory answers from when none is named.
    public static let standard = "us"

    /// The stores offered, by their region codes. Not every store Apple has: the ones known
    /// to answer, as a code the directory doesn't know is refused (400).
    static let codes: [String] = [
        "ae", "ar", "at", "au", "be", "bg", "br", "ca", "ch", "cl", "co", "cr", "cz", "de", "dk",
        "do", "ec", "ee", "eg", "es", "fi", "fr", "gb", "gr", "gt", "hk", "hr", "hu", "id", "ie",
        "il", "in", "is", "it", "jp", "ke", "kr", "lt", "lu", "lv", "mx", "my", "ng", "nl", "no",
        "nz", "pa", "pe", "ph", "pk", "pl", "pt", "ro", "sa", "se", "sg", "si", "sk", "th", "tr",
        "tw", "ua", "us", "uy", "vn", "za"
    ]

    /// The saved choice, or the standard store when nothing is saved or what is saved isn't
    /// one of the stores offered.
    public static func current(in defaults: UserDefaults = EngineHost.defaults) -> String {
        guard let saved = defaults.string(forKey: defaultsKey), codes.contains(saved) else {
            return standard
        }
        return saved
    }

    /// What a request says for a store: nothing for the standard one, so a reader who never
    /// chose sends what was always sent.
    static func parameter(for store: String) -> String? {
        store == standard ? nil : store
    }

    /// The stores an episode search is put to: the reader's, then two of the large
    /// English-language ones. Three, since each is one more request of a host that counts them.
    public static func asked(first store: String) -> [String] {
        [store] + ["us", "gb", "au"].filter { $0 != store }.prefix(2)
    }

    /// The store's country as the reader's language names it.
    public static func name(of store: String, locale: Locale = .current) -> String {
        locale.localizedString(forRegionCode: store.uppercased()) ?? store.uppercased()
    }

    /// The stores in the order a picker lists them: by name, as the reader's language sorts.
    public static func listed(locale: Locale = .current) -> [String] {
        codes.sorted { name(of: $0, locale: locale).localizedStandardCompare(name(of: $1, locale: locale)) == .orderedAscending }
    }
}

/// An episode the directory matched, as much as its answer says: enough for a row. Its page is
/// read from its feed, by its GUID.
public struct DirectoryEpisodeResult: Identifiable, Hashable, Sendable {
    public let feedURL: String
    public let guid: String
    public let title: String
    public let publishedAt: Date?
    public let duration: TimeInterval?
    /// The directory's id for the show, where it gives one.
    public let showID: Int64?
    public let showTitle: String
    public let showArtworkURL: String?
    /// The episode's notes as Apple's answer gives them, empty where it gives none; nil from
    /// a directory that doesn't match by words (Podcast Index's, by person), where whether
    /// the words are in the episode's own text means nothing.
    public let notes: String?

    public var id: String { FeedIdentity.key(for: feedURL) + "\n" + guid }

    public init(
        feedURL: String,
        guid: String,
        title: String,
        publishedAt: Date?,
        duration: TimeInterval?,
        showID: Int64?,
        showTitle: String,
        showArtworkURL: String?,
        notes: String? = nil
    ) {
        self.notes = notes
        self.feedURL = feedURL
        self.guid = guid
        self.title = title
        self.publishedAt = publishedAt
        self.duration = duration
        self.showID = showID
        self.showTitle = showTitle
        self.showArtworkURL = showArtworkURL
    }

    /// Whether the directory found it by its show's name and not its own words
    /// ("open door kqr" would otherwise count every Open Door episode as an appearance). The rule, from what the answer carries: the show's name holds at least
    /// one of the searched words, and every word the episode's own title and notes hold is in
    /// the show's name too, so the episode adds nothing to the match. Only where the answer
    /// carries notes to read (`notes` non-nil); an episode whose own text holds a word the
    /// show's name doesn't ("ellis fairfax" on Ellis's show's "John Fairfax") is a match of
    /// its own. Words are read by the library's rules (`EpisodeSearchQuery`), where a word
    /// starts. The show's author counts as its name (every Open Door
    /// episode's notes end "KQR Privacy Policy", which would otherwise match "kqr").
    func matchesOnlyShowName(_ query: EpisodeSearchQuery, showAuthor: String? = nil) -> Bool {
        guard let notes, !query.isEmpty else { return false }
        let ownNotes = EpisodeSearchQuery.normalize(notes)
        let showName = [showTitle, showAuthor ?? ""].joined(separator: " ")
        var showNameHoldsOne = false
        for clause in query.includedClauses {
            let single = EpisodeSearchQuery(clauses: [clause])
            let inShowName = single.matches(title: showName, showTitle: "")
            let inOwnText = single.matches(title: title, showTitle: "", normalizedNotes: ownNotes)
            if inShowName { showNameHoldsOne = true }
            if inOwnText, !inShowName { return false }
        }
        return showNameHoldsOne
    }

    /// This episode among its feed's: by GUID, or, where the directory knows it by another
    /// (a feed that moved hosts names its episodes afresh), the one episode of the same title
    /// published within a day of it.
    public func match<Episodes: Sequence>(in episodes: Episodes) -> PodcastEpisode? where Episodes.Element == PodcastEpisode {
        var sameTitle: [PodcastEpisode] = []
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for episode in episodes {
            if episode.guid == guid { return episode }
            guard let publishedAt, abs(episode.publishedAt.timeIntervalSince(publishedAt)) <= 86_400,
                  episode.title.trimmingCharacters(in: .whitespacesAndNewlines)
                      .compare(wanted, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            else { continue }
            sameTitle.append(episode)
        }
        return sameTitle.count == 1 ? sameTitle[0] : nil
    }
}

/// A show in the directory's answer with the episodes of it the directory matched under it.
public struct DirectorySearchGroup: Identifiable, Hashable, Sendable {
    public let show: PodcastSearchResult
    public var episodes: [DirectoryEpisodeResult]
    /// How many of the show's episodes were in the directory's answer; `episodes` holds the
    /// first few. The directory's count, of a capped answer: the show may have more.
    public var matchCount = 0
    /// Every episode of the show in the directory's answer, `episodes` first: what selecting
    /// the show selects.
    public var matched: [DirectoryEpisodeResult]
    /// The searched person's own show, folded into one row after the rest: their
    /// appearances elsewhere are what a search by person is for.
    public var isFolded = false

    public var id: String { FeedIdentity.key(for: show.feedURL) }

    public init(
        show: PodcastSearchResult,
        episodes: [DirectoryEpisodeResult],
        matchCount: Int = 0,
        matched: [DirectoryEpisodeResult]? = nil
    ) {
        self.show = show
        self.episodes = episodes
        self.matchCount = matchCount
        self.matched = matched ?? episodes
    }
}

private struct ITunesSearchResponse: Decodable {
    let results: [ITunesSearchResult]
}

private struct ITunesSearchResult: Decodable {
    let collectionId: Int64?
    let trackId: Int64?
    let collectionName: String?
    let trackName: String?
    let artistName: String?
    let feedUrl: String?
    let artworkUrl60: String?
    let artworkUrl100: String?
    let artworkUrl160: String?
    let artworkUrl600: String?
    // An episode's own.
    let episodeGuid: String?
    let releaseDate: String?
    let trackTimeMillis: Int64?
    let description: String?
    let shortDescription: String?
}
