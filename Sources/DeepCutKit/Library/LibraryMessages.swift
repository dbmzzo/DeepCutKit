// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(Accessibility)
import Accessibility
#endif
import Foundation

// What the library, the player and the downloads tell the rest of the app: typed main-actor
// messages, each posted with `NotificationCenter.default.post(_:)` on the main actor and received
// with `addObserver(for:using:)`, the closure on the main actor. One way in and one way out, the
// payload in the message's properties rather than a `userInfo` dictionary, so a search for a
// message's name finds everything that reacts to it. The names are kept so a SwiftUI view can
// still take a message as a publisher (`onReceive`), reading it back with `makeMessage`; a message
// with a payload says how it rides in the notification, since the default bridge carries none.

/// Episodes were added, changed or removed: a feed was refreshed or a show followed, from
/// whichever screen. Views holding a cached snapshot — the library's "Recently Updated" order, an
/// expanded list's rows, Recently Played's auditions — reload.
public struct EpisodeLibraryDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeLibraryDidChange")

    public init() {
    }
}

/// A show is in the library, from search, by URL or by import: an episode of it playing as an
/// audition becomes the library episode, and Siri learns its name.
public struct ShowFollowed: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutShowFollowed")
    public let feedURL: String

    public init(feedURL: String) {
        self.feedURL = feedURL
    }
}

/// An episode drawn from a feed has its row now (`PodcastRepository.keepEpisode`): whatever
/// holds it by the id it was drawn with (`drawnID`, negative) takes the row's episode.
public struct EpisodeKept: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeKept")
    public let drawnID: Int64
    public let episode: PodcastEpisode

    public init(drawnID: Int64, episode: PodcastEpisode) {
        self.drawnID = drawnID
        self.episode = episode
    }
}

/// A show is gone from the library: an episode of it still in the player carries on as an
/// audition, and Siri forgets its name.
public struct ShowUnfollowed: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutShowUnfollowed")
    public let showID: Int64
    public let feedURL: String

    public init(showID: Int64, feedURL: String) {
        self.showID = showID
        self.feedURL = feedURL
    }
}

/// A saved list's settings or hand-picked members changed, or it was deleted: what a rule
/// keeps downloaded from it is planned again.
public struct EpisodeListDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeListDidChange")
    public let listID: Int64

    public init(listID: Int64) {
        self.listID = listID
    }
}

/// An episode was marked played, from whichever screen: if it's the one in the player, it ends there
/// as if it had played out.
public struct EpisodeMarkedPlayed: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeMarkedPlayed")
    public let episodeID: Int64

    public init(episodeID: Int64) {
        self.episodeID = episodeID
    }
}

/// An episode was marked unplayed, from whichever screen or by the player's replay: what counts
/// a show's unplayed episodes reads again.
public struct EpisodeMarkedUnplayed: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeMarkedUnplayed")
    public let episodeID: Int64

    public init(episodeID: Int64) {
        self.episodeID = episodeID
    }
}

/// An episode's transcript came or went here (one made on the device, or taken away): what
/// shows whether it has one reads again.
public struct EpisodeTranscriptDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeTranscriptDidChange")
    public let episodeID: Int64

    public init(episodeID: Int64) {
        self.episodeID = episodeID
    }

    public static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["episodeID": message.episodeID])
    }

    public static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["episodeID"] as? Int64).map(Self.init(episodeID:))
    }
}

/// An episode's bookmarks changed here: an open episode page reads them again, and sync sends
/// them soon.
public struct EpisodeBookmarksDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeBookmarksDidChange")
    public let episodeID: Int64

    public init(episodeID: Int64) {
        self.episodeID = episodeID
    }

    public static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["episodeID": message.episodeID])
    }

    public static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["episodeID"] as? Int64).map(Self.init(episodeID:))
    }
}

/// An episode was marked never started: if it's the one in the player, the player goes back to its
/// start, or the next Play resumed where it was and made it in progress again.
public struct EpisodeListenStateReset: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeListenStateReset")
    public let episodeID: Int64

    public init(episodeID: Int64) {
        self.episodeID = episodeID
    }
}

/// A download or removal finished, whichever screen started it, with the episode as it is now,
/// so every screen showing it agrees.
public struct EpisodeDownloadDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodeDownloadDidChange")
    public let episode: PodcastEpisode

    public static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["episode": message.episode])
    }

    public static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["episode"] as? PodcastEpisode).map(Self.init(episode:))
    }

    public init(episode: PodcastEpisode) {
        self.episode = episode
    }
}

/// Undo put episodes back as they were (unhidden, or unplayed): a list they had left by the
/// action brings them back into their places at once. `EpisodeLibraryDidChange` comes too, but
/// a list or show page doesn't reload on it, as most of what it says doesn't change them.
public struct EpisodesRestoredByUndo: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutEpisodesRestoredByUndo")
    public let episodeIDs: [Int64]

    public static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["episodeIDs": message.episodeIDs])
    }

    public static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["episodeIDs"] as? [Int64]).map(Self.init(episodeIDs:))
    }

    public init(episodeIDs: [Int64]) {
        self.episodeIDs = episodeIDs
    }
}

/// Up Next changed, with how it stands now: the menus that offer Play Next or Remove from Up
/// Next, its sheet, the lists that filter or sort by it, and the player, which fills in what
/// follows the list after the hand-picked ones, follow.
public struct PlayQueueDidChange: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = PodcastRepository
    public static let name = Notification.Name("DeepCutPlayQueueDidChange")
    public let state: PlayQueueState

    public static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["state": message.state])
    }

    public static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["state"] as? PlayQueueState).map(Self.init(state:))
    }

    public init(state: PlayQueueState) {
        self.state = state
    }
}

/// A finished listening session is saved, so an open episode page can redraw its history.
struct ListeningSessionRecorded: NotificationCenter.MainActorMessage, Sendable {
    typealias Subject = PodcastRepository
    static let name = Notification.Name("DeepCutListeningSessionRecorded")
    let episodeID: Int64

    init(episodeID: Int64) {
        self.episodeID = episodeID
    }

    static func makeNotification(_ message: Self) -> Notification {
        Notification(name: name, object: nil, userInfo: ["episodeID": message.episodeID])
    }

    static func makeMessage(_ notification: Notification) -> Self? {
        (notification.userInfo?["episodeID"] as? Int64).map(Self.init(episodeID:))
    }
}

/// Sync wrote changes from another device into the library. The lists reload on
/// `EpisodeLibraryDidChange`, posted with it; this is for the player, whose paused episode may have
/// been played further, finished or reset elsewhere.
public struct LibrarySyncDidApply: NotificationCenter.MainActorMessage, Sendable {
    public typealias Subject = LibrarySync
    public static let name = Notification.Name("DeepCutLibrarySyncDidApply")

    public init() {}
}

/// Tells VoiceOver what just happened where the screen shows it only as a change somewhere: a
/// row leaving a filtered list, a download ending, a list moving. At high priority, so it isn't
/// lost under the next thing focus lands on. The engine says outcomes through here (the player's
/// notices, a refresh or download logged to the activity log); a host with no interface sets
/// `speak` to do nothing, and one with its own way of speaking sets it to that.
@MainActor
public enum SpokenOutcome: Sendable {
    /// How an outcome is said: by default, an accessibility announcement.
    public static var speak: @MainActor (String) -> Void = { text in
        #if canImport(Accessibility)
        var message = AttributedString(text)
        message.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(message).post()
        #endif
    }

    public static func say(_ text: String) {
        speak(text)
    }
}

extension NotificationCenter {
    /// Posts a main-actor message from anywhere: an actor's work, say, which has no main actor
    /// to post from. Delivered on the main actor's next turn, in the order given.
    public nonisolated func announce(_ messages: any (MainActorMessage & Sendable)...) {
        Task { @MainActor in
            for message in messages {
                post(message)
            }
        }
    }
}
