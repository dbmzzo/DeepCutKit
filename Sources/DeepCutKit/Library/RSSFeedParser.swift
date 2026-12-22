// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public enum RSSFeedParserError: LocalizedError, Sendable {
    case invalidFeed
    case noEpisodes

    public var errorDescription: String? {
        switch self {
        case .invalidFeed:
            return String(localized: "This isn’t a feed \(EngineHost.name) can read.", bundle: .module)
        case .noEpisodes:
            return String(localized: "This show has no episodes to play yet.", bundle: .module)
        }
    }
}

enum RSSFeedParser: Sendable {
    /// Strict first. A feed that isn't well-formed XML gets one more try after `FeedRepair`
    /// fixes the mistakes publishers commonly make — other podcast apps read these feeds, so a
    /// show that failed here simply went missing. What can't be read even so (a web page, as
    /// often as not) is `invalidFeed`, not the XML parser's own error, so it is said as that.
    static func parse(data: Data, sourceURL: URL) throws -> ParsedFeed {
        do {
            return try parseWellFormed(data: data, sourceURL: sourceURL)
        } catch let error as NSError where error.domain == XMLParser.errorDomain {
            guard let repaired = FeedRepair.repaired(data), repaired != data,
                  let feed = try? parseWellFormed(data: repaired, sourceURL: sourceURL)
            else { throw RSSFeedParserError.invalidFeed }
            return feed
        }
    }

    private static func parseWellFormed(data: Data, sourceURL: URL) throws -> ParsedFeed {
        let delegate = FeedParserDelegate(sourceURL: sourceURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate

        guard parser.parse() else {
            throw parser.parserError ?? RSSFeedParserError.invalidFeed
        }

        return try delegate.buildFeed()
    }
}

/// The ways real feeds break XML that are safe to mend: a byte-order mark or whitespace before
/// the declaration, HTML's named entities (`&nbsp;`, `&bull;`), which XML doesn't define, a
/// bare `&` in text, and control characters XML forbids. CDATA sections are otherwise left
/// exactly as they are, since `&` is literal there.
enum FeedRepair: Sendable {
    /// The parser refuses a text block past 10 MB, which failed a whole feed over one episode's
    /// notes (20 MB of them, mostly inline images). Cut to this, the notes still read.
    static let maxCDATALength = 1_000_000

    static func repaired(_ data: Data) -> Data? {
        guard var text = decode(data) else {
            return nil
        }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        // One bell or escape character in one title failed the whole feed; dropped, it reads.
        // Not even CDATA may hold them.
        if text.unicodeScalars.contains(where: isForbidden) {
            var scalars = String.UnicodeScalarView()
            scalars.append(contentsOf: text.unicodeScalars.lazy.filter { !isForbidden($0) })
            text = String(scalars)
        }
        text = String(text.drop(while: { $0.isWhitespace }))
        // Re-encoded as UTF-8 below, so say so.
        text = text.replacingOccurrences(
            of: #"(<\?xml[^>]*encoding=)["'][^"']*["']"#,
            with: "$1\"UTF-8\"",
            options: .regularExpression
        )

        var output = ""
        var rest = Substring(text)
        while let open = rest.range(of: "<![CDATA[") {
            output += fixEntities(String(rest[..<open.lowerBound]))
            let afterOpen = rest[open.lowerBound...]
            if let close = afterOpen.range(of: "]]>") {
                let content = afterOpen[open.upperBound..<close.lowerBound]
                if content.utf8.count > maxCDATALength {
                    output += "<![CDATA[" + content.prefix(maxCDATALength) + "]]>"
                } else {
                    output += afterOpen[..<close.upperBound]
                }
                rest = afterOpen[close.upperBound...]
            } else {
                output += afterOpen
                rest = ""
            }
        }
        output += fixEntities(String(rest))
        return Data(output.utf8)
    }

    /// What XML 1.0 allows nowhere, even written as a reference: C0 controls other than tab, line
    /// feed and carriage return, and the non-characters U+FFFE and U+FFFF.
    private static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        isForbidden(code: scalar.value)
    }

    /// `isForbidden` for a reference's number, which can also name a surrogate half or a code
    /// point past Unicode's end, neither of them a character.
    private static func isForbidden(code: UInt32) -> Bool {
        switch code {
        case 0x09, 0x0A, 0x0D: false
        case 0 ..< 0x20, 0xD800 ... 0xDFFF, 0xFFFE, 0xFFFF: true
        default: code > 0x10FFFF
        }
    }

    /// The feed as text. UTF-8 when it is; otherwise the encoding its declaration names; with
    /// none, UTF-8 with its few bad bytes dropped: one stray byte once read the whole feed as
    /// Latin-1, garbling every accented letter in it. Text that's mostly not UTF-8 at all is read
    /// as Windows Latin-1, which is what such feeds turn out to be.
    static func decode(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) {
            return text
        }
        if let declared = declaredEncoding(of: data), declared != .utf8,
           let text = String(data: data, encoding: declared) {
            return text
        }
        let lossy = String(decoding: data, as: UTF8.self)
        // Bad stretches, not bad bytes: one broken three-byte sequence counted three times, and a
        // mostly-English feed with two accents and one stray sequence was read as Latin-1.
        var badRuns = 0
        var validNonASCII = 0
        var isInBadRun = false
        for scalar in lossy.unicodeScalars {
            if scalar == "\u{FFFD}" {
                if !isInBadRun { badRuns += 1 }
                isInBadRun = true
            } else {
                isInBadRun = false
                if !scalar.isASCII { validNonASCII += 1 }
            }
        }
        let nonASCII = data.lazy.filter { $0 >= 0x80 }.count
        // In Latin-1 nearly every high byte is a bad sequence and few make valid UTF-8; in UTF-8
        // with a stray byte, few are bad and the accents decode.
        if badRuns * 4 < nonASCII || (validNonASCII > 0 && validNonASCII >= badRuns) {
            var scalars = String.UnicodeScalarView()
            scalars.append(contentsOf: lossy.unicodeScalars.lazy.filter { $0 != "\u{FFFD}" })
            return String(scalars)
        }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    /// The encoding `<?xml … encoding="…"?>` names, when it's one Foundation knows.
    private static func declaredEncoding(of data: Data) -> String.Encoding? {
        guard let head = String(data: data.prefix(256), encoding: .ascii) ?? String(data: data.prefix(256), encoding: .isoLatin1),
              let match = head.firstMatch(of: /<\?xml[^>]*encoding\s*=\s*["']([^"']+)["']/)
        else { return nil }
        #if canImport(Darwin)
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(String(match.1) as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        #else
        // Without Core Foundation's table of names: the ones feeds are seen to declare.
        return switch String(match.1).lowercased() {
        case "utf-8", "utf8": .utf8
        case "utf-16": .utf16
        case "iso-8859-1", "latin1", "iso8859-1": .isoLatin1
        case "iso-8859-2": .isoLatin2
        case "windows-1252", "cp1252": .windowsCP1252
        case "windows-1250": .windowsCP1250
        case "windows-1251": .windowsCP1251
        case "us-ascii", "ascii": .ascii
        case "shift_jis", "shift-jis": .shiftJIS
        case "euc-jp": .japaneseEUC
        default: nil
        }
        #endif
    }

    private static let xmlEntities: Set<String> = ["amp", "lt", "gt", "quot", "apos"]

    /// HTML entities feeds use, as code points; anything else named is escaped instead.
    private static let htmlEntities: [String: Int] = [
        "nbsp": 160, "iexcl": 161, "cent": 162, "pound": 163, "euro": 8364, "yen": 165, "copy": 169,
        "laquo": 171, "raquo": 187, "reg": 174, "deg": 176, "plusmn": 177, "middot": 183, "frac12": 189,
        "iquest": 191, "times": 215, "divide": 247, "szlig": 223, "trade": 8482, "bull": 8226,
        "hellip": 8230, "ndash": 8211, "mdash": 8212, "lsquo": 8216, "rsquo": 8217, "sbquo": 8218,
        "ldquo": 8220, "rdquo": 8221, "bdquo": 8222, "dagger": 8224, "prime": 8242, "larr": 8592,
        "rarr": 8594, "agrave": 224, "aacute": 225, "acirc": 226, "atilde": 227, "auml": 228,
        "aring": 229, "aelig": 230, "ccedil": 231, "egrave": 232, "eacute": 233, "ecirc": 234,
        "euml": 235, "igrave": 236, "iacute": 237, "icirc": 238, "iuml": 239, "ntilde": 241,
        "ograve": 242, "oacute": 243, "ocirc": 244, "otilde": 245, "ouml": 246, "oslash": 248,
        "ugrave": 249, "uacute": 250, "ucirc": 251, "uuml": 252, "yacute": 253, "Agrave": 192,
        "Aacute": 193, "Acirc": 194, "Auml": 196, "Aring": 197, "Ccedil": 199, "Egrave": 200,
        "Eacute": 201, "Ntilde": 209, "Ouml": 214, "Oslash": 216, "Uuml": 220
    ]

    private static func fixEntities(_ segment: String) -> String {
        guard segment.contains("&") else { return segment }
        let pattern = #"&(?:([A-Za-z][A-Za-z0-9]*);|#([0-9]+);|#[xX]([0-9A-Fa-f]+);)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return segment }
        let source = segment as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: segment, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let whole = source.substring(with: match.range)
            if whole == "&" {
                result += "&amp;"
            } else if match.range(at: 1).location != NSNotFound {
                let name = source.substring(with: match.range(at: 1))
                if xmlEntities.contains(name) {
                    result += whole
                } else if let code = htmlEntities[name] {
                    result += "&#\(code);"
                } else {
                    result += "&amp;" + name + ";"
                }
            } else if match.range(at: 2).location != NSNotFound || match.range(at: 3).location != NSNotFound,
                      numericReference(match, in: source).map(isForbidden(code:)) ?? true {
                // `&#7;` or `&#xFFFE;` is as forbidden as the character itself, and a number too
                // big to be any character names none.
            } else {
                result += whole
            }
            cursor = match.range.location + match.range.length
        }
        result += source.substring(from: cursor)
        return result
    }

    private static func numericReference(_ match: NSTextCheckingResult, in source: NSString) -> UInt32? {
        if match.range(at: 2).location != NSNotFound {
            return UInt32(source.substring(with: match.range(at: 2)))
        }
        if match.range(at: 3).location != NSNotFound {
            return UInt32(source.substring(with: match.range(at: 3)), radix: 16)
        }
        return nil
    }

    /// Text a feed escaped twice ("Black &amp;amp; White" arrives as "Black &amp; White"):
    /// the XML escapes undone again while one is left over. Again, not once more: a title in
    /// CDATA that was escaped twice anyway still read "&amp;" after one pass. Titles only, and
    /// the cost is accepted: a title that really says "&amp;" in words reads "&".
    static func unescapingTwiceEscaped(_ text: String) -> String {
        var result = text
        // Bounded, though each pass shortens the text: three covers every feed seen.
        for _ in 0 ..< 3 {
            guard let once = unescapingOnce(result) else { break }
            result = once
        }
        return result
    }

    /// One pass of the XML escapes; nil when there's none to undo.
    private static func unescapingOnce(_ text: String) -> String? {
        guard text.contains("&"), text.range(of: #"&(amp|lt|gt|quot|apos|#[0-9]+|#x[0-9A-Fa-f]+);"#, options: .regularExpression) != nil else {
            return nil
        }
        var result = text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        if let regex = try? NSRegularExpression(pattern: #"&#([0-9]+|x[0-9A-Fa-f]+);"#) {
            let source = result as NSString
            var decoded = ""
            var cursor = 0
            for match in regex.matches(in: result, range: NSRange(location: 0, length: source.length)) {
                decoded += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                let body = source.substring(with: match.range(at: 1))
                let value = body.hasPrefix("x") ? UInt32(body.dropFirst(), radix: 16) : UInt32(body)
                if let value, isForbidden(code: value) {
                    // Dropped, as the first pass over the feed drops them: decoded here, a NUL
                    // or a stray surrogate came back into the title.
                } else if let value, let scalar = Unicode.Scalar(value) {
                    decoded += String(Character(scalar))
                } else {
                    decoded += source.substring(with: match.range)
                }
                cursor = match.range.location + match.range.length
            }
            decoded += source.substring(from: cursor)
            result = decoded
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}

private final class FeedParserDelegate: NSObject, XMLParserDelegate {
    private struct ItemBuilder {
        var guid: String = ""
        var title: String = ""
        var description: String = ""
        var encodedContent: String = ""
        var audioURL: String = ""
        var audioByteCount: Int64?

        /// `<description>` and `<content:encoded>` are both the episode body,
        /// and a feed that ships both usually puts the full markup in
        /// `content:encoded` and a flattened or truncated copy in
        /// `<description>` — several large shows' feeds
        /// send a tag-free `<description>` and keep their links and lists in
        /// `content:encoded`. Prefer whichever carries more, which keeps feeds
        /// that fill in only one of the two working unchanged.
        var body: String {
            encodedContent.count >= description.count ? encodedContent : description
        }
        var publishedAt: Date?
        var duration: TimeInterval?
        var artworkURL: String = ""
        var linkURL: String = ""
        var chaptersURL: String = ""
        var transcripts: [ParsedTranscriptLink] = []
        var itunesSeason: Int?
        var itunesEpisode: Int?
        var podcastSeason: Int?
        var podcastSeasonName: String?
        var podcastEpisode: Int?
        var kind: EpisodeNumbering.Kind?
        var extras = EpisodeFeedExtras()

        /// Podcasting 2.0's tags before the iTunes ones where a feed gives both: they are the
        /// newer and carry a season's name. A name goes only with the season it was given for.
        var numbering: EpisodeNumbering {
            let season = podcastSeason ?? itunesSeason
            return EpisodeNumbering(
                season: season,
                seasonName: podcastSeason != nil ? podcastSeasonName : nil,
                episode: podcastEpisode ?? itunesEpisode,
                kind: kind
            )
        }
    }

    /// The `name` of the `<podcast:season>` being read, given in its opening tag.
    private var pendingSeasonName: String?
    private var channelIsSerial = false

    // Podcasting 2.0's other tags. A person's name is its text, read at its end; its
    // attributes wait here from its start.
    private var pendingPerson: FeedPerson?
    private var channelExtras = ShowFeedExtras()
    private var channelPodcastGUID = ""
    private var channelNewFeedURL = ""
    private var isInsidePodroll = false
    /// Whether the funding being read was taken at its start: the label of one refused there
    /// must not land on the one before it.
    private var tookFunding = false

    // How many of each a feed may give; past these the rest are ignored.
    static let maxPeople = 30
    static let maxFunding = 5
    static let maxPodroll = 50
    /// A label or a person's name is a few words at most.
    static let shortTextLimit = 200
    /// How often a show comes out is a word or two, drawn on a line among others.
    static let frequencyLimit = 40
    /// A picture's or a link's address past this is no address: it is dropped, not cut.
    static let addressLimit = 2_048

    /// An item lists a handful of transcripts at most; a feed that lists hundreds is ignored past this.
    private static let maxTranscriptsPerItem = 8

    private let sourceURL: URL

    private var isInsideItem = false
    /// The channel's `<image>` carries a `<link>` of its own, which isn't the show's website.
    private var isInsideImage = false
    /// Atom names its author in a nested `<name>`.
    private var isInsideAuthor = false
    /// Inside a Podcasting 2.0 `<podcast:liveItem>`: a live show announced in the channel, with a
    /// title and description of its own that aren't the show's. It isn't an episode either.
    private var isInsideLiveItem = false
    private var currentElementName = ""
    private var textBuffer = ""

    /// A title with runs of spaces closed up: a character the repair removed, or a stray one in
    /// the feed, left two spaces that the row drew.
    static func singleSpaced(_ title: String) -> String {
        title.contains("  ") ? title.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression) : title
    }

    /// The most of a show's or an episode's title kept. A title travels into the watch's
    /// replies, Now Playing and sync, so one feed's endless title would
    /// crowd out everything else there.
    static let titleLimit = 1_000

    /// A title as kept: single-spaced and at most `titleLimit` characters.
    static func keptTitle(_ title: String) -> String {
        singleSpaced(title.count > titleLimit ? String(title.prefix(titleLimit)) : title)
    }

    private var channelTitle = ""
    /// Whether the document is a feed at all: well-formed XML that isn't (an HTML page) read as a
    /// feed with no episodes, and said so.
    private var sawFeedElement = false
    private var channelAuthor = ""
    /// The channel's `<itunes:owner><itunes:name>`: its credit where `itunes:author` is empty,
    /// as directories credit the show to its maker (a followed show is matched to a directory's
    /// answer by a name in common).
    private var channelOwnerName = ""
    private var channelSummary = ""
    private var channelArtworkURL = ""
    private var channelWebsiteURL = ""

    private var currentItem = ItemBuilder()
    private var parsedItems: [ItemBuilder] = []

    init(sourceURL: URL) {
        self.sourceURL = sourceURL
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let element = (qName ?? elementName).lowercased()
        currentElementName = element
        textBuffer = ""
        if element == "rss" || element == "feed" || element == "channel" || element == "rdf:rdf" {
            sawFeedElement = true
        }

        if element == "podcast:liveitem" {
            isInsideLiveItem = true
            return
        }

        if isInsideLiveItem {
            return
        }

        startPodcastingElement(element, attributes: attributeDict)

        // Atom's `<entry>` is RSS's `<item>`.
        if element == "item" || element == "entry" {
            isInsideItem = true
            currentItem = ItemBuilder()
            pendingSeasonName = nil
            return
        }

        if element == "image" {
            isInsideImage = true
        }

        if element == "author" {
            isInsideAuthor = true
        }

        if isInsideItem, element == "enclosure", let enclosureURL = attributeDict["url"], !enclosureURL.isEmpty {
            currentItem.audioURL = enclosureURL
            currentItem.audioByteCount = attributeDict["length"]
                .flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
                .flatMap { $0 > 0 ? $0 : nil }
        }

        if isInsideItem, element == "podcast:season" {
            pendingSeasonName = attributeDict["name"]
        }

        if isInsideItem, element == "podcast:chapters", let url = attributeDict["url"], Self.isWebURL(url) {
            currentItem.chaptersURL = url
        }

        if isInsideItem, element == "podcast:transcript", let url = attributeDict["url"], Self.isWebURL(url),
           currentItem.transcripts.count < Self.maxTranscriptsPerItem {
            currentItem.transcripts.append(ParsedTranscriptLink(
                url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                type: attributeDict["type"]?.lowercased() ?? "",
                language: attributeDict["language"] ?? "",
                rel: attributeDict["rel"]?.lowercased() ?? ""
            ))
        }

        // Atom links carry their address in `href`: the audio as `rel="enclosure"`, the page as
        // `alternate` (or no `rel`). RSS `<link>` has text instead, and no `href`.
        if element == "link", let href = attributeDict["href"], !href.isEmpty {
            let rel = attributeDict["rel"]?.lowercased() ?? "alternate"
            if isInsideItem {
                if rel == "enclosure", currentItem.audioURL.isEmpty {
                    currentItem.audioURL = href
                } else if rel == "alternate", currentItem.linkURL.isEmpty, Self.isWebURL(href) {
                    currentItem.linkURL = href
                }
            } else if rel == "alternate", channelWebsiteURL.isEmpty, Self.isWebURL(href) {
                channelWebsiteURL = href
            }
        }

        if element == "itunes:image", let imageURL = attributeDict["href"], !imageURL.isEmpty,
           imageURL.utf8.count <= Self.addressLimit {
            if isInsideItem {
                currentItem.artworkURL = imageURL
            } else {
                channelArtworkURL = imageURL
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    // A CDATA section is text like any other. Apple's parser hands it to `foundCharacters` when
    // this is absent; the open-source Foundation drops it, so it is taken here on both.
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        textBuffer += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName qName: String?
    ) {
        let element = (qName ?? elementName).lowercased()
        let value = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)

        if element == "image" {
            isInsideImage = false
        }
        if element == "author" {
            isInsideAuthor = false
        }
        if element == "podcast:liveitem" {
            isInsideLiveItem = false
        }
        if element == "podcast:podroll" {
            isInsidePodroll = false
        }
        if !isInsideLiveItem {
            endPodcastingElement(element, value: value)
        }

        guard !value.isEmpty, !isInsideLiveItem else {
            if element == "item" || element == "entry" {
                finalizeItem()
            }
            currentElementName = ""
            return
        }

        if isInsideItem {
            switch element {
            case "guid":
                currentItem.guid = value
            case "id" where currentItem.guid.isEmpty:
                currentItem.guid = value
            case "title":
                currentItem.title = Self.keptTitle(FeedRepair.unescapingTwiceEscaped(value))
            case "summary", "content":
                if currentItem.description.isEmpty {
                    currentItem.description = value
                }
            case "published":
                currentItem.publishedAt = DateParsers.parsePubDate(value) ?? currentItem.publishedAt
            case "updated" where currentItem.publishedAt == nil:
                currentItem.publishedAt = DateParsers.parsePubDate(value)
            case "description":
                if currentItem.description.isEmpty {
                    currentItem.description = value
                }
            case "content:encoded":
                if currentItem.encodedContent.isEmpty {
                    currentItem.encodedContent = value
                }
            case "pubdate":
                currentItem.publishedAt = DateParsers.parsePubDate(value)
            case "itunes:duration":
                currentItem.duration = DateParsers.parseDuration(value)
            case "itunes:season":
                currentItem.itunesSeason = EpisodeNumbering.number(from: value, allowsZero: true)
            case "itunes:episode":
                currentItem.itunesEpisode = EpisodeNumbering.number(from: value)
            case "podcast:season":
                currentItem.podcastSeason = EpisodeNumbering.number(from: value, allowsZero: true)
                currentItem.podcastSeasonName = EpisodeNumbering.seasonName(from: pendingSeasonName)
                pendingSeasonName = nil
            case "podcast:episode":
                currentItem.podcastEpisode = EpisodeNumbering.number(from: value)
            case "itunes:episodetype":
                currentItem.kind = EpisodeNumbering.Kind(rawValue: value.lowercased())
            // Plain `<link>` only: `atom:link` is the feed's own address, carried in an attribute.
            case "link" where currentItem.linkURL.isEmpty && Self.isWebURL(value):
                currentItem.linkURL = value
            default:
                break
            }
        } else {
            switch element {
            case "title" where channelTitle.isEmpty:
                channelTitle = Self.keptTitle(FeedRepair.unescapingTwiceEscaped(value))
            case "name" where isInsideAuthor && channelAuthor.isEmpty:
                channelAuthor = value
            case "subtitle" where channelSummary.isEmpty:
                channelSummary = value
            case "itunes:type":
                channelIsSerial = value.lowercased() == "serial"
            case "podcast:guid" where channelPodcastGUID.isEmpty:
                channelPodcastGUID = String(value.prefix(Self.shortTextLimit))
            case "itunes:new-feed-url" where channelNewFeedURL.isEmpty && Self.isWebURL(value):
                channelNewFeedURL = value
            case "itunes:author", "author":
                if channelAuthor.isEmpty {
                    channelAuthor = value
                }
            case "itunes:name" where channelOwnerName.isEmpty:
                channelOwnerName = String(value.prefix(Self.shortTextLimit))
            case "description":
                if channelSummary.isEmpty {
                    channelSummary = value
                }
            case "url" where currentElementName == "url" && channelArtworkURL.isEmpty:
                // Allows classic <image><url> tags.
                channelArtworkURL = value
            case "link" where !isInsideImage && channelWebsiteURL.isEmpty && Self.isWebURL(value):
                channelWebsiteURL = value
            default:
                break
            }
        }

        if element == "item" || element == "entry" {
            finalizeItem()
        }

        currentElementName = ""
    }

    /// A link from a public feed into this device or its network (a router's admin page, say),
    /// dropped: the feed's audio, art and chapters are fetched as soon as rows draw, and the
    /// redirect rule only caught them on a second hop. A feed served on the local network keeps
    /// its local links. A link that isn't http(s) is dropped from any feed.
    private func publicFeedLink(_ link: String) -> String {
        // A `file:` link would have the device read its own files as audio or art.
        guard Self.isWebURL(link.trimmingCharacters(in: .whitespacesAndNewlines)) else { return "" }
        guard let feedHost = sourceURL.host(), !PrivateAddress.isPrivate(host: feedHost),
              let host = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines))?.host(),
              PrivateAddress.isPrivate(host: host)
        else { return link }
        return ""
    }

    func buildFeed() throws -> ParsedFeed {
        // GUIDs the feed gives to more than one episode, found before any is named: naming the
        // first bare and the rest by their audio made an episode's identity depend on where it
        // sat in the feed, so a new item under an old GUID took over the old episode's row.
        var audioByGUID: [String: Set<String>] = [:]
        for item in parsedItems where !item.guid.isEmpty {
            let audioURL = publicFeedLink(item.audioURL)
            if !audioURL.isEmpty { audioByGUID[item.guid, default: []].insert(audioURL) }
        }
        var audioUses: [String: Int] = [:]
        /// What's been listed already, by identity: an item that repeats one exactly (same GUID
        /// and audio, or no GUID and the same audio and title) is the feed listing it twice.
        var listed: Set<String> = []
        let episodes: [ParsedEpisode] = parsedItems.enumerated().compactMap { index, rawItem -> ParsedEpisode? in
            var item = rawItem
            item.audioURL = publicFeedLink(item.audioURL)
            item.artworkURL = publicFeedLink(item.artworkURL)
            item.chaptersURL = publicFeedLink(item.chaptersURL)
            item.transcripts.removeAll { publicFeedLink($0.url).isEmpty }
            item.extras = publicLinks(in: item.extras)
            guard !item.audioURL.isEmpty else {
                return nil
            }
            let repeatKey = item.guid.isEmpty
                ? "\u{1}\(item.audioURL)\u{1}\(item.title)"
                : "\(item.guid)\u{1}\(item.audioURL)"
            guard listed.insert(repeatKey).inserted else {
                return nil
            }

            // No date, or none that reads: kept at the start of time but in feed order (newest
            // listed first), so these sort together in the order the publisher gave them, and
            // the date is shown as unknown rather than as the year 1.
            let published = item.publishedAt
                ?? Date.distantPast.addingTimeInterval(TimeInterval(parsedItems.count - index))
            let trimmedTitle = item.title.isEmpty ? String(localized: "Untitled Episode", bundle: .module) : item.title

            // A GUID is the episode's identity, but some feeds reuse one; each episode under a
            // reused GUID is told apart by its audio, whichever is listed first. With no GUID the
            // audio is the identity, independent of the date (which earlier builds used, so a
            // better date parse would have duplicated the episode).
            let identifier: String
            var legacyPrefix: String?
            var alternate: String?
            if !item.guid.isEmpty {
                let byAudio = "\(item.guid)#\(item.audioURL)"
                let isReused = (audioByGUID[item.guid]?.count ?? 0) > 1
                identifier = isReused ? byAudio : item.guid
                alternate = isReused ? item.guid : byAudio
            } else {
                let uses = audioUses[item.audioURL, default: 0]
                audioUses[item.audioURL] = uses + 1
                identifier = uses == 0 ? "audio:\(item.audioURL)" : "audio:\(item.audioURL)#\(uses)"
                legacyPrefix = "\(item.audioURL)|"
            }

            var episode = ParsedEpisode(
                guid: identifier,
                title: trimmedTitle,
                description: item.body,
                audioURL: item.audioURL,
                publishedAt: published,
                duration: item.duration,
                artworkURL: item.artworkURL.isEmpty ? nil : item.artworkURL,
                linkURL: item.linkURL.isEmpty ? nil : item.linkURL,
                chaptersURL: item.chaptersURL.isEmpty ? nil : item.chaptersURL,
                transcript: ParsedTranscriptLink.preferred(from: item.transcripts),
                numbering: item.numbering,
                extras: item.extras,
                legacyGUIDPrefix: legacyPrefix,
                alternateGUID: alternate
            )
            episode.audioByteCount = item.audioByteCount
            return episode
        }
        .sorted { (lhs: ParsedEpisode, rhs: ParsedEpisode) in
            lhs.publishedAt > rhs.publishedAt
        }

        guard sawFeedElement else {
            throw RSSFeedParserError.invalidFeed
        }
        guard !episodes.isEmpty else {
            throw RSSFeedParserError.noEpisodes
        }

        var feed = ParsedFeed(
            title: channelTitle.isEmpty ? sourceURL.host ?? sourceURL.absoluteString : channelTitle,
            author: !channelAuthor.isEmpty ? channelAuthor : (channelOwnerName.isEmpty ? nil : channelOwnerName),
            summary: channelSummary.isEmpty ? nil : channelSummary,
            artworkURL: publicFeedLink(channelArtworkURL).isEmpty ? nil : publicFeedLink(channelArtworkURL),
            episodes: episodes,
            websiteURL: channelWebsiteURL.isEmpty ? nil : channelWebsiteURL,
            isSerial: channelIsSerial
        )
        feed.extras = publicLinks(in: channelExtras)
        feed.podcastGUID = channelPodcastGUID.isEmpty ? nil : channelPodcastGUID
        let moved = publicFeedLink(channelNewFeedURL)
        feed.newFeedURL = moved.isEmpty || FeedIdentity.key(for: moved) == FeedIdentity.key(for: sourceURL.absoluteString) ? nil : moved
        feed.extras.newFeedURL = feed.newFeedURL
        return feed
    }

    // MARK: - Podcasting 2.0's people, funding, frequency and podroll

    private func startPodcastingElement(_ element: String, attributes: [String: String]) {
        switch element {
        case "podcast:person":
            pendingPerson = FeedPerson(
                name: "",
                role: Self.shortText(attributes["role"])?.lowercased() ?? "",
                group: Self.shortText(attributes["group"])?.lowercased() ?? "",
                imageURL: attributes["img"].flatMap(Self.webURL),
                linkURL: attributes["href"].flatMap(Self.webURL)
            )
        case "podcast:funding":
            tookFunding = false
            guard let url = attributes["url"].flatMap(Self.webURL) else { return }
            if isInsideItem {
                guard currentItem.extras.funding.count < Self.maxFunding else { return }
                currentItem.extras.funding.append(FeedFunding(url: url))
            } else {
                guard channelExtras.funding.count < Self.maxFunding else { return }
                channelExtras.funding.append(FeedFunding(url: url))
            }
            tookFunding = true
        case "podcast:updatefrequency" where !isInsideItem:
            channelExtras.updateFrequency = FeedUpdateFrequency(
                text: "",
                rrule: Self.shortText(attributes["rrule"]),
                isComplete: attributes["complete"]?.lowercased() == "true"
            )
        case "podcast:podroll" where !isInsideItem:
            isInsidePodroll = true
        case "podcast:remoteitem" where isInsidePodroll && channelExtras.podroll.count < Self.maxPodroll:
            let guid = Self.shortText(attributes["feedguid"] ?? attributes["feedGuid"])
            let url = (attributes["feedurl"] ?? attributes["feedUrl"]).flatMap(Self.webURL)
            guard guid != nil || url != nil else { return }
            channelExtras.podroll.append(FeedRemoteItem(feedGUID: guid, feedURL: url))
        default:
            break
        }
    }

    private func endPodcastingElement(_ element: String, value: String) {
        switch element {
        case "podcast:person":
            defer { pendingPerson = nil }
            guard var person = pendingPerson, let name = Self.shortText(value) else { return }
            person.name = Self.keptTitle(Self.withoutTags(FeedRepair.unescapingTwiceEscaped(name)))
            guard !person.name.isEmpty else { return }
            if isInsideItem {
                if currentItem.extras.people.count < Self.maxPeople { currentItem.extras.people.append(person) }
            } else if channelExtras.people.count < Self.maxPeople {
                channelExtras.people.append(person)
            }
        case "podcast:funding":
            defer { tookFunding = false }
            guard tookFunding, let label = Self.shortText(value) else { return }
            if isInsideItem {
                if !currentItem.extras.funding.isEmpty {
                    currentItem.extras.funding[currentItem.extras.funding.count - 1].label = label
                }
            } else if !channelExtras.funding.isEmpty {
                channelExtras.funding[channelExtras.funding.count - 1].label = label
            }
        case "podcast:updatefrequency" where !isInsideItem:
            if let text = Self.shortText(value) {
                channelExtras.updateFrequency?.text = String(text.prefix(Self.frequencyLimit))
            } else if channelExtras.updateFrequency?.rrule == nil {
                channelExtras.updateFrequency = nil
            }
        default:
            break
        }
    }

    /// Every address the extras hold, by `publicFeedLink`'s rule: a link the rule drops is
    /// dropped, and an entry that is nothing without its link goes with it.
    private func publicLinks(in extras: EpisodeFeedExtras) -> EpisodeFeedExtras {
        var extras = extras
        extras.people = extras.people.map(publicLinks(in:))
        extras.funding = extras.funding.compactMap(publicLink(in:))
        return extras
    }

    private func publicLinks(in extras: ShowFeedExtras) -> ShowFeedExtras {
        var extras = extras
        extras.people = extras.people.map(publicLinks(in:))
        extras.funding = extras.funding.compactMap(publicLink(in:))
        extras.podroll = extras.podroll.compactMap { item in
            var item = item
            item.feedURL = item.feedURL.flatMap(nonEmptyPublicLink)
            return item.feedURL == nil && item.feedGUID == nil ? nil : item
        }
        if extras.updateFrequency?.text.isEmpty == true { extras.updateFrequency = nil }
        return extras
    }

    private func publicLinks(in person: FeedPerson) -> FeedPerson {
        var person = person
        person.imageURL = person.imageURL.flatMap(nonEmptyPublicLink)
        person.linkURL = person.linkURL.flatMap(nonEmptyPublicLink)
        return person
    }

    private func publicLink(in funding: FeedFunding) -> FeedFunding? {
        nonEmptyPublicLink(funding.url).map { FeedFunding(url: $0, label: funding.label) }
    }

    private func nonEmptyPublicLink(_ link: String) -> String? {
        let kept = publicFeedLink(link)
        return kept.isEmpty ? nil : kept
    }

    private static func webURL(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.utf8.count <= addressLimit && isWebURL(trimmed) ? trimmed : nil
    }

    /// A name with any markup taken out: a feed that writes one as `<b>Ann</b>` means Ann.
    static func withoutTags(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^<>]{1,200}>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shortText(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(shortTextLimit))
    }

    /// Only http(s): a share link has to open in a browser.
    private static func isWebURL(_ value: String) -> Bool {
        guard let scheme = URL(string: value)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private func finalizeItem() {
        parsedItems.append(currentItem)
        currentItem = ItemBuilder()
        isInsideItem = false
    }
}

enum DateParsers: Sendable {
    /// RFC 822 dates as feeds actually write them. The weekday is dropped before parsing (it's
    /// optional, sometimes wrong, sometimes missing its space), so these formats start at the day.
    private static let pubDateFormatters: [DateFormatter] = {
        [
            "d MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm Z",
            "d MMMM yyyy HH:mm:ss Z",
            "d MMMM yyyy HH:mm Z",
            "d MMM yy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss",
            "d MMM yyyy HH:mm",
            "d MMMM yyyy HH:mm:ss",
            "d MMMM yyyy HH:mm",
            "d MMM yyyy",
            "d MMMM yyyy",
            "MMM d, yyyy HH:mm:ss Z",
            "MMM d, yyyy",
            "MMMM d, yyyy",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss.SSSZ",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd HH:mm:ss Z",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd"
        ].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            return formatter
        }
    }()

    /// The zone names RFC 822 allows, and a few more feeds use, as offsets — `DateFormatter`
    /// reads none of them reliably, and `PDT`/`EST` alone left whole shows undated.
    private static let zoneOffsets: [String: String] = [
        "UT": "+0000", "UTC": "+0000", "GMT": "+0000", "Z": "+0000",
        "EST": "-0500", "EDT": "-0400", "CST": "-0600", "CDT": "-0500",
        "MST": "-0700", "MDT": "-0600", "PST": "-0800", "PDT": "-0700",
        "BST": "+0100", "CET": "+0100", "CEST": "+0200", "EET": "+0200", "EEST": "+0300",
        "JST": "+0900", "KST": "+0900", "AEST": "+1000", "AEDT": "+1100"
    ]

    static func parsePubDate(_ rawValue: String) -> Date? {
        var text = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard !text.isEmpty else { return nil }

        // A leading weekday, with or without its comma and space: "Sun, ", "Sunday,", "Sun,11".
        text = text.replacingOccurrences(of: "^[A-Za-z]+,\\s*", with: "", options: .regularExpression)
        // "4th October" reads as "4 October".
        text = text.replacingOccurrences(
            of: "\\b(\\d{1,2})(st|nd|rd|th)\\b",
            with: "$1",
            options: [.regularExpression, .caseInsensitive]
        )
        if let zone = text.range(of: "[A-Za-z]{1,4}$", options: .regularExpression),
           let offset = zoneOffsets[text[zone].uppercased()] {
            text.replaceSubrange(zone, with: offset)
        }

        for formatter in pubDateFormatters {
            if let date = formatter.date(from: text) {
                return date
            }
        }

        // Hand-typed dates: a month misspelled past its first three letters ("Octover") or an
        // ordinal typed twice ("20th nd September"). Left undated, a show's newest episodes sank
        // below hundreds of older ones. Tried only once the strict reading fails.
        let repaired = text
            .replacingOccurrences(of: "\\b(\\d{1,2}) (st|nd|rd|th)\\b", with: "$1", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(
                of: "\\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\\b",
                with: "$1",
                options: [.regularExpression, .caseInsensitive]
            )
        guard repaired != text else { return nil }
        for formatter in pubDateFormatters {
            if let date = formatter.date(from: repaired) {
                return date
            }
        }
        return nil
    }

    static func parseDuration(_ rawValue: String) -> TimeInterval? {
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return nil
        }

        if let seconds = TimeInterval(normalized) {
            return sanitizedDuration(seconds)
        }

        let parts = normalized.split(separator: ":").compactMap { TimeInterval($0) }
        guard !parts.isEmpty else {
            return nil
        }

        if parts.count == 3 {
            return sanitizedDuration(parts[0] * 3600 + parts[1] * 60 + parts[2])
        }
        if parts.count == 2 {
            return sanitizedDuration(parts[0] * 60 + parts[1])
        }
        if parts.count == 1 {
            return sanitizedDuration(parts[0])
        }

        // "1:2:3:4" is not a duration in any convention; it used to read as one second.
        return nil
    }

    /// Nothing longer than this is an episode; a feed that says otherwise says nothing.
    private static let longestDuration: TimeInterval = 366 * 24 * 3600

    /// `TimeInterval("inf")`, `"nan"` and `"1e300"` all parse, and each one crashed the row that
    /// drew it when it was turned into an `Int`. A length that isn't finite, positive and
    /// plausible is treated as absent.
    private static func sanitizedDuration(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds.isFinite, seconds >= 0, seconds <= longestDuration else {
            return nil
        }
        return seconds
    }
}
