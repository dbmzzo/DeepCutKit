// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// What an archive keeps, as a file a person writes:
//
//   interval: 6h              # how often a host checks; read by the host, not here
//   keep: all                 # for every show that doesn't say: all, or its newest so many
//   since: 2020-01-01         # for every show that doesn't say: published from then on
//   max_speed: 5MB            # the most to download in a second
//   max_per_check: 50         # the most episodes to fetch each time
//   hours: 01:00-07:00        # fetch only between these, by the host's clock
//   min_free: 500GB           # fetch nothing that would leave less room than this
//   shows:
//     - feed: https://example.com/feed.xml
//       name: A Show          # for the person reading the file
//       keep: 50
//     - feed: https://example.com/other.xml
//       since: 2024-01-01
//     - https://example.com/third.xml
//
// A show not in the file is not kept. The file is the small part of YAML shown: keys with
// plain or quoted values, one list of shows, comments from a `#` that starts a line or
// follows a space. Anything else is refused with its line, never guessed at.

/// What an archive keeps: which shows, and how much of each.
public struct ArchiveConfig: Sendable, Equatable {
    /// How much of a show.
    public enum Amount: Sendable, Equatable {
        case all
        /// Its newest so many.
        case newest(Int)
    }

    public struct Show: Sendable, Equatable {
        /// The feed's address, as written.
        public var feed: String
        /// What the file calls it, for the person reading it.
        public var name: String?
        public var keep: Amount
        /// Only episodes published at or after this.
        public var since: Date?

        public init(feed: String, name: String? = nil, keep: Amount = .all, since: Date? = nil) {
            self.feed = feed
            self.name = name
            self.keep = keep
            self.since = since
        }
    }

    /// The hours of the day episodes may be fetched in, as minutes from midnight. A window
    /// that ends before it starts runs through midnight.
    public struct Hours: Sendable, Equatable {
        public var start: Int
        public var end: Int

        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }

        /// Whether a minute of the day is inside. One that starts and ends alike is the whole day.
        public func contains(minuteOfDay minute: Int) -> Bool {
            if start == end { return true }
            return start < end ? (start ..< end).contains(minute) : minute >= start || minute < end
        }

        public func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            return contains(minuteOfDay: (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
        }
    }

    public var shows: [Show]
    /// How often to check, in seconds, where the file says.
    public var interval: TimeInterval?
    /// The most bytes to download in a second.
    public var maxSpeed: Int64?
    /// The most episodes to fetch in one check.
    public var maxPerCheck: Int?
    /// When episodes may be fetched; feeds are checked at any hour.
    public var hours: Hours?
    /// The room to leave on the archive's disk, in bytes.
    public var minFree: Int64?
    /// The address the archive's folder is served at, where it is: each show then gets a
    /// feed of what is kept of it.
    public var feedsAt: URL?

    public init(
        shows: [Show] = [], interval: TimeInterval? = nil, maxSpeed: Int64? = nil, maxPerCheck: Int? = nil,
        hours: Hours? = nil, minFree: Int64? = nil, feedsAt: URL? = nil
    ) {
        self.feedsAt = feedsAt
        self.shows = shows
        self.interval = interval
        self.maxSpeed = maxSpeed
        self.maxPerCheck = maxPerCheck
        self.hours = hours
        self.minFree = minFree
    }

    /// The file's text read, or the first thing in it that can't be.
    public static func parse(_ text: String) throws -> ArchiveConfig {
        var config = ArchiveConfig()
        var defaultKeep = Amount.all
        var defaultSince: Date?
        // What each show says for itself, so the file's own `keep` and `since` may come after.
        var said: [(keep: Bool, since: Bool)] = []
        var inShows = false
        var sawShows = false
        var itemIndent: Int?

        for (offset, raw) in text.components(separatedBy: .newlines).enumerated() {
            let number = offset + 1
            func refuse(_ message: String) -> ArchiveConfigError { ArchiveConfigError(line: number, message: message) }

            guard !raw.contains("\t") else {
                throw refuse(String(localized: "Indent with spaces, not tabs.", bundle: .module))
            }
            let line = withoutComment(raw)
            let content = line.trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty, content != "---" else { continue }
            let indent = line.prefix { $0 == " " }.count

            if indent == 0, !content.hasPrefix("-") {
                inShows = false
                let (key, value) = try pair(content, refuse)
                switch key {
                case "shows":
                    guard value.isEmpty else {
                        throw refuse(String(localized: "“shows:” is followed by one show a line, each starting with “- ”.", bundle: .module))
                    }
                    inShows = true
                    sawShows = true
                    itemIndent = nil
                case "interval":
                    guard let seconds = seconds(value) else {
                        throw refuse(String(localized: "An interval is a time such as 30m, 6h or 1d.", bundle: .module))
                    }
                    config.interval = seconds
                case "keep":
                    defaultKeep = try amount(value, refuse)
                case "since":
                    defaultSince = try date(value, refuse)
                case "max_speed":
                    guard let bytes = byteCount(value.hasSuffix("/s") ? String(value.dropLast(2)) : value) else {
                        throw refuse(String(localized: "max_speed is a size a second, such as 500KB or 5MB.", bundle: .module))
                    }
                    config.maxSpeed = bytes
                case "max_per_check":
                    guard let count = Int(value), count > 0 else {
                        throw refuse(String(localized: "max_per_check is a number of episodes.", bundle: .module))
                    }
                    config.maxPerCheck = count
                case "hours":
                    guard let hours = hours(value) else {
                        throw refuse(String(localized: "hours is a start and an end, such as 01:00-07:00.", bundle: .module))
                    }
                    config.hours = hours
                case "min_free":
                    guard let bytes = byteCount(value) else {
                        throw refuse(String(localized: "min_free is a size, such as 500GB.", bundle: .module))
                    }
                    config.minFree = bytes
                case "feeds_at":
                    guard let address = servedAddress(value) else {
                        throw refuse(String(localized: "feeds_at is the address the archive’s folder is served at, such as http://192.168.1.20:8089/a-long-secret.", bundle: .module))
                    }
                    config.feedsAt = address
                default:
                    throw refuse(String(localized: "“\(key)” isn’t a setting here: interval, keep, since, max_speed, max_per_check, hours, min_free, feeds_at and shows are.", bundle: .module))
                }
                continue
            }

            guard inShows else {
                throw refuse(String(localized: "This line belongs to nothing: shows go under “shows:”.", bundle: .module))
            }

            var field = content
            if content.hasPrefix("-") {
                if let itemIndent, indent != itemIndent {
                    throw refuse(String(localized: "Each show’s “-” starts in the same column.", bundle: .module))
                }
                itemIndent = indent
                config.shows.append(Show(feed: ""))
                said.append((false, false))
                field = String(content.dropFirst()).trimmingCharacters(in: .whitespaces)
                guard !field.isEmpty else { continue }
                // A show given as its address alone.
                if !field.contains(": "), !field.hasSuffix(":") {
                    config.shows[config.shows.count - 1].feed = unquoted(field)
                    continue
                }
            } else {
                guard let itemIndent, indent > itemIndent, !config.shows.isEmpty else {
                    throw refuse(String(localized: "A show starts with “- ”.", bundle: .module))
                }
            }

            let (key, value) = try pair(field, refuse)
            let last = config.shows.count - 1
            switch key {
            case "feed": config.shows[last].feed = value
            case "name": config.shows[last].name = value
            case "keep":
                config.shows[last].keep = try amount(value, refuse)
                said[last].keep = true
            case "since":
                config.shows[last].since = try date(value, refuse)
                said[last].since = true
            default:
                throw refuse(String(localized: "“\(key)” isn’t something a show has: feed, name, keep and since are.", bundle: .module))
            }
        }

        guard sawShows else {
            throw ArchiveConfigError(line: 0, message: String(localized: "The file has no “shows:”.", bundle: .module))
        }
        for index in config.shows.indices {
            guard !config.shows[index].feed.isEmpty else {
                let name = config.shows[index].name ?? String(index + 1)
                throw ArchiveConfigError(line: 0, message: String(localized: "Show \(name) has no feed.", bundle: .module))
            }
            if !said[index].keep { config.shows[index].keep = defaultKeep }
            if !said[index].since { config.shows[index].since = defaultSince }
        }
        return config
    }

    /// The line up to a comment: a `#` that starts it or follows a space, outside quotes.
    private static func withoutComment(_ line: String) -> String {
        var quote: Character?
        var previous: Character = " "
        for index in line.indices {
            let character = line[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "#", previous == " " {
                return String(line[..<index])
            }
            previous = character
        }
        return line
    }

    /// An http or https address with a host, without a query or the slashes at its end.
    public static func servedAddress(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.query == nil, url.fragment == nil
        else { return nil }
        return url
    }

    private static func pair(_ text: String, _ refuse: (String) -> ArchiveConfigError) throws -> (key: String, value: String) {
        if text.hasSuffix(":"), !text.dropLast().contains(": ") {
            return (String(text.dropLast()).trimmingCharacters(in: .whitespaces), "")
        }
        guard let colon = text.range(of: ": ") else {
            throw refuse(String(localized: "Expected a name, a colon, a space and a value.", bundle: .module))
        }
        let key = text[..<colon.lowerBound].trimmingCharacters(in: .whitespaces)
        return (key, unquoted(text[colon.upperBound...].trimmingCharacters(in: .whitespaces)))
    }

    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" else { return value }
        return String(value.dropFirst().dropLast())
    }

    private static func amount(_ value: String, _ refuse: (String) -> ArchiveConfigError) throws -> Amount {
        if value.lowercased() == "all" { return .all }
        guard let count = Int(value), count > 0 else {
            throw refuse(String(localized: "keep is “all” or a number of episodes.", bundle: .module))
        }
        return .newest(count)
    }

    /// A day as `2024-01-31`, at its start in UTC.
    private static func date(_ value: String, _ refuse: (String) -> ArchiveConfigError) throws -> Date {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        guard parts.count == 3, value.split(separator: "-").count == 3,
              (1...12).contains(parts[1]), (1...31).contains(parts[2]),
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else {
            throw refuse(String(localized: "since is a day written as 2024-01-31.", bundle: .module))
        }
        return date
    }

    /// `500KB`, `5MB`, `1.5 GB`, `2TB` or a plain number of bytes; thousands, as disks are sold.
    private static func byteCount(_ value: String) -> Int64? {
        let text = value.uppercased().replacingOccurrences(of: " ", with: "")
        let units: [(String, Double)] = [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3), ("B", 1)]
        for (suffix, scale) in units where text.hasSuffix(suffix) {
            // No more than a 64-bit count holds, and at least a byte: past it is a mistake.
            guard let amount = Double(text.dropLast(suffix.count)), amount.isFinite, amount > 0 else { return nil }
            let bytes = amount * scale
            guard bytes >= 1, bytes < largestByteCount else { return nil }
            return Int64(bytes)
        }
        guard let amount = Int64(text), amount > 0, Double(amount) < largestByteCount else { return nil }
        return amount
    }

    /// The most a size may be: an exabyte, far past any disk or line an archive meets, and
    /// inside what a 64-bit count holds (about 9.2 of them).
    static let largestByteCount: Double = 1e18

    /// `01:00-07:00`, `1-7` or `22:30-6`.
    private static func hours(_ value: String) -> Hours? {
        func minutes(_ text: Substring) -> Int? {
            let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count), let hour = Int(parts[0]), (0...24).contains(hour) else { return nil }
            let minute = parts.count == 2 ? Int(parts[1]) : 0
            guard let minute, (0..<60).contains(minute), hour < 24 || minute == 0 else { return nil }
            return (hour * 60 + minute) % 1440
        }
        let ends = value.split(separator: "-", omittingEmptySubsequences: false)
        guard ends.count == 2, let start = minutes(ends[0]), let end = minutes(ends[1]) else { return nil }
        return Hours(start: start, end: end)
    }

    /// `90`, `90s`, `30m`, `6h` or `1d`, in seconds.
    private static func seconds(_ value: String) -> TimeInterval? {
        let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600, "d": 86400]
        guard let last = value.last else { return nil }
        let number = units[last] == nil ? value : String(value.dropLast())
        guard let amount = Double(number), amount.isFinite, amount > 0 else { return nil }
        let seconds = amount * (units[last] ?? 1)
        // At most a year: a host sleeps for it, and a sleep past that is a mistake.
        guard seconds <= 366 * 86400 else { return nil }
        return seconds
    }
}

/// What in an archive's file couldn't be read, and where.
public struct ArchiveConfigError: ReaderFacingError, Equatable {
    /// The line, from 1; 0 for the file as a whole.
    public var line: Int
    public var message: String

    public var errorDescription: String? {
        line > 0 ? String(localized: "Line \(line): \(message)", bundle: .module) : message
    }
}
