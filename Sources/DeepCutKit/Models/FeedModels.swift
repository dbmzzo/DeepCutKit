// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public struct ParsedFeed: Sendable {
    public var title: String
    public var author: String?
    public var summary: String?
    public var artworkURL: String?
    public var episodes: [ParsedEpisode]
    /// The show's website, from the channel's `<link>`.
    public var websiteURL: String? = nil
    /// The channel's `<itunes:type>serial</itunes:type>`: meant to be heard first episode first.
    public var isSerial: Bool = false
    /// Podcasting 2.0's tags of the channel: people, funding, frequency and podroll.
    public var extras = ShowFeedExtras()
    /// The channel's `<podcast:guid>`: the show's own identity, whatever its address.
    public var podcastGUID: String? = nil
    /// The channel's `<itunes:new-feed-url>`: where the publisher says the feed has moved.
    public var newFeedURL: String? = nil

    public init(
        title: String,
        author: String? = nil,
        summary: String? = nil,
        artworkURL: String? = nil,
        episodes: [ParsedEpisode],
        websiteURL: String? = nil,
        isSerial: Bool = false
    ) {
        self.title = title
        self.author = author
        self.summary = summary
        self.artworkURL = artworkURL
        self.episodes = episodes
        self.websiteURL = websiteURL
        self.isSerial = isSerial
    }
}

/// Where the publisher places an episode in its show: its season (`podcast:season`, with an
/// optional name, or `itunes:season`), its number (`podcast:episode` or `itunes:episode`) and
/// what kind it is (`itunes:episodeType`). Facts of the feed, read again from it on every
/// device: not synced and not in backups.
public struct EpisodeNumbering: Equatable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case full, trailer, bonus
    }

    public var season: Int?
    public var seasonName: String?
    public var episode: Int?
    public var kind: Kind?

    public init(season: Int? = nil, seasonName: String? = nil, episode: Int? = nil, kind: Kind? = nil) {
        self.season = season
        self.seasonName = seasonName
        self.episode = episode
        self.kind = kind
    }

    public static let none = EpisodeNumbering()

    /// No feed numbers a season or an episode past this; a number that says otherwise says nothing.
    static let highest = 100_000
    /// A season's name is a few words; one longer than this is cut.
    static let longestSeasonName = 120

    /// A number as a feed writes it: a whole number from 1 (0 for a season, which some shows use
    /// for their pilot or specials) up to `highest`; anything else is no number. "1.0" reads as 1;
    /// "1.5" (a half-episode Podcasting 2.0 allows) as none, as the column holds whole numbers.
    static func number(from text: String, allowsZero: Bool = false) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let whole: Int?
        if let value = Int(trimmed) {
            whole = value
        } else if let value = Double(trimmed), value.isFinite, value.rounded() == value, abs(value) <= Double(highest) {
            whole = Int(value)
        } else {
            whole = nil
        }
        guard let whole, whole <= highest, whole >= (allowsZero ? 0 : 1) else { return nil }
        return whole
    }

    static func seasonName(from text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return String(text.prefix(longestSeasonName))
    }
}

public struct ParsedEpisode: Sendable {
    public var guid: String
    public var title: String
    public var description: String
    public var audioURL: String
    public var publishedAt: Date
    public var duration: TimeInterval?
    /// How large the feed says the audio is (the enclosure's `length`), where it says.
    public var audioByteCount: Int64? = nil
    public var artworkURL: String?
    /// The episode's web page, from the item's `<link>`.
    public var linkURL: String? = nil
    /// Podcasting 2.0 chapters: a JSON file the item's `<podcast:chapters>` points to.
    public var chaptersURL: String? = nil
    /// The publisher's transcript: the one of the item's `<podcast:transcript>` files to read.
    public var transcript: ParsedTranscriptLink? = nil
    /// Its season, number and kind, where the feed gives them.
    public var numbering: EpisodeNumbering = .none
    /// Its people and funding, where the feed gives them.
    public var extras = EpisodeFeedExtras()
    /// For an item with no `<guid>`: the start of the identifier earlier builds gave it
    /// (`audioURL|epochSeconds`), which baked in a parsed date. Lets a refresh find that row and
    /// carry it over to `guid`, which no longer depends on the date.
    var legacyGUIDPrefix: String? = nil
    /// For an item with a `<guid>`: the identifier's other spelling. A GUID the feed uses for
    /// more than one episode is told apart by its audio (`guid#audio`); one it uses once is
    /// bare. A feed moves between the two as it gains or loses a repeat, and a refresh carries
    /// the row over rather than making a new one and orphaning what was listened to.
    var alternateGUID: String? = nil

    public init(
        guid: String,
        title: String,
        description: String,
        audioURL: String,
        publishedAt: Date,
        duration: TimeInterval? = nil,
        artworkURL: String? = nil,
        linkURL: String? = nil,
        chaptersURL: String? = nil,
        transcript: ParsedTranscriptLink? = nil,
        numbering: EpisodeNumbering = .none,
        extras: EpisodeFeedExtras = EpisodeFeedExtras(),
        legacyGUIDPrefix: String? = nil,
        alternateGUID: String? = nil
    ) {
        self.numbering = numbering
        self.extras = extras
        self.guid = guid
        self.title = title
        self.description = description
        self.audioURL = audioURL
        self.publishedAt = publishedAt
        self.duration = duration
        self.artworkURL = artworkURL
        self.linkURL = linkURL
        self.chaptersURL = chaptersURL
        self.transcript = transcript
        self.legacyGUIDPrefix = legacyGUIDPrefix
        self.alternateGUID = alternateGUID
    }
}

/// One `<podcast:transcript url type language rel>` of a feed item. An item can list several:
/// the same words as captions, as JSON and as a web page, or in more than one language.
public struct ParsedTranscriptLink: Equatable, Sendable {
    public var url: String
    /// The MIME type the feed gives, lowercased. A hint: hosts mislabel, and the file is sniffed.
    var type: String = ""
    var language: String = ""
    var rel: String = ""

    /// How a file is read, best first: the timed formats, then a page, then bare text.
    public enum Format: Int, Sendable {
        case vtt, srt, json, html, text

        public init(type: String, url: String) {
            let type = type.lowercased()
            let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
            if type.contains("vtt") || ext == "vtt" {
                self = .vtt
            } else if type.contains("subrip") || type.contains("srt") || ext == "srt" {
                self = .srt
            } else if type.contains("json") || ext == "json" {
                self = .json
            } else if type.contains("html") || ext == "html" || ext == "htm" {
                self = .html
            } else {
                self = .text
            }
        }
    }

    public var format: Format { Format(type: type, url: url) }

    /// The one to keep: a timed format before an untimed one, and among equals the first the
    /// feed lists, which is the publisher's own order (the episode's language first).
    static func preferred(from links: [ParsedTranscriptLink]) -> ParsedTranscriptLink? {
        links.enumerated().min { lhs, rhs in
            (lhs.element.format.rawValue, lhs.offset) < (rhs.element.format.rawValue, rhs.offset)
        }?.element
    }

    public init(url: String, type: String = "", language: String = "", rel: String = "") {
        self.url = url
        self.type = type
        self.language = language
        self.rel = rel
    }
}

/// What the last full fetch of a feed saw, so a refresh can ask the server whether anything
/// changed and, when the server can't say, compare the bytes instead.
public struct FeedFreshness: Equatable, Sendable {
    /// The response's `ETag`, sent back as `If-None-Match`.
    var etag: String?
    /// The response's `Last-Modified`, sent back as `If-Modified-Since`.
    var lastModified: String?
    /// SHA-256 of the body, for servers that send neither header or ignore them.
    var contentHash: String?

    public static func hash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public init(etag: String? = nil, lastModified: String? = nil, contentHash: String? = nil) {
        self.etag = etag
        self.lastModified = lastModified
        self.contentHash = contentHash
    }
}

/// A refresh's fetch of one feed.
public enum FeedFetchOutcome: Sendable {
    /// The server answered 304, or sent the same bytes as last time: nothing to parse or write.
    /// Carries the freshness to keep, whose validators may be new.
    case unchanged(FeedFreshness)
    /// A feed to write. Freshness is nil when the fetch couldn't record any.
    case changed(ParsedFeed, FeedFreshness?)
}

extension Date {
    /// Feeds sometimes give no date, or one nothing can read. Such episodes are stored at the
    /// start of time, in feed order, so they sort together; this says not to show that as a date.
    public var isUnknownPublicationDate: Bool {
        self < Date(timeIntervalSince1970: -2_208_988_800) // 1900
    }

    /// A feed's date stamped exactly midnight UTC is a day with no time of day, not an
    /// instant: read as an instant it is the evening before, west of Greenwich, and a row
    /// said "Nov 11" for an episode dated the 12th. As a day it is noon of that date in the
    /// reader's calendar. Anything with a time of day is left as it is.
    public func asPublishedDay(in calendar: Calendar) -> Date {
        guard timeIntervalSince1970.truncatingRemainder(dividingBy: 86_400) == 0 else { return self }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        var day = utc.dateComponents([.year, .month, .day], from: self)
        day.hour = 12
        return calendar.date(from: day) ?? self
    }
}

extension String {
    /// A name as typed, without the space around it, invisible characters included: a byte-order
    /// mark or a word joiner alone makes a list with no name you can see.
    public var trimmedName: String {
        let invisible = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{200E}\u{200F}\u{2060}\u{FEFF}\u{00AD}"))
        return trimmingCharacters(in: invisible)
    }
}

#if DEBUG
extension ParsedFeed {
    public static let preview = ParsedFeed(
        title: PodcastShow.preview.title,
        author: PodcastShow.preview.author,
        summary: PodcastShow.preview.summary,
        artworkURL: PodcastShow.preview.artworkURL,
        episodes: PodcastEpisode.previewList.map {
            ParsedEpisode(
                guid: $0.guid,
                title: $0.title,
                description: $0.episodeDescription,
                audioURL: $0.audioURL,
                publishedAt: $0.publishedAt,
                duration: $0.duration,
                artworkURL: $0.episodeArtworkURL
            )
        }
    )
}
#endif

/// When two feed addresses are the same feed. Shows are stored under the address they were added
/// with, and the same feed typed as `http` and `https`, with a capitalised host, a default port or
/// a trailing slash, was saved as a second show with every episode twice.
public enum FeedIdentity: Sendable {
    /// The address with those differences taken out: no scheme, host lowercased, default ports,
    /// a trailing slash and any fragment dropped (it never reaches the server), path and query
    /// kept as given (servers treat their case as meaningful).
    public static func key(for feedURL: String) -> String {
        let trimmed = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), let host = components.host, !host.isEmpty else {
            return trimmed.lowercased()
        }
        // "example.com." is the same host written fully qualified.
        var hostKey = host.lowercased()
        while hostKey.count > 1, hostKey.hasSuffix(".") { hostKey.removeLast() }
        var key = "//" + hostKey
        if let port = components.port, port != 80, port != 443 {
            key += ":\(port)"
        }
        // Doubled slashes and escaped letters (`%73` for `s`) address the same file.
        var path = decodingUnreserved(components.percentEncodedPath)
            .replacingOccurrences(of: "/{2,}", with: "/", options: .regularExpression)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        key += path == "/" ? "" : path
        if let query = components.percentEncodedQuery, !query.isEmpty {
            key += "?" + query
        }
        return key
    }

    /// Percent escapes of letters, digits and `-._~` read as the characters themselves; they mean
    /// the same either way. Every other escape is kept, upper-cased.
    private static func decodingUnreserved(_ path: String) -> String {
        guard path.contains("%") else { return path }
        var result = ""
        var rest = Substring(path)
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let hex = rest[rest.index(after: percent)...].prefix(2)
            if hex.count == 2, let value = UInt8(hex, radix: 16) {
                let scalar = Unicode.Scalar(value)
                if value < 0x80, CharacterSet.alphanumerics.contains(scalar) || "-._~".unicodeScalars.contains(scalar) {
                    result.unicodeScalars.append(scalar)
                } else {
                    result += "%" + hex.uppercased()
                }
                rest = rest[rest.index(percent, offsetBy: 3)...]
            } else {
                result += "%"
                rest = rest[rest.index(after: percent)...]
            }
        }
        return result + rest
    }

    /// A typed address as a feed URL: `https://` added when no scheme was given, the podcast
    /// schemes directories hand out (`feed:`, `itpc:`, `pcast:`, `podcast:`) read as the web
    /// address they stand for, and anything else that isn't a web address turned away.
    public static func url(fromTyped text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("feed:http") {
            trimmed = String(trimmed.dropFirst("feed:".count))
        }
        for scheme in ["feed", "itpc", "pcast", "podcast"] where trimmed.lowercased().hasPrefix(scheme + "://") {
            trimmed = "https://" + trimmed.dropFirst(scheme.count + 3)
        }
        // "https:/example.com" (one slash short) is still a web address, not a host named https.
        trimmed = trimmed.replacingOccurrences(of: "^(https?):/*", with: "$1://", options: [.regularExpression, .caseInsensitive])
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: withScheme),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }
}

extension ParsedFeed {
    /// About how much text the parsed feed holds, in UTF-8 bytes: its titles and notes, which
    /// are most of it. For bounding what is kept in memory, not exact.
    var estimatedTextSize: Int {
        episodes.reduce(title.utf8.count + (summary?.utf8.count ?? 0)) {
            $0 + $1.title.utf8.count + $1.description.utf8.count + $1.audioURL.utf8.count
        }
    }
}
