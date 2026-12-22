// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A record of sync on the wire: its natural keys and some of its fields, each with its
/// stamp. A whole record and a delta (some of its fields) have the same shape, and merging
/// either is the same join. Carried inside a store's encrypted body:
///
/// ```json
/// {"f":{"played":[true,1763700000123004,7],"pos":[1820,1763699999000000,3]},"r":["ep","//host/feed","guid"],"v":4}
/// ```
public struct SyncBody: Hashable, Sendable {
    /// The wire format's number (`"v"`): a fixed storage value, not a version of anything the
    /// reader sees. A body with a higher one is from a later build and isn't read.
    static let version: Int64 = 4

    public var record: SyncRecordKey
    var fields: [String: SyncField]

    public init(record: SyncRecordKey, fields: [String: SyncField]) {
        self.record = record
        self.fields = fields
    }

    enum DecodingError: Error, Equatable {
        /// Written by a later build in a format this one can't read: hold back, don't guess.
        case newerFormat(Int64)
        case malformed(String)
    }

    /// The merge of two bodies of one record.
    public func joined(with other: SyncBody) -> SyncBody {
        precondition(record == other.record, "joining bodies of two records")
        return SyncBody(record: record, fields: joinSyncFields(fields, other.fields))
    }

    /// The body without the fields stamped past what can be read at `nowMs`
    /// (`SyncStamp.readLimit`): malformed, never applied and never kept by a store's join.
    func refusingFarFuture(nowMs: Int64) -> SyncBody {
        let limit = SyncStamp.readLimit(nowMs: nowMs)
        guard fields.values.contains(where: { $0.stamp.hlc > limit }) else { return self }
        return SyncBody(record: record, fields: fields.filter { $0.value.stamp.hlc <= limit })
    }

    /// How many of the body's fields are stamped past what can be read at `nowMs`.
    func farFutureFieldCount(nowMs: Int64) -> Int {
        let limit = SyncStamp.readLimit(nowMs: nowMs)
        return fields.values.filter { $0.stamp.hlc > limit }.count
    }

    /// The body as a value, in canonical text when written.
    public var value: SyncValue {
        var f: [String: SyncValue] = [:]
        for (name, field) in fields {
            f[name] = .array([field.value, .int(field.stamp.hlc), .int(field.stamp.device)])
        }
        return .object([
            "v": .int(SyncBody.version),
            "r": .array(([record.kind] + record.parts).map(SyncValue.string)),
            "f": .object(f)
        ])
    }

    public func encoded() -> Data { Data(value.canonical.utf8) }

    public static func decode(_ data: Data) throws -> SyncBody {
        let parsed: SyncValue
        do {
            parsed = try SyncValue.parse(data)
        } catch {
            throw DecodingError.malformed("not JSON")
        }
        guard case .object(let top) = parsed else { throw DecodingError.malformed("not an object") }
        guard let version = top["v"]?.intValue else { throw DecodingError.malformed("no version") }
        if version > SyncBody.version { throw DecodingError.newerFormat(version) }
        guard version == SyncBody.version else { throw DecodingError.malformed("version \(version)") }
        guard case .array(let keyParts)? = top["r"] else { throw DecodingError.malformed("no record") }
        let strings = keyParts.compactMap(\.stringValue)
        guard strings.count == keyParts.count, let kind = strings.first, !kind.isEmpty,
              !strings.contains(where: { $0.contains(SyncRecordKey.separator) }) else {
            throw DecodingError.malformed("bad record key")
        }
        // A known kind has one shape; readers index its parts. A kind this build doesn't know
        // is kept as it is and read by nothing.
        let partCounts = ["show": 1, "ep": 2, "list": 1, "upnext": 0, "prefs": 0, "history": 0, "totals": 2, "showtotals": 1]
        if let expected = partCounts[kind], strings.count - 1 != expected {
            throw DecodingError.malformed("bad record key")
        }
        guard case .object(let rawFields)? = top["f"] else { throw DecodingError.malformed("no fields") }
        var fields: [String: SyncField] = [:]
        for (name, raw) in rawFields {
            guard case .array(let triple) = raw, triple.count == 3,
                  let hlc = triple[1].intValue, let device = triple[2].intValue,
                  hlc >= 0, SyncStamp.deviceRange.contains(device) else {
                throw DecodingError.malformed("bad field \(name)")
            }
            fields[name] = SyncField(value: triple[0], stamp: SyncStamp(hlc: hlc, device: device))
        }
        return SyncBody(record: SyncRecordKey(kind: kind, parts: Array(strings.dropFirst())), fields: fields)
    }
}
