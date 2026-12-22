// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A Podcast Index API key and secret. They come from the host's Info.plist
/// (`PodcastIndexAPIKey`, `PodcastIndexAPISecret`), so a host built without them simply doesn't offer Podcast Index.
struct PodcastIndexCredentials: Equatable, Sendable {
    let key: String
    let secret: String

    static let keyInfoKey = "PodcastIndexAPIKey"
    static let secretInfoKey = "PodcastIndexAPISecret"

    /// The credentials baked into this build, or nil when it has none.
    static let bundled = PodcastIndexCredentials(infoDictionary: Bundle.main.infoDictionary)

    init(key: String, secret: String) {
        self.key = key
        self.secret = secret
    }

    /// Reads the pair from an Info.plist dictionary. Blank values, and `$(…)` left unexpanded
    /// by a build that didn't set them, count as missing.
    init?(infoDictionary: [String: Any]?) {
        func value(_ name: String) -> String? {
            guard let raw = infoDictionary?[name] as? String else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
            return trimmed
        }

        guard let key = value(Self.keyInfoKey), let secret = value(Self.secretInfoKey) else {
            return nil
        }
        self.init(key: key, secret: secret)
    }
}

enum PodcastIndexSearchError: LocalizedError, Equatable, Sendable {
    case notConfigured
    case unauthorized
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return String(localized: "This copy of \(EngineHost.name) has no Podcast Index key. Switch to Apple Podcasts in Settings.", bundle: .module)
        case .unauthorized:
            return String(localized: "Podcast Index turned down \(EngineHost.name)’s key. Switch to Apple Podcasts in Settings.", bundle: .module)
        case .invalidResponse:
            return String(localized: "Podcast Index sent a reply \(EngineHost.name) couldn’t read. Try again.", bundle: .module)
        case .requestFailed:
            return String(localized: "Podcast Index search isn’t responding. Try again later.", bundle: .module)
        }
    }
}

/// Show search, and episode search by person, against the Podcast Index API (api.podcastindex.org).
enum PodcastIndexSearchService: Sendable {
    static let baseURL = URL(string: "https://api.podcastindex.org/api/1.0/")!

    static func search(
        query: String,
        limit: Int = 25,
        credentials: PodcastIndexCredentials? = .bundled
    ) async throws -> [PodcastSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }
        guard let credentials else {
            throw PodcastIndexSearchError.notConfigured
        }

        let request = try makeSearchRequest(query: trimmed, limit: limit, credentials: credentials, now: Date())
        // A page of 25 results is tens of KB; more than this is not a reply to read whole.
        let (data, response) = try await CappedFetch.data(for: request, limit: 4 * 1024 * 1024, session: CappedFetch.unkept)

        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw http.statusCode == 401
                ? PodcastIndexSearchError.unauthorized
                : PodcastIndexSearchError.requestFailed(http.statusCode)
        }

        return try results(from: data)
    }

    /// Episodes the index has for a person: ones whose feed names them (`<podcast:person>`)
    /// or whose title or notes do, the newest first, 100 at most (what it gives however many are asked). The same words to the same host as `search`.
    static func searchEpisodesByPerson(
        query: String,
        limit: Int = 100,
        credentials: PodcastIndexCredentials? = .bundled
    ) async throws -> [DirectoryEpisodeResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return []
        }
        guard let credentials else {
            throw PodcastIndexSearchError.notConfigured
        }

        let request = try makeSearchRequest(
            query: trimmed, limit: limit, credentials: credentials, now: Date(), path: "search/byperson"
        )
        let (data, response) = try await CappedFetch.data(for: request, limit: 4 * 1024 * 1024, session: CappedFetch.unkept)

        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw http.statusCode == 401
                ? PodcastIndexSearchError.unauthorized
                : PodcastIndexSearchError.requestFailed(http.statusCode)
        }
        return try episodes(from: data)
    }

    /// The show the index knows by its `<podcast:guid>`, or nil where it knows none, or has
    /// marked it dead: a podroll's item that names no feed (`podcasts/byguid`).
    static func podcast(
        byGUID guid: String,
        credentials: PodcastIndexCredentials
    ) async throws -> PodcastSearchResult? {
        let trimmed = guid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let request = try makeRequest(
            path: "podcasts/byguid", queryItems: [URLQueryItem(name: "guid", value: trimmed)],
            credentials: credentials, now: Date()
        )
        let (data, response) = try await CappedFetch.data(for: request, limit: 1024 * 1024, session: CappedFetch.unkept)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            // The index answers a guid it doesn't know with an error of its own.
            if http.statusCode == 400 || http.statusCode == 404 { return nil }
            throw http.statusCode == 401
                ? PodcastIndexSearchError.unauthorized
                : PodcastIndexSearchError.requestFailed(http.statusCode)
        }
        return show(from: data)
    }

    /// A `podcasts/byguid` reply read: its one `feed`, which is an empty list where the index
    /// has none.
    static func show(from data: Data) -> PodcastSearchResult? {
        guard let payload = try? JSONDecoder().decode(GUIDResponse.self, from: data),
              let feed = payload.feed
        else { return nil }
        return result(of: feed)
    }

    private struct GUIDResponse: Decodable {
        let feed: Feed?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            feed = try? container.decodeIfPresent(Feed.self, forKey: .feed)
        }

        private enum CodingKeys: String, CodingKey { case feed }
    }

    /// A `search/byperson` reply read: an episode without a feed, a GUID or a title is left
    /// out, as there would be no finding it in its feed.
    static func episodes(from data: Data) throws -> [DirectoryEpisodeResult] {
        let payload: EpisodeResponse
        do {
            payload = try JSONDecoder().decode(EpisodeResponse.self, from: data)
        } catch {
            throw PodcastIndexSearchError.invalidResponse
        }
        return (payload.items ?? []).compactMap { item in
            guard let feed = item.feedUrl?.nonEmptyTrimmed,
                  let guid = item.guid?.nonEmptyTrimmed,
                  let title = item.title?.nonEmptyTrimmed,
                  let showTitle = item.feedTitle?.nonEmptyTrimmed
            else {
                return nil
            }
            return DirectoryEpisodeResult(
                feedURL: feed,
                guid: guid,
                title: title,
                publishedAt: item.datePublished.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil },
                duration: item.duration.flatMap { $0 > 0 ? TimeInterval($0) : nil },
                showID: item.feedId,
                showTitle: showTitle,
                showArtworkURL: item.feedImage?.nonEmptyTrimmed ?? item.image?.nonEmptyTrimmed
            )
        }
    }

    private struct EpisodeResponse: Decodable {
        let items: [Item]?
    }

    private struct Item: Decodable {
        let title: String?
        let guid: String?
        let datePublished: Int64?
        let duration: Int64?
        let feedId: Int64?
        let feedUrl: String?
        let feedTitle: String?
        let feedImage: String?
        let image: String?
    }

    static func makeSearchRequest(
        query: String,
        limit: Int,
        credentials: PodcastIndexCredentials,
        now: Date,
        path: String = "search/byterm"
    ) throws -> URLRequest {
        try makeRequest(
            path: path,
            queryItems: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "max", value: String(limit))],
            credentials: credentials,
            now: now
        )
    }

    /// A signed request for one of the index's calls.
    static func makeRequest(
        path: String,
        queryItems: [URLQueryItem],
        credentials: PodcastIndexCredentials,
        now: Date
    ) throws -> URLRequest {
        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems
        guard let url = components.url else {
            throw PodcastIndexSearchError.invalidResponse
        }

        var request = URLRequest(url: url)
        // Every request is signed with the current time, so a cached reply is never reusable.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (field, value) in authHeaders(credentials: credentials, now: now) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    /// The four headers every Podcast Index call needs. `Authorization` is the lowercase hex
    /// SHA-1 of key + secret + the whole-second Unix time sent in `X-Auth-Date`.
    static func authHeaders(credentials: PodcastIndexCredentials, now: Date) -> [String: String] {
        let date = String(Int(now.timeIntervalSince1970.rounded(.down)))
        let digest = Insecure.SHA1.hash(data: Data((credentials.key + credentials.secret + date).utf8))
        let signature = digest.map { String(format: "%02x", $0) }.joined()

        return [
            "User-Agent": userAgent,
            "X-Auth-Key": credentials.key,
            "X-Auth-Date": date,
            "Authorization": signature
        ]
    }

    static var userAgent: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "\(EngineHost.name)/\(version)"
    }

    /// Turns a `search/byterm` reply into results, leaving out feeds the index has marked dead
    /// and any without an address or a title.
    static func results(from data: Data) throws -> [PodcastSearchResult] {
        let payload: SearchResponse
        do {
            payload = try JSONDecoder().decode(SearchResponse.self, from: data)
        } catch {
            throw PodcastIndexSearchError.invalidResponse
        }

        return (payload.feeds ?? []).compactMap(result(of:))
    }

    private static func result(of feed: Feed) -> PodcastSearchResult? {
        guard (feed.dead ?? 0) == 0,
              let url = feed.url?.nonEmptyTrimmed,
              let title = feed.title?.nonEmptyTrimmed
        else {
            return nil
        }

        return PodcastSearchResult(
            id: feed.id ?? EphemeralPreviewEpisode.showIdentifier(feedURL: url),
            title: title,
            author: feed.author?.nonEmptyTrimmed ?? feed.ownerName?.nonEmptyTrimmed,
            feedURL: url,
            artworkURL: feed.artwork?.nonEmptyTrimmed ?? feed.image?.nonEmptyTrimmed,
            podcastGUID: feed.podcastGuid?.nonEmptyTrimmed,
            ownerName: feed.ownerName?.nonEmptyTrimmed
        )
    }

    private struct SearchResponse: Decodable {
        let feeds: [Feed]?
    }

    private struct Feed: Decodable {
        let id: Int64?
        let title: String?
        let url: String?
        let author: String?
        let ownerName: String?
        let podcastGuid: String?
        let artwork: String?
        let image: String?
        let dead: Int?
    }
}

private extension String {
    var nonEmptyTrimmed: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
