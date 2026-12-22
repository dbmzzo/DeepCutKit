// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// A stamp of sync (`Docs/SyncModel.md`): a hybrid-logical-clock time and the device
/// that wrote it. `hlc` is a whole number, milliseconds since 1970 times 1000 plus a counter
/// 0...999 under the millisecond, kept as an integer everywhere it goes (the database, the
/// record's body), so no store can cut the counter off. `device` breaks ties, so stamps are
/// totally ordered and every device picks the same winner.
public struct SyncStamp: Hashable, Comparable, Sendable, CustomStringConvertible {
    var hlc: Int64
    var device: Int64

    public init(hlc: Int64, device: Int64) {
        self.hlc = hlc
        self.device = device
    }

    /// The stamp of a starting value (a seeded list, a field never written): anything later wins.
    public static let zero = SyncStamp(hlc: 0, device: 0)

    public static func < (a: SyncStamp, b: SyncStamp) -> Bool {
        a.hlc != b.hlc ? a.hlc < b.hlc : a.device < b.device
    }

    /// 2^32 seconds (7 February 2106) as an hlc. Below 2^53, so a JSON reader that reads
    /// numbers as doubles still reads every stamp exactly.
    static let ceiling: Int64 = (Int64(1) << 32) * 1_000_000

    /// The device ids a library makes (`syncDeviceID`) run 1 through this; 0 is the legacy
    /// device. A stamp from a store carrying another is not read.
    static let deviceRange: ClosedRange<Int64> = 0...Int64(Int32.max)

    /// How far past a reader's own time a stamp may be and still be read: a year and a day.
    /// A field stamped later than that is malformed (a buggy or hostile peer, or a damaged
    /// store) and is never applied, by a library or by a store's join; a write here never has
    /// to pass it, so an edit always travels and settles.
    static let readAheadMs: Int64 = 366 * 86_400_000

    /// The latest hlc a field may carry and be read, at `nowMs`.
    static func readLimit(nowMs: Int64) -> Int64 { sane((nowMs + readAheadMs) * 1000 + 999) }

    /// The system's time in milliseconds, as a store reads it.
    static func systemNowMs() -> Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// What a stamp is compared and kept as, the same on every device: below 0 is 0, past the
    /// ceiling is the ceiling.
    static func sane(_ hlc: Int64) -> Int64 { min(max(hlc, 0), ceiling) }

    public var description: String {
        hlc == 0 && device == 0 ? "0" : "\(hlc / 1000).\(hlc % 1000)@\(device)"
    }
}

/// The hybrid logical clock of sync: the model's `Clock`, with integer stamps. `last` is
/// the last hlc written or seen, kept with the library.
struct SyncHLC: Hashable, Sendable {
    var last: Int64

    init(last: Int64 = 0) { self.last = last }

    /// How far past this device's own time anything moves the clock: a day, in milliseconds.
    static let lead: Int64 = 86_400_000

    /// The furthest a stamp may carry the clock: this device's time and a day.
    static func bound(nowMs: Int64, lead: Int64 = lead) -> Int64 {
        SyncStamp.sane((nowMs + lead) * 1000 + 999)
    }

    /// The hlc of a write: a tick past the clock (or this device's own time), and past
    /// `floor`, the greatest hlc among the fields the write overrides, so a write always beats
    /// what its device saw. Being put past a far-ahead stamp doesn't drag the clock past the
    /// bound.
    mutating func stamp(nowMs: Int64, lead: Int64 = lead, past floor: Int64) -> Int64 {
        let tick = SyncStamp.sane(max(nowMs * 1000, last + 1))
        let s = SyncStamp.sane(max(tick, floor + 1))
        last = max(last, tick, min(s, SyncHLC.bound(nowMs: nowMs, lead: lead)))
        return s
    }

    /// A stamp from another device moves the clock on, never past the bound.
    mutating func observe(_ remote: Int64, nowMs: Int64, lead: Int64 = lead) {
        last = max(last, min(SyncStamp.sane(remote), SyncHLC.bound(nowMs: nowMs, lead: lead)))
    }
}
