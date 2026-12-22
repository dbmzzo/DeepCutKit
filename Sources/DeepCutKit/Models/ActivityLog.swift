// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Something the app did that the reader may want to look back on: a refresh, a download, a
/// sync, an import. Settings → Activity lists them; `event_log` keeps them, as JSON, so a new
/// case needs no schema change. What it was about (a show's or episode's name) is kept beside
/// it, not in it. Reasons are stored as they were worded when it happened.
public enum ActivityEvent: Codable, Hashable, Sendable {
    /// Why sync stopped without being turned off here.
    public enum SyncStop: String, Codable, Sendable {
        case noAccount
        case unavailable
        case accountChanged
        case cloudDataDeleted
        case needsUpdate
        case serverDataDeleted
    }

    /// Something the reader asked for that didn't happen, said at the time in a toast that's
    /// gone in a few seconds.
    public enum FailedAction: String, Codable, Sendable {
        case saveList
        case openShow
        case openEpisode
        case openList
        case updateEpisode
        case undo
        case readList
        case saveArtwork
    }

    /// What a restore from Recently Deleted put back.
    public enum Restored: String, Codable, Sendable {
        case show
        case list
        case bookmark
    }

    /// Stored as JSON: `followed` and `unfollowed` keep the keys written when it was called
    /// subscribing.
    enum CodingKeys: String, CodingKey {
        case refreshed
        case refreshOffline
        case feedFailed
        case followed = "subscribed"
        case unfollowed = "unsubscribed"
        case downloaded
        case downloadFailed
        case downloadRemoved
        case autoDownloadsRemoved
        case autoDownloadsPaused
        case showsImported
        case backupExported
        case backupImported
        case syncTurnedOn
        case syncTurnedOff
        case syncApplied
        case syncStopped
        case syncFailed
        case syncFilesUnreadable
        case actionFailed
        case playbackSkipped
        case episodeChanged
        case feedMoved
        case restored
    }

    /// A library-wide refresh: feeds reached, episodes that arrived, feeds that failed.
    case refreshed(checked: Int, newEpisodes: Int, failed: Int, inBackground: Bool)
    /// A library-wide refresh that stopped because nothing could be reached.
    case refreshOffline(inBackground: Bool)
    case feedFailed(reason: String)
    case followed
    case unfollowed
    case downloaded
    case downloadFailed(reason: String)
    case downloadRemoved
    /// Downloads a show's or a list's rule made, removed once no rule wanted them.
    case autoDownloadsRemoved(count: Int)
    /// The rules wanted episodes and fetched none: under 1 GB free.
    case autoDownloadsPaused(waiting: Int)
    case showsImported(added: Int, failed: Int)
    case backupExported
    case backupImported
    case syncTurnedOn
    case syncTurnedOff
    /// Changes from another device were written into the library.
    case syncApplied
    case syncStopped(SyncStop)
    case syncFailed(reason: String)
    /// A round went through, but some of the store's files couldn't be read: what they hold
    /// is missing here until a device that has it sends it again.
    case syncFilesUnreadable(count: Int)
    case actionFailed(FailedAction, reason: String)
    /// Play-through passed over an episode it couldn't load.
    case playbackSkipped(reason: String)
    /// A refresh changed an episode that was already here: what its title or date was before
    /// (nil for the one that didn't change). The feed's word replaces the old one with no
    /// other trace.
    case episodeChanged(titleWas: String?, dateWas: Date?)
    /// The show's feed said it had moved (`<itunes:new-feed-url>`) and the new address was taken:
    /// the show is fetched from `to` from now on, its identity unchanged.
    case feedMoved(from: String, to: String)
    /// Something was put back from Recently Deleted: an unfollowed show (what was removed of
    /// it, and its settings), a deleted list or a deleted bookmark.
    case restored(Restored)

    /// Whether this is something that went wrong, which the Problems filter keeps.
    public var isProblem: Bool {
        switch self {
        case let .refreshed(_, _, failed, _): failed > 0
        case .refreshOffline, .feedFailed, .downloadFailed, .syncFailed, .actionFailed, .playbackSkipped,
             .autoDownloadsPaused, .syncFilesUnreadable: true
        case let .syncStopped(reason): reason != .cloudDataDeleted && reason != .serverDataDeleted
        case let .showsImported(_, failed): failed > 0
        case .followed, .unfollowed, .downloaded, .downloadRemoved, .autoDownloadsRemoved, .backupExported,
             .backupImported, .syncTurnedOn, .syncTurnedOff, .syncApplied, .episodeChanged, .feedMoved, .restored:
            false
        }
    }

    /// What happened, in a few words.
    public var title: String {
        switch self {
        case let .refreshed(checked, _, _, inBackground):
            inBackground
                ? String(localized: "Refreshed \(checked) shows in background", bundle: .module)
                : String(localized: "Refreshed \(checked) shows", bundle: .module)
        case .refreshOffline: String(localized: "Couldn’t refresh", bundle: .module)
        case .feedFailed: String(localized: "Couldn’t refresh show", bundle: .module)
        case .followed: String(localized: "Followed", bundle: .module)
        case .unfollowed: String(localized: "Unfollowed", bundle: .module)
        case .downloaded: String(localized: "Downloaded", bundle: .module)
        case .downloadFailed: String(localized: "Download failed", bundle: .module)
        case .downloadRemoved: String(localized: "Download removed", bundle: .module)
        case .autoDownloadsRemoved: String(localized: "Automatic downloads removed", bundle: .module)
        case .autoDownloadsPaused: String(localized: "Automatic downloads paused", bundle: .module)
        case let .showsImported(added, _): String(localized: "Imported \(added) shows", bundle: .module)
        case .backupExported: String(localized: "Backup exported", bundle: .module)
        case .backupImported: String(localized: "Backup imported", bundle: .module)
        case .syncTurnedOn: String(localized: "iCloud Sync on", bundle: .module)
        case .syncTurnedOff: String(localized: "iCloud Sync off", bundle: .module)
        case .syncApplied: String(localized: "Synced from iCloud", bundle: .module)
        case .syncStopped(.noAccount): String(localized: "Not signed in to iCloud", bundle: .module)
        case .syncStopped(.unavailable): String(localized: "iCloud unavailable", bundle: .module)
        case .syncStopped(.accountChanged): String(localized: "Off: iCloud account changed", bundle: .module)
        case .syncStopped(.cloudDataDeleted): String(localized: "Off: iCloud data deleted", bundle: .module)
        case .syncStopped(.serverDataDeleted): String(localized: "Off: server data deleted", bundle: .module)
        case .syncStopped(.needsUpdate): String(localized: "\(EngineHost.name) needs an update", bundle: .module)
        case .syncFailed: String(localized: "Couldn’t sync", bundle: .module)
        case .syncFilesUnreadable: String(localized: "Synced, some files unreadable", bundle: .module)
        case .playbackSkipped: String(localized: "Skipped: couldn’t play", bundle: .module)
        case .episodeChanged: String(localized: "Episode changed by publisher", bundle: .module)
        case .feedMoved: String(localized: "Feed moved", bundle: .module, comment: "In the Activity log: a show's feed said it had moved, and the new address was taken.")
        case .restored: String(localized: "Restored", bundle: .module, comment: "In the Activity log: something was put back from Recently Deleted.")
        case .actionFailed(.saveList, _): String(localized: "Couldn’t save list", bundle: .module)
        case .actionFailed(.openShow, _): String(localized: "Couldn’t open show", bundle: .module)
        case .actionFailed(.openEpisode, _): String(localized: "Couldn’t open episode", bundle: .module)
        case .actionFailed(.openList, _): String(localized: "Couldn’t open list", bundle: .module)
        case .actionFailed(.updateEpisode, _): String(localized: "Couldn’t update episode", bundle: .module)
        case .actionFailed(.undo, _): String(localized: "Couldn’t undo", bundle: .module)
        case .actionFailed(.readList, _): String(localized: "Couldn’t read list", bundle: .module)
        case .actionFailed(.saveArtwork, _): String(localized: "Couldn’t save artwork", bundle: .module)
        }
    }

    /// What VoiceOver is told as it happens, for the outcomes that otherwise show only as a row
    /// changing somewhere: a refresh the reader started, a download ending. Nil for the rest.
    func announcement(subject: String?) -> String? {
        switch self {
        case .refreshed(_, _, _, inBackground: false), .refreshOffline(inBackground: false),
             .downloaded, .downloadFailed:
            [title, detail(subject: subject)].compactMap { $0 }.joined(separator: ", ")
        default:
            nil
        }
    }

    /// The line under the title: what it was about, how much, or why.
    public func detail(subject: String?) -> String? {
        var parts: [String] = []
        if let subject, !subject.isEmpty {
            parts.append(subject)
        }
        switch self {
        case let .refreshed(_, newEpisodes, failed, _):
            parts.append(newEpisodes > 0
                ? String(localized: "\(newEpisodes) new episodes", bundle: .module)
                : String(localized: "No new episodes", bundle: .module))
            if failed > 0 {
                parts.append(String(localized: "\(failed) failed", bundle: .module, comment: "How many shows a refresh or import couldn't load: \"2 failed\""))
            }
        case let .showsImported(_, failed):
            if failed > 0 {
                parts.append(String(localized: "\(failed) failed", bundle: .module, comment: "How many shows a refresh or import couldn't load: \"2 failed\""))
            }
        case .refreshOffline:
            parts.append(PodcastRepository.offlineReason)
        case let .feedFailed(reason), let .downloadFailed(reason), let .syncFailed(reason),
             let .actionFailed(_, reason), let .playbackSkipped(reason):
            if !reason.isEmpty {
                parts.append(reason)
            }
        case let .episodeChanged(titleWas, dateWas):
            if let titleWas {
                parts.append(String(localized: "was “\(titleWas)”", bundle: .module, comment: "In the Activity log: an episode's title before its publisher changed it."))
            }
            if let dateWas {
                let date = dateWas.formatted(date: .abbreviated, time: .omitted)
                parts.append(String(localized: "was dated \(date)", bundle: .module, comment: "In the Activity log: an episode's date before its publisher changed it."))
            }
        case let .feedMoved(_, to):
            let address = URL(string: to).map { ($0.host() ?? "") + $0.path() } ?? to
            parts.append(String(localized: "now at \(address)", bundle: .module, comment: "In the Activity log: where a show's feed has moved to."))
        case let .syncFilesUnreadable(count):
            parts.append(String(localized: "\(count) files couldn’t be read", bundle: .module, comment: "In the Activity log: how many of the sync server's files couldn't be read."))
        case let .autoDownloadsRemoved(count):
            parts.append(String(localized: "\(count) episodes", bundle: .module))
        case let .autoDownloadsPaused(waiting):
            parts.append(String(localized: "Under 1 GB free", bundle: .module, comment: "In the Activity log: why automatic downloads stopped."))
            parts.append(String(localized: "\(waiting) waiting", bundle: .module, comment: "In the Activity log: how many episodes automatic downloads would have fetched: \"3 waiting\""))
        case let .restored(kind):
            switch kind {
            case .show: parts.append(String(localized: "Show", bundle: .module, comment: "In the Activity log, under Restored: what was put back was a show."))
            case .list: parts.append(String(localized: "List", bundle: .module, comment: "In the Activity log, under Restored: what was put back was a list."))
            case .bookmark: parts.append(String(localized: "Bookmark", bundle: .module, comment: "In the Activity log, under Restored: what was put back was a bookmark."))
            }
        case .followed, .unfollowed, .downloaded, .downloadRemoved, .backupExported,
             .backupImported, .syncTurnedOn, .syncTurnedOff, .syncApplied, .syncStopped:
            break
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// One line of the activity log.
public struct ActivityEntry: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let date: Date
    public let event: ActivityEvent
    /// The show's or episode's name when it happened; it may be gone since.
    let subject: String?
    /// The show and episode it was about, while they're still in the library.
    public let showID: Int64?
    public let episodeID: Int64?
    /// How many like entries of the day this one stands for (`ActivityDay.days`).
    public internal(set) var repeatCount = 1
    /// When the first of the entries it stands for happened; `date` is the last's.
    public internal(set) var firstDate: Date?

    public var detail: String? {
        let detail = event.detail(subject: subject)
        guard repeatCount > 1 else { return detail }
        let times: String
        if let firstDate, firstDate < date {
            let span = (firstDate..<date).formatted(.interval.hour().minute())
            times = String(localized: "\(repeatCount) times, \(span)", bundle: .module, comment: "How many times something happened in a run, and from when to when, in the Activity log: \"4 times, 2:10–2:55 PM\"")
        } else {
            times = String(localized: "\(repeatCount) times", bundle: .module, comment: "How many times something happened in a day, in the Activity log: \"4 times\"")
        }
        // A reason worded as a sentence loses its full stop before the count: ". · 4 times".
        let said = detail.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        return [said, times].compactMap { $0 }.joined(separator: " · ")
    }

    /// As one line of plain text, for sharing.
    public var shareLine: String {
        let stamp = date.formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.colon))
        return [stamp, event.title, detail].compactMap { $0 }.joined(separator: "  ")
    }

    public init(
        id: Int64,
        date: Date,
        event: ActivityEvent,
        subject: String?,
        showID: Int64?,
        episodeID: Int64?,
        repeatCount: Int = 1
    ) {
        self.id = id
        self.date = date
        self.event = event
        self.subject = subject
        self.showID = showID
        self.episodeID = episodeID
        self.repeatCount = repeatCount
    }
}

/// A day of the log, newest entry first.
public struct ActivityDay: Identifiable, Hashable, Sendable {
    public let day: Date
    public let entries: [ActivityEntry]

    public var id: Date { day }

    /// Entries grouped by the day they happened on, newest day first, each day's repeated
    /// runs gathered (`gatheringRuns`).
    public static func days(from entries: [ActivityEntry], calendar: Calendar = .autoupdatingCurrent) -> [ActivityDay] {
        var days: [ActivityDay] = []
        var current: (day: Date, entries: [ActivityEntry])?
        for entry in entries.sorted(by: { $0.date != $1.date ? $0.date > $1.date : $0.id > $1.id }) {
            let day = calendar.startOfDay(for: entry.date)
            if current?.day == day {
                current?.entries.append(entry)
            } else {
                if let current { days.append(ActivityDay(day: current.day, entries: gatheringRuns(current.entries))) }
                current = (day, [entry])
            }
        }
        if let current { days.append(ActivityDay(day: current.day, entries: gatheringRuns(current.entries))) }
        return days
    }

    /// What makes two entries the same, for a run: the event with what it was about. A
    /// refresh is the same as another that failed as many feeds, whatever it checked or
    /// brought in (what it brought in is summed).
    private struct RunKey: Hashable {
        let event: ActivityEvent
        let subject: String?
        let showID: Int64?
        let episodeID: Int64?

        init(_ entry: ActivityEntry) {
            if case let .refreshed(_, _, failed, _) = entry.event {
                event = .refreshed(checked: 0, newEpisodes: 0, failed: failed, inBackground: false)
            } else {
                event = entry.event
            }
            subject = entry.subject
            showID = entry.showID
            episodeID = entry.episodeID
        }

        /// What it was about, by name where there is one, else by show and episode: a different
        /// event about the same thing ends a run, as it ends a merge in the log (`recordActivity`).
        var thing: Thing? {
            if let subject { return .named(subject) }
            return showID == nil && episodeID == nil ? nil : .row(showID: showID, episodeID: episodeID)
        }

        enum Thing: Hashable {
            case named(String)
            case row(showID: Int64?, episodeID: Int64?)
        }

        /// A day's uneventful refreshes are one line whatever stands between them: a screen of
        /// "Refreshed 95 shows" said nothing more.
        var runsAllDay: Bool {
            if case .refreshed(_, _, 0, _) = event { true } else { false }
        }
    }

    /// One day's entries, newest first, with each run of the same event gathered into one
    /// line at its latest, "4 times, 2:10–2:55 PM" (`ActivityEntry.detail`): the same two
    /// feeds failing at every refresh, or "Refreshed 94 shows · 2 failed" every 20 minutes.
    /// A run goes on over entries of other events that themselves come round again in the
    /// day (a refresh and its failures, in turn), and is broken by one that happens once, or
    /// by a different event about the same show or episode (followed, unfollowed, followed
    /// again are three lines).
    static func gatheringRuns(_ entries: [ActivityEntry]) -> [ActivityEntry] {
        let keys = entries.map(RunKey.init)
        var occurrences: [RunKey: Int] = [:]
        for key in keys { occurrences[key, default: 0] += 1 }
        var gathered: [ActivityEntry] = []
        // Each key's line being gathered into, by its place in `gathered`.
        var open: [RunKey: Int] = [:]
        for (entry, key) in zip(entries, keys) {
            if let thing = key.thing {
                open = open.filter { $0.key == key || $0.key.thing != thing }
            }
            if occurrences[key, default: 0] == 1 {
                // Happening once, it breaks every run but the day's clean refreshes.
                open = open.filter { $0.key.runsAllDay }
                gathered.append(entry)
                continue
            }
            guard let index = open[key] else {
                open[key] = gathered.count
                gathered.append(entry)
                continue
            }
            let kept = gathered[index]
            var event = kept.event
            if case let .refreshed(checked, keptNew, failed, keptInBackground) = kept.event,
               case let .refreshed(_, newEpisodes, _, inBackground) = entry.event {
                event = .refreshed(checked: checked, newEpisodes: keptNew + newEpisodes, failed: failed,
                                   inBackground: keptInBackground && inBackground)
            }
            var folded = ActivityEntry(
                id: kept.id, date: kept.date, event: event,
                subject: kept.subject, showID: kept.showID, episodeID: kept.episodeID,
                repeatCount: kept.repeatCount + 1
            )
            folded.firstDate = entry.date
            gathered[index] = folded
        }
        return gathered
    }

    /// "Today", "Yesterday", then "Tuesday, Nov 3".
    public static func title(for day: Date, calendar: Calendar = .autoupdatingCurrent) -> String {
        if calendar.isDateInToday(day) { return String(localized: "Today", bundle: .module) }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday", bundle: .module) }
        return day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
    }

    public init(day: Date, entries: [ActivityEntry]) {
        self.day = day
        self.entries = entries
    }
}
