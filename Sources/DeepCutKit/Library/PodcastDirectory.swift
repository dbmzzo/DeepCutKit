// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Where show search looks, picked in Settings. Shared Apple Podcasts links always go to Apple
/// whatever the pick, since they carry an Apple id.
public enum PodcastDirectory: String, CaseIterable, Identifiable, Sendable {
    case apple
    case podcastIndex
    /// Apple and Podcast Index together, the reader's own choice to send the words to both.
    case both

    public static let defaultsKey = "podcastDirectory"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .apple: return "Apple Podcasts"
        case .podcastIndex: return "Podcast Index"
        case .both: return String(localized: "Both", bundle: .module)
        }
    }

    /// Whether Apple is one of the directories asked, so its store is a choice that matters.
    public var asksApple: Bool { self != .podcastIndex }

    /// Whether this build carries a Podcast Index key. Without one Settings leaves the choice out.
    public static var offersPodcastIndex: Bool { PodcastIndexCredentials.bundled != nil }

    /// The directory searches go to: the saved pick, or Apple when nothing is saved or the pick
    /// is Podcast Index and this build has no key for it.
    public static func current(
        in defaults: UserDefaults = EngineHost.defaults,
        podcastIndexAvailable: Bool = offersPodcastIndex
    ) -> PodcastDirectory {
        guard let raw = defaults.string(forKey: defaultsKey),
              let saved = PodcastDirectory(rawValue: raw)
        else {
            return .apple
        }
        return saved.inEffect(podcastIndexAvailable: podcastIndexAvailable)
    }

    /// The directory a saved pick actually means: Podcast Index, alone or with Apple, only
    /// when this build has a key.
    public func inEffect(podcastIndexAvailable: Bool = offersPodcastIndex) -> PodcastDirectory {
        self != .apple && !podcastIndexAvailable ? .apple : self
    }

    public func search(query: String) async throws -> [PodcastSearchResult] {
        Self.joined(try await everyShow(query: query), [])
    }

    /// The shows each directory asked answered, in order, before any is joined: `grouped` needs
    /// every address, as an episode may name the one a join left out.
    private func everyShow(query: String) async throws -> [PodcastSearchResult] {
        switch self {
        case .apple:
            // Apple's directory matches "Ruth F. Hartwell" and "Ruth F Hartwell" differently,
            // and a show's author is typed either way. So text with a full stop is asked both
            // ways, the same words to the same host, and the answers joined: as typed first.
            let plain = Self.withoutFullStops(query)
            guard plain != query.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty else {
                return try await iTunesPodcastSearchService.search(query: query)
            }
            async let asTyped = iTunesPodcastSearchService.search(query: query)
            // The plain one is the extra: if it fails, what was typed still answers.
            async let withoutStops = try? iTunesPodcastSearchService.search(query: plain)
            return try await asTyped + (await withoutStops ?? [])
        case .podcastIndex:
            return try await PodcastIndexSearchService.search(query: query)
        case .both:
            // Either may fail and the other still answers; with neither, Apple's failure is
            // the one said.
            async let apple = Result { try await PodcastDirectory.apple.everyShow(query: query) }
            async let index = try? PodcastIndexSearchService.search(query: query)
            let (first, second) = (await apple, await index)
            if case .failure(let error) = first, second == nil { throw error }
            return ((try? first.get()) ?? []) + (second ?? [])
        }
    }

    /// Shows and the episodes the directory matched, an episode under its show. The episodes
    /// are the extra: if that request fails, the shows still answer. Apple is asked for
    /// episodes by their words, of three of its stores at once, as one store gives a hundred
    /// at most; Podcast Index, which has no such search, for the episodes it has for a person
    /// of that name, newest first; Both, for each, taken in turn. The words go only where the
    /// reader chose: to two directories only for one who chose Both. `followed` is read on the
    /// device, never sent: a followed show is listed once, at its own address.
    public func searchAll(query: String, perShow: Int = 3, followed: [FollowedShowIdentity] = []) async throws -> [DirectorySearchGroup] {
        async let shows = everyShow(query: query)
        async let episodes = try? matchedEpisodes(query: query)
        let found = await episodes
        return Self.grouped(
            shows: try await shows,
            episodes: found ?? [],
            perShow: perShow,
            query: query,
            followed: followed
        )
    }

    /// The episodes matched.
    private func matchedEpisodes(query: String) async throws -> [DirectoryEpisodeResult] {
        switch self {
        case .apple: return try await iTunesPodcastSearchService.searchEpisodesAcrossStores(query: query)
        case .podcastIndex: return try await PodcastIndexSearchService.searchEpisodesByPerson(query: query)
        case .both:
            async let byWords = try? iTunesPodcastSearchService.searchEpisodesAcrossStores(query: query)
            async let byPerson = try? PodcastIndexSearchService.searchEpisodesByPerson(query: query)
            return Self.inShowOrder(Self.alternated(await byWords ?? [], await byPerson ?? []))
        }
    }

    /// The shows in the order the episodes first name them, each show's episodes newest
    /// first: two answers taken in turn chose the shows, but within one show they ran
    /// 647, 587, 646, with the newest pushed down. Undated episodes go last, in turn.
    static func inShowOrder(_ episodes: [DirectoryEpisodeResult]) -> [DirectoryEpisodeResult] {
        var order: [String] = []
        var byShow: [String: [DirectoryEpisodeResult]] = [:]
        for episode in episodes {
            let key = FeedIdentity.key(for: episode.feedURL)
            if byShow[key] == nil { order.append(key) }
            byShow[key, default: []].append(episode)
        }
        return order.flatMap { key in
            byShow[key, default: []].enumerated().sorted { a, b in
                switch (a.element.publishedAt, b.element.publishedAt) {
                case let (x?, y?) where x != y: return x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: return a.offset < b.offset
                }
            }.map(\.element)
        }
    }

    /// Whether a show is the searched person's own: its author or its owner as the directory gives
    /// them, names the person, as one of the names it lists ("Nora Pratt & Hugh B. Lassen",
    /// "Grant Ashworth, Lauren Pelkey, Ruth F Hartwell"), letter for letter once capitals, full
    /// stops and accents are set aside. A name inside a show's title is no claim ("I am not
    /// Nora Pratt", by someone else), and a word that only starts a name ("history" in "History
    /// Cabinet") is none. A show its network publishes ("QRaD") doesn't name its host and isn't
    /// told; nor is a show known only by an episode, as the directory gives no author with one.
    /// A name of one word ("KQR") is taken for a publisher, not a person; and a show whose title
    /// is the words searched for is what was searched for, never folded away ("Brainonomics
    /// Radio", by "Brainonomics Radio + Knitters").
    static func isOwnShow(_ show: PodcastSearchResult, of query: String) -> Bool {
        let person = personName(query)
        guard person.contains(" "), personName(show.title) != person else { return false }
        return [show.author, show.ownerName].contains { credit in
            guard let credit else { return false }
            return creditedNames(credit).contains(person)
        }
    }

    /// A name folded for comparing: lowercase, no accents, letters and figures alone, one space
    /// between words.
    static func personName(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The names a credit lists, each folded: split at "&", "+", "/", commas and semicolons, and
    /// at "and", "with", "featuring" and "feat." as words.
    static func creditedNames(_ credit: String) -> Set<String> {
        var parts = [credit]
        for mark in ["&", "+", "/", ",", ";", "|"] {
            parts = parts.flatMap { $0.components(separatedBy: mark) }
        }
        let joiners: Set<String> = ["and", "with", "featuring", "feat", "ft", "w"]
        var names = Set<String>()
        for part in parts {
            var words: [String] = []
            for word in personName(part).split(separator: " ").map(String.init) {
                if joiners.contains(word) {
                    if !words.isEmpty { names.insert(words.joined(separator: " ")) }
                    words = []
                } else {
                    words.append(word)
                }
            }
            if !words.isEmpty { names.insert(words.joined(separator: " ")) }
        }
        return names
    }

    /// Whether two results are one show: the same feed under any spelling of its address, or
    /// the same title (capitals and the spaces round it aside) with the same `<podcast:guid>` or
    /// a name in common in their authors ("Nora Pratt" and "Nora Pratt & Hugh B. Lassen"). A
    /// guid alone is a claim any feed can make, so the title goes with it, as in following.
    static func isSameShow(_ a: PodcastSearchResult, _ b: PodcastSearchResult) -> Bool {
        if FeedIdentity.key(for: a.feedURL) == FeedIdentity.key(for: b.feedURL) { return true }
        return isSameShow(title: a.title, guid: a.podcastGUID, author: a.author,
                          as: b.title, guid: b.podcastGUID, author: b.author)
    }

    private static func isSameShow(
        title: String, guid: String?, author: String?,
        as otherTitle: String, guid otherGUID: String?, author otherAuthor: String?
    ) -> Bool {
        func folded(_ text: String?) -> String {
            (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard !folded(title).isEmpty, folded(title) == folded(otherTitle) else { return false }
        if !folded(guid).isEmpty, folded(guid) == folded(otherGUID) { return true }
        guard let author, let otherAuthor else { return false }
        return !creditedNames(author).isDisjoint(with: creditedNames(otherAuthor))
    }

    /// The followed show a result is, if any: its address, where it moved, or by `isSameShow`'s
    /// title with guid or author.
    static func followedShow(for result: PodcastSearchResult, in followed: [FollowedShowIdentity]) -> FollowedShowIdentity? {
        let key = FeedIdentity.key(for: result.feedURL)
        return followed.first { $0.keys.contains(key) }
            ?? followed.first {
                isSameShow(title: result.title, guid: result.podcastGUID, author: result.author,
                           as: $0.title, guid: $0.podcastGUID, author: $0.author)
            }
    }

    /// Two answers as one, turn and turn about, each episode once: Apple's are its best
    /// matches first and Podcast Index's its newest, and neither order is the truer one.
    static func alternated(
        _ first: [DirectoryEpisodeResult],
        _ second: [DirectoryEpisodeResult]
    ) -> [DirectoryEpisodeResult] {
        var seen = Set<String>()
        var all: [DirectoryEpisodeResult] = []
        for place in 0 ..< max(first.count, second.count) {
            for answer in [first, second] where place < answer.count && seen.insert(answer[place].id).inserted {
                all.append(answer[place])
            }
        }
        return all
    }

    /// The shows with matched episodes, each with the first `perShow` of them and how many it
    /// matched in all: the directory's shows in its order, then the shows known only by an
    /// episode, in the episodes' order; then the shows matched by name alone, in the
    /// directory's order (so a search for a person doesn't lead with shows that
    /// have nothing under them). One row a show: results that are one show (`isSameShow`) are
    /// joined, and a followed show (`followed`) is listed at its own address, so it reads as
    /// followed and isn't offered again.
    ///
    /// An episode found only by its show's name (`matchesOnlyShowName`) is listed
    /// among a show's first few where it falls, but isn't counted: it isn't in `matched`
    /// past those, so "N more" and selecting the show leave it out.
    ///
    /// The searched person's own shows (`isOwnShow`) are folded and put after the rest, so
    /// their appearances on other shows stand out; only where there are other shows' episodes.
    static func grouped(
        shows: [PodcastSearchResult],
        episodes: [DirectoryEpisodeResult],
        perShow: Int,
        query: String = "",
        followed: [FollowedShowIdentity] = []
    ) -> [DirectorySearchGroup] {
        let words = EpisodeSearchQuery.parse(query)
        // Any address of a followed show, to its own.
        var followedAddress: [String: String] = [:]
        for show in followed {
            for key in show.keys where followedAddress[key] == nil { followedAddress[key] = show.feedURL }
        }
        var groups: [DirectorySearchGroup] = []
        var place: [String: Int] = [:]
        for found in shows {
            let show = followedShow(for: found, in: followed).map { found.at($0.feedURL) } ?? found
            let key = FeedIdentity.key(for: show.feedURL)
            if let index = place[key] ?? groups.firstIndex(where: { isSameShow($0.show, show) }) {
                place[key] = index
                place[FeedIdentity.key(for: found.feedURL)] = index
                continue
            }
            place[key] = groups.count
            place[FeedIdentity.key(for: found.feedURL)] = groups.count
            groups.append(DirectorySearchGroup(show: show, episodes: []))
        }
        var seen = Set<String>()
        // An episode once a show: two addresses of one show list the same GUIDs.
        var listedGUIDs: [Int: Set<String>] = [:]
        for episode in episodes where seen.insert(episode.id).inserted {
            let ownKey = FeedIdentity.key(for: episode.feedURL)
            let feedURL = followedAddress[ownKey] ?? episode.feedURL
            let key = FeedIdentity.key(for: feedURL)
            let index: Int
            if let known = place[key] ?? place[ownKey] {
                index = known
            } else {
                index = groups.count
                place[key] = index
                groups.append(DirectorySearchGroup(
                    show: PodcastSearchResult(
                        id: episode.showID ?? EphemeralPreviewEpisode.showIdentifier(feedURL: feedURL),
                        title: episode.showTitle,
                        author: nil,
                        feedURL: feedURL,
                        artworkURL: episode.showArtworkURL
                    ),
                    episodes: []
                ))
            }
            guard listedGUIDs[index, default: []].insert(episode.guid).inserted else { continue }
            let listed = groups[index].episodes.count < perShow
            if listed { groups[index].episodes.append(episode) }
            if listed || !episode.matchesOnlyShowName(words, showAuthor: groups[index].show.author) {
                groups[index].matched.append(episode)
            }
            groups[index].matchCount = groups[index].matched.count
        }
        let withEpisodes = groups.filter { !$0.episodes.isEmpty }
        let without = groups.filter { $0.episodes.isEmpty }
        let own = withEpisodes.filter { isOwnShow($0.show, of: query) }
        guard !own.isEmpty, own.count < withEpisodes.count else { return withEpisodes + without }
        let folded = own.map { group in
            var group = group
            group.isFolded = true
            return group
        }
        return withEpisodes.filter { !isOwnShow($0.show, of: query) } + folded + without
    }

    /// "Ruth F. Hartwell" as "Ruth F Hartwell", "U.S.A." as "USA": full stops out, spaces single.
    static func withoutFullStops(_ query: String) -> String {
        query.replacingOccurrences(of: ".", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Two answers as one, each show once (`isSameShow`), the first answer's order kept.
    public static func joined(_ first: [PodcastSearchResult], _ second: [PodcastSearchResult]) -> [PodcastSearchResult] {
        var kept: [PodcastSearchResult] = []
        for result in first + second where !kept.contains(where: { isSameShow($0, result) }) {
            kept.append(result)
        }
        return kept
    }
}

/// A followed show as a directory's answer is read against: its addresses, guid, title and
/// author. Read on the device; nothing of it is sent.
public struct FollowedShowIdentity: Hashable, Sendable {
    public var feedURL: String
    public var movedToURL: String?
    public var podcastGUID: String?
    public var title: String
    public var author: String?

    public init(feedURL: String, movedToURL: String? = nil, podcastGUID: String? = nil, title: String, author: String? = nil) {
        self.feedURL = feedURL
        self.movedToURL = movedToURL
        self.podcastGUID = podcastGUID
        self.title = title
        self.author = author
    }

    /// Its addresses' keys: its own and where its feed moved.
    var keys: [String] {
        [feedURL, movedToURL].compactMap { $0 }.filter { !$0.isEmpty }.map(FeedIdentity.key(for:))
    }
}
