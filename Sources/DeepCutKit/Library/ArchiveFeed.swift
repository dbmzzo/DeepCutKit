// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// An archive served back: each show's folder gets a `feed.xml` that lists the episodes kept
// there, their audio at the address the folder is served at, so any podcast app can follow
// the archive and play an episode its publisher has since taken down. The feeds are plain
// files, written again only when they change; a web server does the serving.
//
// An archive's feed is a show of its own beside the publisher's: its title says so, and it
// carries no `podcast:guid`, which would name the publisher's show.

/// What `writeArchiveFeeds` wrote.
public struct ArchiveFeedsWritten: Sendable, Equatable {
    public struct Feed: Sendable, Equatable {
        public var showID: Int64
        /// The feed's own title: the show's, marked as its archive.
        public var title: String
        /// Where the feed is served.
        public var address: String
        /// The feed's path under the served address, percent-encoded as in `address`: what a
        /// host prints, as the served address ends in a secret.
        public var servedPath: String
        public var episodeCount: Int
        /// Whether the file differs from what was there.
        public var isChanged: Bool
    }

    public var feeds: [Feed] = []
    /// Where the list of every feed in the archive is served, as OPML.
    public var indexAddress: String?
    /// The list's path under the served address.
    public var indexPath: String?
}

/// The text of an archive's feeds.
public enum ArchiveFeed: Sendable {
    public static let fileName = "feed.xml"
    public static let indexName = "feeds.opml"

    struct Channel: Sendable {
        var title: String
        var author: String?
        var description: String?
        var website: String?
        /// The cover's file, from the archive's root.
        var coverPath: String?
        /// The feed's own file, from the archive's root.
        var feedPath: String
    }

    struct Item: Sendable {
        var guid: String
        var title: String
        var published: Date?
        var duration: Double?
        var notes: String?
        var link: String?
        var season: Int?
        var episode: Int?
        var kind: String?
        var people: [FeedPerson] = []
        /// The audio's file, from the archive's root, and its size.
        var path: String
        var bytes: Int64
        var chaptersPath: String?
        var transcriptPath: String?
    }

    /// The title an archive's feed gives a show.
    public static func title(ofShow title: String) -> String {
        "\(title) (Archive)"
    }

    /// Where a file of the archive is served: each part of its path percent-encoded, so a
    /// name with spaces, an ampersand or a dash of any kind is an address.
    public static func address(of path: String, servedAt base: URL) -> String {
        var root = base.absoluteString
        while root.hasSuffix("/") { root.removeLast() }
        return root + "/" + encodedPath(path)
    }

    /// A path of the archive as it goes after the served address.
    public static func encodedPath(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        // Letters outside ASCII are in `alphanumerics` and must still be encoded.
        allowed = allowed.intersection(CharacterSet(charactersIn: Unicode.Scalar(0) ..< Unicode.Scalar(128)))
        return path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0)
        }.joined(separator: "/")
    }

    static func xml(channel: Channel, items: [Item], servedAt base: URL) -> String {
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0" xmlns:atom="http://www.w3.org/2005/Atom">"#,
            "<channel>",
            "<title>\(escaped(channel.title))</title>",
            #"<atom:link rel="self" type="application/rss+xml" href="\#(escaped(address(of: channel.feedPath, servedAt: base)))"/>"#,
            // A copy for its keeper: no directory should list it.
            "<itunes:block>yes</itunes:block>",
        ]
        if let website = channel.website, !website.isEmpty { lines.append("<link>\(escaped(website))</link>") }
        if let author = channel.author, !author.isEmpty { lines.append("<itunes:author>\(escaped(author))</itunes:author>") }
        lines.append("<description>\(characterData(channel.description ?? ""))</description>")
        if let cover = channel.coverPath {
            lines.append(#"<itunes:image href="\#(escaped(address(of: cover, servedAt: base)))"/>"#)
        }
        for item in items {
            lines.append("<item>")
            lines.append("<title>\(escaped(item.title))</title>")
            lines.append(#"<guid isPermaLink="false">\#(escaped(item.guid))</guid>"#)
            if let published = item.published {
                lines.append("<pubDate>\(EpisodeArchive.stamp(published, "EEE, dd MMM yyyy HH:mm:ss Z"))</pubDate>")
            }
            if let link = item.link, !link.isEmpty { lines.append("<link>\(escaped(link))</link>") }
            if let notes = item.notes, !notes.isEmpty { lines.append("<description>\(characterData(notes))</description>") }
            if let duration = item.duration, duration > 0 {
                lines.append("<itunes:duration>\(Int(duration.rounded()))</itunes:duration>")
            }
            if let season = item.season { lines.append("<itunes:season>\(season)</itunes:season>") }
            if let episode = item.episode { lines.append("<itunes:episode>\(episode)</itunes:episode>") }
            if let kind = item.kind { lines.append("<itunes:episodeType>\(escaped(kind))</itunes:episodeType>") }
            for person in item.people {
                var attributes = ""
                if !person.role.isEmpty { attributes += #" role="\#(escaped(person.role))""# }
                if !person.group.isEmpty { attributes += #" group="\#(escaped(person.group))""# }
                if let image = person.imageURL { attributes += #" img="\#(escaped(image))""# }
                if let link = person.linkURL { attributes += #" href="\#(escaped(link))""# }
                lines.append("<podcast:person\(attributes)>\(escaped(person.name))</podcast:person>")
            }
            if let chapters = item.chaptersPath {
                lines.append(#"<podcast:chapters url="\#(escaped(address(of: chapters, servedAt: base)))" type="application/json+chapters"/>"#)
            }
            if let transcript = item.transcriptPath {
                lines.append(#"<podcast:transcript url="\#(escaped(address(of: transcript, servedAt: base)))" type="\#(mediaType(ofPath: transcript))"/>"#)
            }
            lines.append(#"<enclosure url="\#(escaped(address(of: item.path, servedAt: base)))" length="\#(item.bytes)" type="\#(mediaType(ofPath: item.path))"/>"#)
            lines.append("</item>")
        }
        lines += ["</channel>", "</rss>", ""]
        return lines.joined(separator: "\n")
    }

    /// Every feed of an archive, for an app to take in at once.
    static func opml(feeds: [(title: String, address: String)]) -> String {
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<opml version="2.0">"#,
            "<head><title>Archive</title></head>",
            "<body>",
        ]
        for feed in feeds {
            lines.append(#"<outline type="rss" text="\#(escaped(feed.title))" title="\#(escaped(feed.title))" xmlUrl="\#(escaped(feed.address))"/>"#)
        }
        lines += ["</body>", "</opml>", ""]
        return lines.joined(separator: "\n")
    }

    static func escaped(_ value: String) -> String {
        // Control characters XML has no way to write are left out.
        String(value.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\n" || $0 == "\t" }.map(Character.init))
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Text as it stands (HTML, mostly), in a CDATA section; one that would end the section
    /// early is split there.
    static func characterData(_ value: String) -> String {
        let text = String(value.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\n" || $0 == "\t" || $0 == "\r" }.map(Character.init))
        return "<![CDATA[" + text.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>") + "]]>"
    }

    static func mediaType(ofPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mp3": "audio/mpeg"
        case "m4a", "m4b", "aac": "audio/mp4"
        case "ogg", "oga", "opus": "audio/ogg"
        case "wav": "audio/wav"
        case "flac": "audio/flac"
        case "mp4", "m4v": "video/mp4"
        case "mov": "video/quicktime"
        case "vtt": "text/vtt"
        case "srt": "application/x-subrip"
        case "json": "application/json"
        case "html", "htm": "text/html"
        case "txt": "text/plain"
        default: "application/octet-stream"
        }
    }

    /// Writes `text` only where the file differs, so a web server goes on saying a feed that
    /// has nothing new is unchanged. True where it was written.
    static func write(_ text: String, to file: URL) throws -> Bool {
        let data = Data(text.utf8)
        if let current = try? Data(contentsOf: file), current == data { return false }
        try data.write(to: file, options: .atomic)
        return true
    }
}

extension PodcastDatabase {
    /// A show's archived audio, as recorded: the episode, its file from the archive's root,
    /// and the file's size.
    func archivedFiles(showID: Int64) throws -> [(episodeID: Int64, path: String, bytes: Int64)] {
        try syncRows(
            """
            SELECT a.episode_id, a.path, a.bytes FROM archive_files a
            JOIN episodes e ON e.id = a.episode_id WHERE e.show_id = ?;
            """,
            [.int(showID)]
        ) { statement in
            (sqlite3_column_int64(statement, 0), string(from: statement, column: 1), sqlite3_column_int64(statement, 2))
        }
    }
}

extension PodcastRepository {
    /// Writes a feed into the folder of each of these shows that has audio kept under `root`,
    /// with the archive's files at `base`, the address `root` is served at; then the list of
    /// every feed the archive holds, at its top. A show with nothing kept gets none.
    public func writeArchiveFeeds(showIDs: [Int64], in root: URL, servedAt base: URL) async throws -> ArchiveFeedsWritten {
        var written = ArchiveFeedsWritten()
        let files = FileManager.default
        for showID in showIDs {
            guard let show = try await database.loadShow(id: showID) else { continue }
            let kept = try await database.archivedFiles(showID: showID)
                .filter { files.fileExists(atPath: root.appendingPathComponent($0.path).path) }
            // The show's folder is where its audio is, whatever its title has become since.
            guard let folderName = kept.first?.path.split(separator: "/").first.map(String.init) else { continue }
            let folder = root.appendingPathComponent(folderName, isDirectory: true)
            let names = (try? files.contentsOfDirectory(atPath: folder.path)) ?? []

            var items: [ArchiveFeed.Item] = []
            for file in kept {
                guard let episode = try await database.loadEpisode(episodeID: file.episodeID) else { continue }
                let audioName = (file.path as NSString).lastPathComponent
                let directory = (file.path as NSString).deletingLastPathComponent
                let stem = (audioName as NSString).deletingPathExtension
                let beside = directory == folderName ? names : ((try? files.contentsOfDirectory(atPath: root.appendingPathComponent(directory).path)) ?? [])
                let chapters = beside.first { $0 == stem + ".chapters.json" }
                let transcript = beside.first { $0.hasPrefix(stem + ".transcript.") }
                let extras = try? await database.episodeExtras(episodeID: file.episodeID)
                items.append(ArchiveFeed.Item(
                    guid: episode.guid,
                    title: episode.title,
                    published: EpisodeArchive.day(episode.publishedAt) == nil ? nil : episode.publishedAt,
                    duration: episode.feedDuration ?? episode.duration,
                    notes: episode.episodeDescription,
                    link: try? await database.pageLink(forEpisodeID: file.episodeID),
                    season: episode.numbering.season,
                    episode: episode.numbering.episode,
                    kind: episode.numbering.kind?.rawValue,
                    people: extras?.people ?? [],
                    path: file.path,
                    bytes: file.bytes,
                    chaptersPath: chapters.map { directory + "/" + $0 },
                    transcriptPath: transcript.map { directory + "/" + $0 }
                ))
            }
            guard !items.isEmpty else { continue }
            // Newest first, as a publisher's feed is; one with no date comes last.
            items.sort {
                let (a, b) = ($0.published ?? .distantPast, $1.published ?? .distantPast)
                return a != b ? a > b : $0.guid < $1.guid
            }
            let feedPath = folderName + "/" + ArchiveFeed.fileName
            let channel = ArchiveFeed.Channel(
                title: ArchiveFeed.title(ofShow: show.title),
                author: show.author,
                description: show.summary,
                website: (try? await database.shareURL(forShowID: show.id)).flatMap { $0 }?.absoluteString,
                coverPath: names.first { $0.hasPrefix("cover.") }.map { folderName + "/" + $0 },
                feedPath: feedPath
            )
            let changed = try ArchiveFeed.write(
                ArchiveFeed.xml(channel: channel, items: items, servedAt: base), to: root.appendingPathComponent(feedPath)
            )
            written.feeds.append(ArchiveFeedsWritten.Feed(
                showID: showID, title: channel.title, address: ArchiveFeed.address(of: feedPath, servedAt: base),
                servedPath: ArchiveFeed.encodedPath(feedPath), episodeCount: items.count, isChanged: changed
            ))
        }

        // The list is of every feed in the archive, not only the ones written just now.
        var listed: [(title: String, address: String)] = []
        for name in ((try? files.contentsOfDirectory(atPath: root.path)) ?? []).sorted() {
            let feed = root.appendingPathComponent(name).appendingPathComponent(ArchiveFeed.fileName)
            guard files.fileExists(atPath: feed.path) else { continue }
            let title = written.feeds.first { $0.address == ArchiveFeed.address(of: name + "/" + ArchiveFeed.fileName, servedAt: base) }?.title
                ?? ArchiveFeed.title(ofShow: name)
            listed.append((title, ArchiveFeed.address(of: name + "/" + ArchiveFeed.fileName, servedAt: base)))
        }
        if !listed.isEmpty {
            _ = try ArchiveFeed.write(ArchiveFeed.opml(feeds: listed), to: root.appendingPathComponent(ArchiveFeed.indexName))
            written.indexAddress = ArchiveFeed.address(of: ArchiveFeed.indexName, servedAt: base)
            written.indexPath = ArchiveFeed.encodedPath(ArchiveFeed.indexName)
        }
        return written
    }
}
