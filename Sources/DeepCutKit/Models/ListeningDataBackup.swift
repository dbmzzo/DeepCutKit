// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Portable backup of per-episode progress and listening sessions, keyed by show feed URL + episode GUID.
enum ListeningDataBackup: Sendable {
    nonisolated static let formatIdentifier = "deepcut-listening"
    nonisolated static let formatVersion = 1

    struct Envelope: Codable, Sendable {
        let format: String
        let version: Int
        let exportedAt: Date
        let episodeStates: [EpisodeStateRow]
        let sessions: [SessionRow]
        /// Absent in backups written before saved and hidden episodes were kept; decode as nil.
        var savedEpisodes: [EpisodeRef]? = nil
        var hiddenEpisodes: [EpisodeRef]? = nil
        /// Absent in backups written before bookmarks were kept; decodes as nil.
        var bookmarks: [BookmarkRow]? = nil

        init(
            format: String,
            version: Int,
            exportedAt: Date,
            episodeStates: [EpisodeStateRow],
            sessions: [SessionRow],
            savedEpisodes: [EpisodeRef]? = nil,
            hiddenEpisodes: [EpisodeRef]? = nil,
            bookmarks: [BookmarkRow]? = nil
        ) {
            self.format = format
            self.version = version
            self.exportedAt = exportedAt
            self.episodeStates = episodeStates
            self.sessions = sessions
            self.savedEpisodes = savedEpisodes
            self.hiddenEpisodes = hiddenEpisodes
            self.bookmarks = bookmarks
        }
    }

    /// A bookmark in an episode. Read leniently: a row missing what it needs, or with a value of
    /// the wrong kind, decodes with that part nil and is passed over on import, rather than
    /// failing the whole backup.
    struct BookmarkRow: Codable, Sendable, Equatable {
        let feedURL: String?
        let episodeGUID: String?
        let id: String?
        let seconds: Double?
        let note: String?
        /// The moment's end, where it has one; absent in a backup made before.
        var end: Double? = nil

        init(feedURL: String, episodeGUID: String, id: String, seconds: Double, note: String?, end: Double? = nil) {
            self.feedURL = feedURL
            self.episodeGUID = episodeGUID
            self.id = id
            self.seconds = seconds
            self.note = note
            self.end = end
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            feedURL = try? container.decodeIfPresent(String.self, forKey: .feedURL)
            episodeGUID = try? container.decodeIfPresent(String.self, forKey: .episodeGUID)
            id = try? container.decodeIfPresent(String.self, forKey: .id)
            seconds = try? container.decodeIfPresent(Double.self, forKey: .seconds)
            note = try? container.decodeIfPresent(String.self, forKey: .note)
            end = try? container.decodeIfPresent(Double.self, forKey: .end)
        }
    }

    /// An episode by its show's feed URL and its GUID, as the other rows name it.
    struct EpisodeRef: Codable, Sendable, Equatable {
        let feedURL: String
        let episodeGUID: String

        init(feedURL: String, episodeGUID: String) {
            self.feedURL = feedURL
            self.episodeGUID = episodeGUID
        }
    }

    struct EpisodeStateRow: Codable, Sendable {
        let feedURL: String
        let episodeGUID: String
        let positionSeconds: Double
        let isPlayed: Bool
        let playCount: Int
        let lastPlayedAt: Date?

        init(
            feedURL: String,
            episodeGUID: String,
            positionSeconds: Double,
            isPlayed: Bool,
            playCount: Int,
            lastPlayedAt: Date?
        ) {
            self.feedURL = feedURL
            self.episodeGUID = episodeGUID
            self.positionSeconds = positionSeconds
            self.isPlayed = isPlayed
            self.playCount = playCount
            self.lastPlayedAt = lastPlayedAt
        }
    }

    struct SessionRow: Codable, Sendable {
        let feedURL: String
        let episodeGUID: String
        let startedAt: Date
        let endedAt: Date
        let listenedSeconds: TimeInterval
        let wasCompletion: Bool
        let forwardSkipCount: Int
        let backwardSkipCount: Int
        /// Absent in backups written before ranges were tracked; decodes as nil.
        var heardRanges: [HeardRange]? = nil

        init(
            feedURL: String,
            episodeGUID: String,
            startedAt: Date,
            endedAt: Date,
            listenedSeconds: TimeInterval,
            wasCompletion: Bool,
            forwardSkipCount: Int,
            backwardSkipCount: Int,
            heardRanges: [HeardRange]? = nil
        ) {
            self.feedURL = feedURL
            self.episodeGUID = episodeGUID
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.listenedSeconds = listenedSeconds
            self.wasCompletion = wasCompletion
            self.forwardSkipCount = forwardSkipCount
            self.backwardSkipCount = backwardSkipCount
            self.heardRanges = heardRanges
        }
    }

    nonisolated static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public struct ListeningDataImportResult: Sendable {
    let appliedEpisodeStates: Int
    let skippedEpisodeStates: Int
    let importedSessions: Int
    let skippedSessions: Int
    /// Of the applied states, those the merge changed: what was new to this library.
    var changedEpisodeStates = 0

    public init(
        appliedEpisodeStates: Int,
        skippedEpisodeStates: Int,
        importedSessions: Int,
        skippedSessions: Int,
        changedEpisodeStates: Int = 0
    ) {
        self.appliedEpisodeStates = appliedEpisodeStates
        self.skippedEpisodeStates = skippedEpisodeStates
        self.importedSessions = importedSessions
        self.skippedSessions = skippedSessions
        self.changedEpisodeStates = changedEpisodeStates
    }
}
