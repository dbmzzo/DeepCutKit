// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// One synced fact: a value and the stamp it was written with.
public struct SyncField: Hashable, Sendable, CustomStringConvertible {
    public var value: SyncValue
    var stamp: SyncStamp

    public init(value: SyncValue, stamp: SyncStamp) {
        self.value = value
        self.stamp = stamp
    }

    /// The one merge of sync, for every field of every kind: the greater stamp wins. On a
    /// tie of stamps, which only seeds written alike on every device at the same stamp meet
    /// (a device never writes a field twice under one stamp), the greater canonical text wins,
    /// so the merge is still a join (commutative, associative, idempotent).
    static func join(_ a: SyncField, _ b: SyncField) -> SyncField {
        if a.stamp != b.stamp { return a.stamp < b.stamp ? b : a }
        return a.value.canonical >= b.value.canonical ? a : b
    }

    /// Whether `self` would win over `other` (and differs from it).
    func beats(_ other: SyncField) -> Bool {
        SyncField.join(self, other) == self && self != other
    }

    public var description: String { "\(value) @\(stamp)" }
}

/// The merge of two states (or a state and a delta) of one record: field by field.
func joinSyncFields(_ a: [String: SyncField], _ b: [String: SyncField]) -> [String: SyncField] {
    a.merging(b, uniquingKeysWith: SyncField.join)
}

/// Which synced thing a record is, by natural keys only: a feed is `FeedIdentity.key`, an
/// episode its feed key and GUID, a list its sync id. A record names something whether or not
/// it is on this device.
public struct SyncRecordKey: Hashable, Comparable, Sendable, CustomStringConvertible {
    public var kind: String
    var parts: [String]

    public init(kind: String, parts: [String]) {
        self.kind = kind
        self.parts = parts
    }

    public static func show(feedKey: String) -> SyncRecordKey { SyncRecordKey(kind: "show", parts: [feedKey]) }
    public static func episode(feedKey: String, guid: String) -> SyncRecordKey {
        SyncRecordKey(kind: "ep", parts: [feedKey, guid])
    }

    /// The feed of a show's or an episode's record.
    var feedKey: String? { kind == "show" || kind == "ep" ? parts.first : nil }

    /// The separator in the database's text of a key: the unit separator, which XML 1.0 can't
    /// carry, so no feed address or GUID holds one.
    public static let separator: Character = "\u{1F}"

    /// The key as the database keeps it: kind and parts joined by `separator`.
    var storageKey: String {
        ([kind] + parts).joined(separator: String(SyncRecordKey.separator))
    }

    public init?(storageKey: String) {
        let pieces = storageKey.split(separator: SyncRecordKey.separator, omittingEmptySubsequences: false).map(String.init)
        guard let kind = pieces.first, !kind.isEmpty else { return nil }
        self.init(kind: kind, parts: Array(pieces.dropFirst()))
    }

    /// The prefix every record of a feed's episodes starts with in `storageKey`, and the first
    /// text past them all (for a range scan).
    static func episodeRange(feedKey: String) -> (from: String, to: String) {
        let from = "ep" + String(separator) + feedKey + String(separator)
        let to = "ep" + String(separator) + feedKey + "\u{20}"
        return (from, to)
    }

    /// The name a store keeps the record under: short and of fixed shape whatever the keys
    /// (CloudKit takes 255 characters at most). The body carries the keys themselves.
    public var wireName: String {
        let digest = SHA256.hash(data: Data(storageKey.utf8))
        return Self.wirePrefix + kind + "-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// A fixed storage name, not a version of anything the reader sees: every record already
    /// on a server is named with it, so it never changes.
    static let wirePrefix = "v4-"

    public static func < (a: SyncRecordKey, b: SyncRecordKey) -> Bool { a.storageKey < b.storageKey }

    public var description: String { ([kind] + parts).joined(separator: ":") }
}
