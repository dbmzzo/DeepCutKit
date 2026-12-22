// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// Podcasting 2.0's tags beyond seasons, chapters and transcripts: who is on an episode, where
// to support the show, how often it publishes and the shows it recommends. Facts of the
// feed, written by every refresh and read again on every device: not synced and not in backups.

/// A `<podcast:person>`: a host, guest or anyone else the feed names, on the channel or an item.
public struct FeedPerson: Codable, Equatable, Hashable, Sendable {
    public var name: String
    /// The feed's role, lowercased: "host", "guest", or one of the taxonomy's others. Empty is
    /// the spec's default, which is host.
    public var role: String
    public var group: String
    /// A picture of them, http(s) only.
    public var imageURL: String?
    /// Their page, http(s) only.
    public var linkURL: String?

    public init(name: String, role: String = "", group: String = "", imageURL: String? = nil, linkURL: String? = nil) {
        self.name = name
        self.role = role
        self.group = group
        self.imageURL = imageURL
        self.linkURL = linkURL
    }

    /// The spec reads no role as host.
    public var isHost: Bool { role.isEmpty || role == "host" || role == "co-host" }
    public var isGuest: Bool { role == "guest" }

    /// Hosts first, then guests, then the rest, each in the feed's order.
    public static func ordered(_ people: [FeedPerson]) -> [FeedPerson] {
        func rank(_ person: FeedPerson) -> Int { person.isHost ? 0 : person.isGuest ? 1 : 2 }
        return people.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }
}

/// A `<podcast:funding>`: where to support the show (or the episode).
public struct FeedFunding: Codable, Equatable, Hashable, Sendable {
    public var url: String
    /// The feed's words for it ("Support us on Fridays"); empty where it gives none.
    public var label: String

    public init(url: String, label: String = "") {
        self.url = url
        self.label = label
    }
}

/// A `<podcast:remoteItem>` of the channel's `<podcast:podroll>`: a show the publisher
/// recommends, named by its `podcast:guid`, its address, or both.
public struct FeedRemoteItem: Codable, Equatable, Hashable, Sendable {
    public var feedGUID: String?
    public var feedURL: String?

    public init(feedGUID: String? = nil, feedURL: String? = nil) {
        self.feedGUID = feedGUID
        self.feedURL = feedURL
    }
}

/// `<podcast:updateFrequency>`: how often the show says it publishes, in its own words.
public struct FeedUpdateFrequency: Codable, Equatable, Hashable, Sendable {
    public var text: String
    public var rrule: String?
    public var isComplete: Bool

    public init(text: String, rrule: String? = nil, isComplete: Bool = false) {
        self.text = text
        self.rrule = rrule
        self.isComplete = isComplete
    }
}

/// An episode's own extras, as stored with its row.
public struct EpisodeFeedExtras: Codable, Equatable, Sendable {
    public var people: [FeedPerson] = []
    public var funding: [FeedFunding] = []

    public init(people: [FeedPerson] = [], funding: [FeedFunding] = []) {
        self.people = people
        self.funding = funding
    }

    public var isEmpty: Bool { people.isEmpty && funding.isEmpty }
}

/// A show's extras, as stored with its row.
public struct ShowFeedExtras: Codable, Equatable, Sendable {
    public var people: [FeedPerson] = []
    public var funding: [FeedFunding] = []
    public var updateFrequency: FeedUpdateFrequency?
    public var podroll: [FeedRemoteItem] = []
    /// Where the feed says it has moved (`<itunes:new-feed-url>`), kept so a refresh that finds
    /// the feed unchanged still sees it.
    public var newFeedURL: String?

    public init(
        people: [FeedPerson] = [],
        funding: [FeedFunding] = [],
        updateFrequency: FeedUpdateFrequency? = nil,
        podroll: [FeedRemoteItem] = []
    ) {
        self.people = people
        self.funding = funding
        self.updateFrequency = updateFrequency
        self.podroll = podroll
    }

    public var isEmpty: Bool {
        people.isEmpty && funding.isEmpty && updateFrequency == nil && podroll.isEmpty
            && newFeedURL == nil
    }
}

/// What the episode page shows of an episode: its own people, or the show's where it names
/// none (the spec's rule), and its own funding.
public struct EpisodeExtras: Equatable, Sendable {
    public var people: [FeedPerson]
    public var funding: [FeedFunding]

    public init(episode: EpisodeFeedExtras, show: ShowFeedExtras) {
        people = FeedPerson.ordered(episode.people.isEmpty ? show.people : episode.people)
        funding = episode.funding
    }

    public static let none = EpisodeExtras(episode: EpisodeFeedExtras(), show: ShowFeedExtras())

    public var isEmpty: Bool { people.isEmpty && funding.isEmpty }
}

enum FeedExtrasCoding {
    /// The column's text for an episode's extras: nil for none, so most rows hold nothing.
    static func column(_ extras: EpisodeFeedExtras) -> String? {
        extras.isEmpty ? nil : encode(extras)
    }

    static func column(_ extras: ShowFeedExtras) -> String? {
        extras.isEmpty ? nil : encode(extras)
    }

    static func encode<Value: Encodable & Sendable>(_ value: Value) -> String? {
        let encoder = JSONEncoder()
        // Sorted, so the same extras are the same text and an unchanged refresh changes nothing.
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from text: String?) -> Value? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(type, from: data)
    }
}
