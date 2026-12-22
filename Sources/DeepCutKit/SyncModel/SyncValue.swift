// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A synced field's value: a JSON value. What a field means (a cut, an order key, a count) is
/// the reads' business, never the merge's, so the merge needs no more than this.
///
/// Every value has one canonical text (`canonical`: keys sorted, numbers in their shortest
/// form, a whole number as an integer), which is what the database keeps, what the body
/// carries, and what two values are compared by: `.double(3)` and `.int(3)` are the same
/// value, as they are once written down.
public indirect enum SyncValue: Sendable, CustomStringConvertible {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([SyncValue])
    case object([String: SyncValue])

    /// A number, as an integer where it is a whole one a double holds exactly.
    public static func number(_ value: Double) -> SyncValue {
        guard value.isFinite else { return .null }
        if value == value.rounded(), abs(value) < 9_007_199_254_740_992 { return .int(Int64(value)) }
        return .double(value)
    }

    /// A stamp as a value (a cut, a history clear): `[hlc, device]`.
    static func stamp(_ stamp: SyncStamp) -> SyncValue {
        .array([.int(stamp.hlc), .int(stamp.device)])
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value == value.rounded() && abs(value) < 9_007_199_254_740_992: return Int64(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var stampValue: SyncStamp? {
        guard case .array(let parts) = self, parts.count == 2,
              let hlc = parts[0].intValue, let device = parts[1].intValue else { return nil }
        return SyncStamp(hlc: SyncStamp.sane(hlc), device: device)
    }

    /// The value's one text: JSON with keys sorted, no spaces, a whole number as an integer,
    /// and anything not finite as null.
    var canonical: String {
        var out = ""
        write(into: &out)
        return out
    }

    public var description: String { canonical }

    private func write(into out: inout String) {
        switch self {
        case .null: out += "null"
        case .bool(let value): out += value ? "true" : "false"
        case .int(let value): out += String(value)
        case .double(let value):
            switch SyncValue.number(value) {
            case .int(let whole): out += String(whole)
            case .double(let fraction): out += "\(fraction)"
            default: out += "null"
            }
        case .string(let value): SyncValue.writeString(value, into: &out)
        case .array(let items):
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                item.write(into: &out)
            }
            out += "]"
        case .object(let members):
            out += "{"
            for (index, key) in members.keys.sorted().enumerated() {
                if index > 0 { out += "," }
                SyncValue.writeString(key, into: &out)
                out += ":"
                members[key]!.write(into: &out)
            }
            out += "}"
        }
    }

    private static func writeString(_ value: String, into out: inout String) {
        out += "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    /// Reads a value from JSON text.
    public static func parse(_ text: String) throws -> SyncValue {
        try parse(Data(text.utf8))
    }

    public static func parse(_ data: Data) throws -> SyncValue {
        try JSONDecoder().decode(SyncValue.self, from: data)
    }
}

extension SyncValue: Hashable {
    public static func == (a: SyncValue, b: SyncValue) -> Bool { a.canonical == b.canonical }
    public func hash(into hasher: inout Hasher) { hasher.combine(canonical) }
}

extension SyncValue: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SyncValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: SyncValue].self))
        }
    }
}
