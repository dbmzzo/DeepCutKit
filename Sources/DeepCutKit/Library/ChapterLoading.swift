// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Pure chapter-extraction helpers: AVAsset chapter groups first, ID3 fallback if the asset has none.
/// Stateless and `nonisolated` so callers (e.g. `PlayerController`) can invoke from a detached `Task`
/// and drop the result back on the main actor.
public enum ChapterLoading: Sendable {
    #if canImport(AVFoundation)
    public static func loadChapters(
        from asset: AVAsset,
        sourceURL: URL,
        assetDuration: TimeInterval?
    ) async -> [EpisodeChapter] {
        let assetChapters = await loadAVAssetChapters(
            from: asset,
            assetDuration: assetDuration
        )
        if !assetChapters.isEmpty {
            return assetChapters
        }

        return await ID3ChapterParser.loadChapters(
            from: sourceURL,
            assetDuration: assetDuration
        )
    }
    #endif

    /// Podcasting 2.0 chapters: the JSON file a feed item's `<podcast:chapters>` names. Used
    /// when the audio carries no chapters of its own. Empty when it can't be fetched or read.
    public static func loadJSONChapters(from url: URL, assetDuration: TimeInterval?) async -> [EpisodeChapter] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        // A chapters file is a few KB; the cap keeps a hostile one from filling memory.
        guard let (data, response) = try? await CappedFetch.data(for: request, limit: 16 * 1024 * 1024, kind: .linked),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true
        else { return [] }
        return jsonChapters(from: data, assetDuration: assetDuration)
    }

    /// `{"version": "1.2.0", "chapters": [{"startTime": 0, "title": "…", "endTime"?, "toc"?}]}`.
    /// Chapters marked `"toc": false` are for artwork or links only and stay out of the list.
    static func jsonChapters(from data: Data, assetDuration: TimeInterval?) -> [EpisodeChapter] {
        struct File: Decodable {
            struct Chapter: Decodable {
                let startTime: Double
                let endTime: Double?
                let title: String?
                let toc: Bool?
            }
            let chapters: [Chapter]
        }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { return [] }
        let listed = file.chapters
            .filter { $0.toc != false && $0.startTime.isFinite && $0.startTime >= 0 }
            .sorted { $0.startTime < $1.startTime }

        return listed.enumerated().map { index, chapter in
            let title = chapter.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = title.isEmpty ? String(localized: "Chapter \(index + 1)", bundle: .module) : title
            let nextStart = listed.indices.contains(index + 1) ? listed[index + 1].startTime : nil
            return EpisodeChapter(
                id: "\(WholeSeconds.of(chapter.startTime))::\(name)",
                title: name,
                startTime: chapter.startTime,
                endTime: chapter.endTime ?? nextStart ?? assetDuration
            )
        }
    }

    #if canImport(AVFoundation)
    private static func loadAVAssetChapters(
        from asset: AVAsset,
        assetDuration: TimeInterval?
    ) async -> [EpisodeChapter] {
        guard let availableLocales = try? await asset.load(.availableChapterLocales),
              let chapterLocale = bestMatchingChapterLocale(
                  from: availableLocales,
                  preferredLanguageIdentifiers: Locale.preferredLanguages
              ) else {
            return []
        }

        let groups = (try? await asset.loadChapterMetadataGroups(
            withTitleLocale: chapterLocale
        )) ?? []

        return await mapChapterMetadataGroups(
            groups,
            assetDuration: assetDuration
        )
    }

    private static func mapChapterMetadataGroups(
        _ groups: [AVTimedMetadataGroup],
        assetDuration: TimeInterval?
    ) async -> [EpisodeChapter] {
        let sortedGroups = groups
            .sorted { lhs, rhs in
                CMTimeCompare(lhs.timeRange.start, rhs.timeRange.start) < 0
            }

        var extracted: [(title: String, startTime: TimeInterval, explicitEnd: TimeInterval?)] = []
        extracted.reserveCapacity(sortedGroups.count)

        for (index, group) in sortedGroups.enumerated() {
            let startTime = CMTimeGetSeconds(group.timeRange.start)
            guard startTime.isFinite, startTime >= 0 else {
                continue
            }

            let explicitEnd: TimeInterval?
            let duration = CMTimeGetSeconds(group.timeRange.duration)
            if duration.isFinite, duration > 0 {
                explicitEnd = startTime + duration
            } else {
                explicitEnd = nil
            }

            extracted.append((
                title: await chapterTitle(from: group, fallbackIndex: index + 1),
                startTime: startTime,
                explicitEnd: explicitEnd
            ))
        }

        return extracted.enumerated().map { index, chapter in
            let nextStartTime = extracted.indices.contains(index + 1)
                ? extracted[index + 1].startTime
                : nil
            let resolvedEndTime = chapter.explicitEnd ?? nextStartTime ?? assetDuration

            return EpisodeChapter(
                id: "\(WholeSeconds.of(chapter.startTime))::\(chapter.title)",
                title: chapter.title,
                startTime: chapter.startTime,
                endTime: resolvedEndTime
            )
        }
    }

    private static func chapterTitle(
        from group: AVTimedMetadataGroup,
        fallbackIndex: Int
    ) async -> String {
        for item in group.items {
            if let identifier = item.identifier,
               String(describing: identifier).lowercased().contains("title"),
               let value = await metadataStringValue(from: item),
               !value.isEmpty {
                return value
            }

            if let commonKey = item.commonKey,
               String(describing: commonKey).lowercased().contains("title"),
               let value = await metadataStringValue(from: item),
               !value.isEmpty {
                return value
            }
        }

        for item in group.items {
            if let firstValue = await metadataStringValue(from: item),
               !firstValue.isEmpty {
                return firstValue
            }
        }

        return String(localized: "Chapter \(fallbackIndex)", bundle: .module)
    }

    private static func metadataStringValue(from item: AVMetadataItem) async -> String? {
        if let stringValue = try? await item.load(.stringValue) {
            return stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return nil
    }

    private static func bestMatchingChapterLocale(
        from availableLocales: [Locale],
        preferredLanguageIdentifiers: [String]
    ) -> Locale? {
        guard !availableLocales.isEmpty else {
            return nil
        }

        let normalizedAvailable = availableLocales.map { locale in
            (
                locale,
                locale.identifier
                    .replacingOccurrences(of: "_", with: "-")
                    .lowercased()
            )
        }

        for preferredIdentifier in preferredLanguageIdentifiers {
            let normalizedPreferred = preferredIdentifier
                .replacingOccurrences(of: "_", with: "-")
                .lowercased()

            if let exactMatch = normalizedAvailable.first(where: { $0.1 == normalizedPreferred })?.0 {
                return exactMatch
            }

            if let preferredLanguage = normalizedPreferred.split(separator: "-").first.map(String.init),
               let languageMatch = normalizedAvailable.first(where: { _, identifier in
                   identifier == preferredLanguage || identifier.hasPrefix(preferredLanguage + "-")
               })?.0 {
                return languageMatch
            }
        }

        return availableLocales.first
    }
    #endif
}

/// A publisher's transcript, fetched from the address a feed item's `<podcast:transcript>` gives
/// and read into lines. The parsers are pure, and what the tests call.
enum TranscriptLoading: Sendable {
    enum Failure: ReaderFacingError, Sendable {
        /// The server answered with something other than the file.
        case unavailable
        /// The file had no words in it that could be read.
        case unreadable

        /// Said where the transcript is opened or refreshed: "Something went wrong" said
        /// neither.
        var errorDescription: String? {
            switch self {
            case .unavailable: String(localized: "The publisher’s transcript file isn’t there.", bundle: .module)
            case .unreadable: String(localized: "The publisher’s file has no text in it.", bundle: .module)
            }
        }
    }

    /// A long episode's captions run to a few hundred KB; the cap keeps a hostile file from
    /// filling memory.
    static let byteLimit = 8 * 1024 * 1024

    /// `reloading` asks the host again, past any cached copy, as a Refresh does.
    static func load(from url: URL, type: String, reloading: Bool = false) async throws -> EpisodeTranscript {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        if reloading { request.cachePolicy = .reloadIgnoringLocalCacheData }
        let (data, response) = try await CappedFetch.data(for: request, limit: byteLimit, deadline: 30, kind: .linked)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.unavailable
        }
        guard let transcript = transcript(from: data, type: type, url: url.absoluteString) else {
            throw Failure.unreadable
        }
        return transcript
    }

    /// The file as lines. The feed's type is a hint only: hosts send captions as `text/plain`
    /// and JSON as `text/html`, so the file itself is looked at first.
    static func transcript(from data: Data, type: String, url: String = "") -> EpisodeTranscript? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let body = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let start = body.drop { $0.isWhitespace || $0 == "\u{FEFF}" }

        let cues: [TranscriptCue]
        var isTimed = true
        if start.hasPrefix("WEBVTT") {
            cues = captionCues(from: body)
        } else if start.hasPrefix("{") || start.hasPrefix("[") {
            cues = jsonCues(from: data)
        } else if body.contains("-->") {
            cues = captionCues(from: body)
        } else {
            isTimed = false
            let format = ParsedTranscriptLink.Format(type: type, url: url)
            let looksLikeHTML = start.hasPrefix("<") || format == .html
            let plain = looksLikeHTML ? (EpisodeDescriptionFormatter.plainText(body) ?? "") : body
            cues = paragraphs(from: plain)
        }
        guard !cues.isEmpty else { return nil }
        return EpisodeTranscript(cues: bounded(isTimed ? lines(joining: cues) : cues), isTimed: isTimed)
    }

    /// The most lines kept, and the most of one line: far past any real episode's, and short
    /// of what a file made to be large would store and index.
    static let maximumCues = 20_000
    static let maximumCueLength = 20_000

    /// The lines within those bounds, numbered in the order they stand: sorted by time, a
    /// file whose cues were out of order kept its old numbers.
    static func bounded(_ cues: [TranscriptCue]) -> [TranscriptCue] {
        cues.prefix(maximumCues).enumerated().map { index, cue in
            var cue = cue
            cue.id = index
            if cue.text.count > maximumCueLength {
                cue.text = String(cue.text.prefix(maximumCueLength))
            }
            return cue
        }
    }

    // MARK: Captions (WebVTT and SRT)

    /// WebVTT and SRT differ in what matters here only by the decimal mark in a time, so one
    /// reader takes both: blocks separated by blank lines, each with a `start --> end` line and
    /// the words under it. Anything without a time line (the header, NOTE and STYLE blocks, an
    /// SRT counter) is passed over.
    static func captionCues(from body: String) -> [TranscriptCue] {
        var cues: [TranscriptCue] = []
        /// The cues whose speaker was read out of their words, with the words as they were.
        var guessed: [Int: String] = [:]
        for block in body.components(separatedBy: "\n\n") {
            let blockLines = block.split(separator: "\n", omittingEmptySubsequences: true)
            guard let timing = blockLines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let times = blockLines[timing].components(separatedBy: "-->")
            guard times.count == 2, let start = seconds(times[0]),
                  // Settings (`align:start`) follow the end time after a space.
                  let endText = times[1].split(separator: " ", omittingEmptySubsequences: true).first
            else { continue }

            // A cue's words by voice: one run for most, two where a cue holds two `<v>` tags,
            // which used to be given whole to the first. A line with no tag carries on the
            // voice before it in the cue.
            var runs: [(speaker: String?, text: String)] = []
            for line in blockLines[(timing + 1)...] {
                for segment in voiceSegments(of: String(line)) {
                    if let last = runs.last, segment.speaker == nil || segment.speaker == last.speaker {
                        runs[runs.count - 1].text = last.text + " " + segment.text
                    } else {
                        runs.append(segment)
                    }
                }
            }
            let end = seconds(String(endText))
            for (index, run) in runs.enumerated() {
                var speaker = run.speaker
                var text = run.text.trimmingCharacters(in: .whitespaces)
                // "Name: words", as hosts write a speaker into SRT, which has no tag for one.
                // Kept only if the name comes round again (below).
                if speaker == nil, index == 0, let named = leadingSpeaker(in: text) {
                    guessed[cues.count] = text
                    speaker = named.speaker
                    text = named.rest
                }
                guard !text.isEmpty else { continue }
                // A second voice an instant after the first, so the two keep their order.
                cues.append(TranscriptCue(
                    id: cues.count, start: start + Double(index) * 0.001, end: end, speaker: speaker, text: text
                ))
            }
        }
        // A name read out of the words is a guess. A speaker's comes round again, or opens the
        // file (one voice, named once); "Breaking News: the firm said", once and partway
        // through, does neither, and was shown as someone called Breaking News.
        var timesNamed: [String: Int] = [:]
        for index in guessed.keys {
            timesNamed[cues[index].speaker ?? "", default: 0] += 1
        }
        for (index, original) in guessed where index > 0 && timesNamed[cues[index].speaker ?? ""] == 1 {
            cues[index].speaker = nil
            cues[index].text = original
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// `1:02:03.456`, `02:03.456` or SRT's `01:02:03,456` as seconds.
    static func seconds(_ text: String) -> TimeInterval? {
        let parts = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part), value.isFinite, value >= 0 else { return nil }
            total = total * 60 + value
        }
        return total
    }

    /// A caption line without its markup (`<v Name>`, `<c.class>`, `<00:01.000>`, `<i>`), its
    /// entities read, as the stretches each voice it names has: one for most lines.
    private static func voiceSegments(of line: String) -> [(speaker: String?, text: String)] {
        // Every entity, named or numbered (`&rsquo;`, `&#8217;`), as the notes are decoded: six
        // were known here, and the rest showed as typed.
        func read(_ text: String) -> String {
            HTMLEntityDecoder.decode(text).replacingOccurrences(of: "\u{00A0}", with: " ")
        }
        guard line.contains("<") || line.contains("&") else { return [(nil, line)] }
        var segments: [(speaker: String?, text: String)] = []
        var speaker: String?
        var text = ""
        func endSegment() {
            let words = read(text)
            if !words.trimmingCharacters(in: .whitespaces).isEmpty {
                segments.append((speaker, words))
            }
            text = ""
        }
        var rest = Substring(line)
        while let open = rest.firstIndex(of: "<") {
            text += rest[..<open]
            guard let close = rest[open...].firstIndex(of: ">") else {
                rest = rest[open...]
                break
            }
            let tag = rest[rest.index(after: open)..<close]
            if tag.hasPrefix("v ") || tag.hasPrefix("v.") {
                let name = tag.drop { $0 != " " }.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    endSegment()
                    speaker = name
                }
            }
            rest = rest[rest.index(after: close)...]
        }
        text += rest
        endSegment()
        return segments
    }

    /// "Jane Doe: and so on" → the name and the rest. Only a short, capitalised opening counts,
    /// so "So here's the thing: it didn't" stays words.
    private static func leadingSpeaker(in text: String) -> (speaker: String, rest: String)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let name = text[..<colon]
        let rest = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let words = name.split(separator: " ")
        guard !rest.isEmpty, (1...3).contains(words.count), name.count <= 32,
              words.allSatisfy({ $0.first?.isUppercase == true }),
              !name.contains(where: { $0.isNumber })
        else { return nil }
        return (String(name), rest)
    }

    // MARK: Podcasting 2.0 JSON

    /// `{"version": "1.0.0", "segments": [{"startTime": 0.5, "endTime": 2, "speaker"?, "body": "…"}]}`.
    /// Whisper's own output (`start`, `end`, `text`) is read too, as hosts publish it unchanged.
    static func jsonCues(from data: Data) -> [TranscriptCue] {
        struct File: Decodable {
            struct Segment: Decodable {
                let startTime: Double?
                let start: Double?
                let endTime: Double?
                let end: Double?
                let speaker: String?
                let body: String?
                let text: String?
            }
            let segments: [Segment]
        }
        let segments: [File.Segment]
        if let file = try? JSONDecoder().decode(File.self, from: data) {
            segments = file.segments
        } else if let bare = try? JSONDecoder().decode([File.Segment].self, from: data) {
            segments = bare
        } else {
            return []
        }
        var cues: [TranscriptCue] = []
        for segment in segments {
            let text = (segment.body ?? segment.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let start = segment.startTime ?? segment.start, start.isFinite, start >= 0, !text.isEmpty else { continue }
            let speaker = segment.speaker?.trimmingCharacters(in: .whitespaces)
            cues.append(TranscriptCue(
                id: cues.count, start: start, end: segment.endTime ?? segment.end,
                speaker: speaker?.isEmpty == false ? speaker : nil, text: text
            ))
        }
        return cues.sorted { $0.start < $1.start }
    }

    // MARK: Lines

    /// Captions come a few words at a time, JSON often a word at a time. Joined here into lines
    /// to read: a line ends when the speaker changes, at a pause, at a sentence's end once it
    /// has some length, or when it is long whatever the sentence is doing.
    static func lines(joining cues: [TranscriptCue]) -> [TranscriptCue] {
        var result: [TranscriptCue] = []
        var speaker: String?
        /// When the last cue joined ended, or started if the file gives no ends.
        var lastTime = 0.0
        for cue in cues {
            // A caption names its speaker once and leaves it off until it changes.
            let cueSpeaker = cue.speaker ?? speaker
            if var last = result.last,
               cueSpeaker == speaker,
               cue.start - lastTime < 2,
               last.text.count + cue.text.count < 240,
               !(last.text.count >= 80 && (last.text.last.map { ".?!…".contains($0) } ?? false)) {
                // A word-level file gives punctuation its own segment.
                let joinsTight = cue.text.count == 1 && ".,?!;:".contains(cue.text)
                last.text += (joinsTight ? "" : " ") + cue.text
                last.end = cue.end ?? last.end
                result[result.count - 1] = last
            } else {
                var line = cue
                line.id = result.count
                line.speaker = cueSpeaker
                result.append(line)
            }
            speaker = cueSpeaker
            lastTime = max(cue.end ?? cue.start, cue.start)
        }
        return result
    }

    /// Untimed text as paragraphs: at blank lines, or at every line when there are none.
    static func paragraphs(from text: String) -> [TranscriptCue] {
        let separator = text.contains("\n\n") ? "\n\n" : "\n"
        var cues: [TranscriptCue] = []
        for paragraph in text.components(separatedBy: separator) {
            let trimmed = paragraph
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            cues.append(TranscriptCue(id: cues.count, start: 0, end: nil, speaker: nil, text: trimmed))
        }
        return cues
    }
}
