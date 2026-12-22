// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// An archive: episodes kept as files a person can read without this library. A folder a
// show, and in it each episode's audio under its date and title, with what the feed said of
// it beside it as JSON, its chapters and its publisher's transcript as published, the show's
// cover, and the feed itself each time it changed.
//
//   <root>/<Show>/show.json
//   <root>/<Show>/cover.<ext>
//   <root>/<Show>/feed/<yyyyMMdd-HHmmss>.xml
//   <root>/<Show>/<yyyy-MM-dd> <Title>.<ext>
//   <root>/<Show>/<yyyy-MM-dd> <Title>.json
//   <root>/<Show>/<yyyy-MM-dd> <Title>.chapters.json
//   <root>/<Show>/<yyyy-MM-dd> <Title>.transcript.<ext>
//
// An episode is fetched once: served again, its audio may differ (advertisements are put in
// as it is fetched), so the first copy is the record, with when it was fetched and its
// SHA-256. The archive never deletes a file. It is apart from an episode's download, which
// is a player's and comes and goes: which episodes are archived is kept in `archive_files`,
// this library's alone (not synced, not in backups).

/// An episode's audio in an archive.
public struct ArchivedEpisode: Equatable, Sendable {
    public var episodeID: Int64
    /// The audio file, from the archive's root: "Show/2026-12-01 Title.mp3".
    public var path: String
    public var byteCount: Int64
    /// SHA-256 of the file as fetched, in hex.
    public var sha256: String
    public var fetchedAt: Date
    /// Whether this call fetched it, or it was there already.
    public var isNew: Bool
}

/// The archive's names and its files that aren't an episode's.
public enum EpisodeArchive: Sendable {
    /// A title as a file or folder name on any filesystem: no separators, control characters
    /// or characters Windows refuses, no leading or trailing dots or spaces, and short enough
    /// to leave room for a date, a suffix and an extension in 255 bytes.
    public static func fileName(from title: String, fallback: String = "Untitled") -> String {
        let refused = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        let cleaned = String(String.UnicodeScalarView(title.unicodeScalars.map { refused.contains($0) ? " " : $0 }))
        var name = cleaned.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        while name.utf8.count > 150 {
            name.removeLast()
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return name.isEmpty ? fallback : name
    }

    /// The day a file is named for, in UTC so every machine names it alike. Nil for the
    /// stand-in date of an episode whose feed gave none.
    static func day(_ date: Date) -> String? {
        guard date > Date.distantPast.addingTimeInterval(366 * 86_400) else { return nil }
        return stamp(date, "yyyy-MM-dd")
    }

    static func stamp(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    /// An episode's files' shared name, without an extension. A title is never left to end
    /// as one of the kinds of file beside it: "Notes.transcript" would make its record read as
    /// a transcript to a web server told to serve transcripts and not records.
    public static func episodeStem(title: String, publishedAt: Date) -> String {
        var name = fileName(from: title)
        for kind in [".chapters", ".transcript"] {
            name = name.replacingOccurrences(of: kind, with: " " + kind.dropFirst(), options: .caseInsensitive)
        }
        return [day(publishedAt) ?? "undated", name].joined(separator: " ")
    }

    /// The files the archive writes at its root, beside the shows' folders, lower-cased: a
    /// filesystem that ignores case takes "Feeds.OPML" for one of them.
    static var rootNames: Set<String> { [ArchiveFeed.indexName.lowercased()] }

    /// A short mark of a GUID or an address, for telling two files of one name apart.
    static func mark(of text: String) -> String {
        String(FeedFreshness.hash(of: Data(text.utf8)).prefix(6))
    }

    /// A show's folder under `root`, made if need be. Two shows of one title get a folder
    /// each: the second's name ends in a mark of its feed.
    public static func showFolder(title: String, feedURL: String, in root: URL) throws -> URL {
        var name = fileName(from: title, fallback: "Untitled Show")
        // A show is never named as a file the archive keeps at its root: its folder would
        // stand where the file goes.
        if rootNames.contains(name.lowercased()) { name += " (Show)" }
        var folder = root.appendingPathComponent(existingName(name, in: root), isDirectory: true)
        if let other = feed(ofShowFolder: folder), FeedIdentity.key(for: other) != FeedIdentity.key(for: feedURL) {
            let marked = "\(name) [\(mark(of: FeedIdentity.key(for: feedURL)))]"
            folder = root.appendingPathComponent(existingName(marked, in: root), isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The name of a folder already in the root that is this one but for case, or the name
    /// itself. A folder is never made beside one that differs from it only in case: a
    /// filesystem that ignores case may take that for the same folder or refuse it, and
    /// the archive reads the same on one that doesn't.
    static func existingName(_ name: String, in root: URL) -> String {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        if names.contains(name) { return name }
        return names.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? name
    }

    private static func feed(ofShowFolder folder: URL) -> String? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("show.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["feed"] as? String
    }

    /// Keeps a feed as it was fetched, in its show's folder, named for when. Called with each
    /// body that differed from the last, so the folder is the feed's history.
    public static func keepFeed(
        _ body: Data, title: String, feedURL: String, in root: URL, at date: Date = Date()
    ) throws {
        let show = try showFolder(title: title, feedURL: feedURL, in: root)
        // The folder is this feed's from now on, for a show of the same title that comes later.
        let showFile = show.appendingPathComponent("show.json")
        if !FileManager.default.fileExists(atPath: showFile.path) {
            try encoded(ArchiveShowRecord(title: title, feed: feedURL)).write(to: showFile, options: .atomic)
        }
        let folder = show.appendingPathComponent("feed", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try body.write(to: folder.appendingPathComponent(stamp(date, "yyyyMMdd-HHmmss") + ".xml"), options: .atomic)
    }

    static func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    /// The extension a linked file is kept under: its address's own where it is one of
    /// `allowed`, else `fallback`. A publisher's name for a file is never taken as it stands:
    /// beside a web server an `.html` or `.svg` would be served as a page.
    static func fileExtension(of url: URL, allowed: Set<String>, fallback: String) -> String {
        let given = url.pathExtension.lowercased()
        return allowed.contains(given) ? given : fallback
    }

    /// What audio and video an archive keeps under its own extension.
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "mp4", "m4v", "mov", "ogg", "oga", "opus", "wav", "flac"]
    static let transcriptExtensions: Set<String> = ["vtt", "srt", "json", "html", "htm", "txt"]
    static let coverExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "heic"]

    /// The extension an episode's audio is kept under, from what was fetched: the file's
    /// own first bytes where they say, else the address's extension where it is audio's,
    /// else the type the server gave, else `mp3`. Always one of `audioExtensions`, so never
    /// the name of the record, chapters, transcript or cover beside it.
    static func audioExtension(head: Data, mediaType: String?, url: URL) -> String {
        if let sniffed = sniffedAudioExtension(head) { return sniffed }
        let given = url.pathExtension.lowercased()
        if audioExtensions.contains(given) { return given }
        let type = (mediaType ?? "").split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let byType: [String: String] = [
            "audio/mpeg": "mp3", "audio/mp3": "mp3", "audio/mp4": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac",
            "audio/ogg": "ogg", "audio/opus": "opus", "audio/wav": "wav", "audio/x-wav": "wav", "audio/flac": "flac",
            "video/mp4": "mp4", "video/x-m4v": "m4v", "video/quicktime": "mov",
        ]
        return byType[type] ?? "mp3"
    }

    /// What a file's first bytes say it is, where they say it plainly.
    static func sniffedAudioExtension(_ head: Data) -> String? {
        let bytes = [UInt8](head.prefix(16))
        func starts(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + prefix.count && Array(bytes[offset ..< offset + prefix.count]) == prefix
        }
        if starts(Array("ID3".utf8)) { return "mp3" }
        if starts(Array("fLaC".utf8)) { return "flac" }
        if starts(Array("OggS".utf8)) { return "ogg" }
        if starts(Array("RIFF".utf8)), starts(Array("WAVE".utf8), at: 8) { return "wav" }
        if starts(Array("ftyp".utf8), at: 4), bytes.count >= 12 {
            let brand = String(decoding: bytes[8 ..< 12], as: UTF8.self)
            switch brand {
            case "M4A ": return "m4a"
            case "M4B ": return "m4b"
            case "qt  ": return "mov"
            case "M4V ", "M4VH", "M4VP": return "m4v"
            default: return "mp4"
            }
        }
        // An MPEG audio frame's sync: eleven bits set, then a layer that isn't reserved.
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0, bytes[1] & 0x06 != 0 {
            // ADTS (layer bits 00) is AAC; the rest is MPEG audio.
            return "mp3"
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 { return "aac" }
        return nil
    }
}

/// `show.json`: what the feed says of the show.
struct ArchiveShowRecord: Encodable {
    var title: String
    var feed: String
    var author: String?
    var description: String?
    var artwork: String?
    var website: String?
}

/// An episode's `.json`: what the feed said of it, and what was fetched.
struct ArchiveEpisodeRecord: Encodable {
    var guid: String
    var title: String
    var show: String
    var feed: String
    var published: Date?
    var duration: Double?
    /// The feed's notes as it gives them (HTML, mostly).
    var notes: String?
    var link: String?
    var artwork: String?
    var season: Int?
    var seasonName: String?
    var episodeNumber: Int?
    var episodeType: String?
    var people: [FeedPerson]?
    /// The address the audio was fetched from.
    var enclosure: String
    /// The files beside this one.
    var file: String
    var chapters: String?
    var transcript: String?
    var bytes: Int64
    var sha256: String
    var fetchedAt: Date
}

extension PodcastDatabase {
    static let archiveSchema = [
        // An episode whose audio was fetched into an archive: where, from the archive's root.
        """
        CREATE TABLE IF NOT EXISTS archive_files (
            episode_id INTEGER PRIMARY KEY REFERENCES episodes(id) ON DELETE CASCADE,
            path TEXT NOT NULL,
            bytes INTEGER NOT NULL,
            sha256 TEXT NOT NULL,
            fetched_at REAL NOT NULL
        );
        """,
    ]

    /// The episode's archived audio, as recorded: the file may since have been moved.
    public func archivedFile(episodeID: Int64) throws -> ArchivedEpisode? {
        try syncRows(
            "SELECT path, bytes, sha256, fetched_at FROM archive_files WHERE episode_id = ?;", [.int(episodeID)]
        ) { statement in
            ArchivedEpisode(
                episodeID: episodeID,
                path: string(from: statement, column: 0),
                byteCount: sqlite3_column_int64(statement, 1),
                sha256: string(from: statement, column: 2),
                fetchedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                isNew: false
            )
        }.first
    }

    /// What the feed says of an episode's size and length, for an estimate.
    func archiveSizeFacts(episodeID: Int64) throws -> (bytes: Int64?, seconds: Double?)? {
        try syncRows(
            "SELECT enclosure_bytes, COALESCE(feed_duration, duration) FROM episodes WHERE id = ?;", [.int(episodeID)]
        ) { statement in
            (
                bytes: sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 0),
                seconds: sqlite3_column_type(statement, 1) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 1)
            )
        }.first
    }

    func recordArchivedFile(_ file: ArchivedEpisode) throws {
        try syncRun(
            """
            INSERT INTO archive_files (episode_id, path, bytes, sha256, fetched_at) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(episode_id) DO UPDATE SET
                path = excluded.path, bytes = excluded.bytes, sha256 = excluded.sha256, fetched_at = excluded.fetched_at;
            """,
            [.int(file.episodeID), .text(file.path), .int(file.byteCount), .text(file.sha256), .double(file.fetchedAt.timeIntervalSince1970)]
        )
    }

    /// The episode's web page, where its feed names one.
    func pageLink(forEpisodeID episodeID: Int64) throws -> String? {
        try syncRows("SELECT link_url FROM episodes WHERE id = ?;", [.int(episodeID)]) { statement in
            optionalString(from: statement, column: 0)
        }.first ?? nil
    }
}

extension PodcastRepository {
    /// The episode's archived audio, where it was fetched before and its file is still under
    /// `root`.
    public func archivedEpisode(episodeID: Int64, in root: URL) async throws -> ArchivedEpisode? {
        guard let file = try await database.archivedFile(episodeID: episodeID),
              FileManager.default.fileExists(atPath: root.appendingPathComponent(file.path).path)
        else { return nil }
        return file
    }

    /// How much room keeping these episodes at `root` would take, with nothing fetched: each
    /// one's size as its feed gives it, or worked out from its length where the feed gives
    /// none. A feed's size is the publisher's word, so the sum is an estimate.
    public func archiveEstimate(episodeIDs: [Int64], in root: URL) async throws -> ArchiveEstimate {
        var estimate = ArchiveEstimate()
        for id in episodeIDs {
            if let kept = try await archivedEpisode(episodeID: id, in: root) {
                estimate.keptCount += 1
                estimate.keptBytes += kept.byteCount
                continue
            }
            estimate.sizes[id] = ArchiveEstimate.size(of: try await database.archiveSizeFacts(episodeID: id))
        }
        return estimate
    }

    /// Fetches the episode's audio into the archive at `root`, with what the feed says of it,
    /// its chapters and its publisher's transcript beside it. One already there is left as it
    /// is and nothing is fetched. The audio decides: a chapters file or a transcript that
    /// can't be had is passed over. With `bytesPerSecond`, the audio is taken no faster. With
    /// `keepingFree`, a fetch that would leave less room than that on the archive's disk ends
    /// as `EpisodeFileDownloadError.noRoom`, by what is arriving, whatever the feed said of
    /// its size.
    public func archiveEpisode(
        episodeID: Int64, in root: URL, bytesPerSecond: Int64? = nil, keepingFree: Int64? = nil
    ) async throws -> ArchivedEpisode {
        try await archiveEpisode(
            episodeID: episodeID, in: root, bytesPerSecond: bytesPerSecond,
            room: keepingFree.map { EpisodeFileDownload.Room(floor: $0, folder: root) }
        )
    }

    func archiveEpisode(
        episodeID: Int64, in root: URL, bytesPerSecond: Int64? = nil, room: EpisodeFileDownload.Room?,
        slowest: EpisodeFileDownload.Slowest = .standard
    ) async throws -> ArchivedEpisode {
        if let kept = try await archivedEpisode(episodeID: episodeID, in: root) { return kept }
        guard episodeID > 0, let episode = try await database.loadEpisode(episodeID: episodeID),
              let show = try await database.loadShow(id: episode.showID)
        else { throw PodcastRepositoryError.episodeNotFound }
        guard let source = MediaURL.parse(episode.audioURL) else { throw EpisodeFileDownloadError.noAudio }

        let folder = try EpisodeArchive.showFolder(title: show.title, feedURL: show.feedURL, in: root)
        await writeShowFiles(for: show, in: folder)

        // Two episodes of one day and title: the second's files carry a mark of its GUID.
        var stem = EpisodeArchive.episodeStem(title: episode.title, publishedAt: episode.publishedAt)
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(stem + ".json").path) {
            stem += " [\(EpisodeArchive.mark(of: episode.guid))]"
        }
        // Fetched under the stem alone, then named for what came: a publisher's extension
        // could be the record's (`.json`) or a page's.
        let fetched = try await EpisodeFileDownload.fetch(
            source, toFolder: folder, stem: stem, bytesPerSecond: bytesPerSecond, room: room, slowest: slowest
        ) { fetched in
            stem + "." + EpisodeArchive.audioExtension(head: fetched.head, mediaType: fetched.mediaType, url: source)
        }
        let audioName = fetched.name
        let fetchedAt = Date()

        var chaptersName: String?
        if let url = try? await database.chaptersURL(forEpisodeID: episodeID), !url.isFileURL,
           await keepLinkedFile(url, as: folder.appendingPathComponent(stem + ".chapters.json"))
        {
            chaptersName = stem + ".chapters.json"
        }
        var transcriptName: String?
        if let link = try? await database.transcriptLink(forEpisodeID: episodeID),
           let url = MediaURL.parse(link.url), !url.isFileURL
        {
            let name = stem + ".transcript." + EpisodeArchive.fileExtension(
                of: url, allowed: EpisodeArchive.transcriptExtensions, fallback: "txt"
            )
            if await keepLinkedFile(url, as: folder.appendingPathComponent(name)) {
                transcriptName = name
                // Read into the library too, so a search of the archive finds what was said.
                _ = try? await transcript(forEpisodeID: episodeID)
            }
        }

        let extras = try? await database.episodeExtras(episodeID: episodeID)
        let record = ArchiveEpisodeRecord(
            guid: episode.guid,
            title: episode.title,
            show: show.title,
            feed: show.feedURL,
            published: EpisodeArchive.day(episode.publishedAt) == nil ? nil : episode.publishedAt,
            duration: episode.feedDuration ?? episode.duration,
            notes: episode.episodeDescription.isEmpty ? nil : episode.episodeDescription,
            link: try? await database.pageLink(forEpisodeID: episodeID),
            artwork: episode.displayArtworkURL,
            season: episode.numbering.season,
            seasonName: episode.numbering.seasonName,
            episodeNumber: episode.numbering.episode,
            episodeType: episode.numbering.kind?.rawValue,
            people: extras.flatMap { $0.people.isEmpty ? nil : $0.people },
            enclosure: episode.audioURL,
            file: audioName,
            chapters: chaptersName,
            transcript: transcriptName,
            bytes: fetched.byteCount,
            sha256: fetched.sha256,
            fetchedAt: fetchedAt
        )
        try EpisodeArchive.encoded(record).write(to: folder.appendingPathComponent(stem + ".json"), options: .atomic)

        let archived = ArchivedEpisode(
            episodeID: episodeID,
            path: folder.lastPathComponent + "/" + audioName,
            byteCount: fetched.byteCount,
            sha256: fetched.sha256,
            fetchedAt: fetchedAt,
            isNew: true
        )
        try await database.recordArchivedFile(archived)
        return archived
    }

    /// `show.json` as the feed has the show now, and its cover where there isn't one yet.
    private func writeShowFiles(for show: PodcastShow, in folder: URL) async {
        let record = ArchiveShowRecord(
            title: show.title,
            feed: show.feedURL,
            author: show.author,
            description: show.summary,
            artwork: show.artworkURL,
            website: (try? await database.shareURL(forShowID: show.id)).flatMap { $0 }?.absoluteString
        )
        if let data = try? EpisodeArchive.encoded(record) {
            try? data.write(to: folder.appendingPathComponent("show.json"), options: .atomic)
        }
        let hasCover = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .contains { $0.hasPrefix("cover.") }
        if !hasCover, let address = show.artworkURL, let url = MediaURL.parse(address), !url.isFileURL {
            let name = "cover." + EpisodeArchive.fileExtension(of: url, allowed: EpisodeArchive.coverExtensions, fallback: "jpg")
            _ = await keepLinkedFile(url, as: folder.appendingPathComponent(name))
        }
    }

    /// Fetches a file a feed links to, as published, and keeps it. False where it can't be had.
    private nonisolated func keepLinkedFile(_ url: URL, as destination: URL) async -> Bool {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let (data, response) = try? await CappedFetch.data(
            for: request, limit: 32 * 1024 * 1024, deadline: 60, kind: .linked
        ),
            let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode), !data.isEmpty
        else { return false }
        return (try? data.write(to: destination, options: .atomic)) != nil
    }

    /// The network's feed fetcher, handing each feed body that differed from the last to
    /// `keep` with the address it came from and the feed read from it: for a host that keeps
    /// feeds as they were (`EpisodeArchive.keepFeed`).
    public static func networkFeedFetcher(
        keeping keep: @escaping @Sendable (URL, Data, ParsedFeed) -> Void
    ) -> FeedFetcher {
        { url, previous, cachePolicy in
            try await fetchFeedIfChanged(at: url, since: previous, cachePolicy: cachePolicy, keeping: keep)
        }
    }
}

/// What keeping some episodes would take, before any is fetched.
public struct ArchiveEstimate: Sendable, Equatable {
    /// How an episode's size is known.
    public enum Size: Sendable, Equatable {
        /// The feed gives it.
        case stated(Int64)
        /// Worked out from the episode's length.
        case fromLength(Int64)
        /// The feed gives neither a size nor a length.
        case unknown

        public var bytes: Int64 {
            switch self {
            case .stated(let bytes), .fromLength(let bytes): bytes
            case .unknown: 0
            }
        }
    }

    /// Each episode still to fetch, by id.
    public var sizes: [Int64: Size] = [:]
    /// Those in the archive already, and what they take.
    public var keptCount = 0
    public var keptBytes: Int64 = 0

    public init() {}

    public var bytes: Int64 { sizes.values.reduce(0) { $0 + $1.bytes } }
    public var statedCount: Int { sizes.values.count { if case .stated = $0 { true } else { false } } }
    public var fromLengthCount: Int { sizes.values.count { if case .fromLength = $0 { true } else { false } } }
    public var unknownCount: Int { sizes.values.count { $0 == .unknown } }

    /// A second of audio where only the length is known: 128 kbps, the usual for speech in MP3.
    public static let bytesPerSecond: Double = 16_000
    /// A feed's size under this is not one: publishers write 0, 1 or a made-up small number.
    public static let leastStatedBytes: Int64 = 100_000

    static func size(of facts: (bytes: Int64?, seconds: Double?)?) -> Size {
        if let bytes = facts?.bytes, bytes >= leastStatedBytes { return .stated(bytes) }
        if let seconds = facts?.seconds, seconds > 0 { return .fromLength(Int64(seconds * bytesPerSecond)) }
        return .unknown
    }
}
