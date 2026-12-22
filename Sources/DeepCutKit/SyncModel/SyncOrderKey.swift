// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Order keys for sync's ordered sets (a list's hand-added members, Up Next): fractions
/// 0.d1d2… in some base, compared by value (a key shorter than another reads as padded with
/// zeros). A key between two others is their midpoint with the writing device's digits
/// appended, so two devices placing an element between the same neighbours make different
/// keys. It is the model's `OrderKey` (`Docs/SyncModel.md`), generalised from base 10 and a
/// one-digit device to any base and a fixed number of device digits: with base 10 and one digit
/// it is the model's exactly.
///
/// Written as text, a digit a character of `0-9A-Za-z`.
struct SyncOrderKey: Sendable, Hashable {
    var base: Int
    var deviceWidth: Int

    init(base: Int = 62, deviceWidth: Int = 6) {
        precondition((2...62).contains(base) && deviceWidth >= 1)
        self.base = base
        self.deviceWidth = deviceWidth
    }

    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    func text(_ digits: [Int]) -> String { String(digits.map { Self.alphabet[$0] }) }

    private static let values: [Int] = {
        var table = [Int](repeating: -1, count: 128)
        for (index, c) in alphabet.enumerated() { table[Int(c.asciiValue!)] = index }
        return table
    }()

    func digits(_ text: String) -> [Int] {
        var out: [Int] = []
        out.reserveCapacity(text.utf8.count)
        for byte in text.utf8 where byte < 128 {
            let value = Self.values[Int(byte)]
            if value >= 0, value < base { out.append(value) }
        }
        return out
    }

    /// -1, 0 or 1, by value.
    static func compare(_ a: [Int], _ b: [Int]) -> Int {
        let n = max(a.count, b.count)
        for i in 0..<n {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    /// The device's digits: its id in this base, the last `deviceWidth` digits.
    func deviceDigits(_ device: Int64) -> [Int] {
        var out = [Int](repeating: 0, count: deviceWidth)
        var n = UInt64(bitPattern: device)
        for i in stride(from: deviceWidth - 1, through: 0, by: -1) {
            out[i] = Int(n % UInt64(base))
            n /= UInt64(base)
        }
        return out
    }

    private func padded(_ k: [Int], _ len: Int) -> [Int] {
        Array((k + [Int](repeating: 0, count: max(0, len - k.count))).prefix(len))
    }

    /// A key strictly between `lo` and `hi` (nil: the ends), or nil if there is none or it
    /// would need more than 64 digits. The model's rule. First the least length where the two,
    /// each cut to that length, are at least 4 apart. Between two, or with neither, the key is
    /// their midpoint at that length. At one end (an add at the front or the back) it is two
    /// steps from the one neighbour at twice that length: the step is about the square of the
    /// distance left to the end, so a run of adds at an end grows keys by a digit only as the
    /// run's length grows by a factor (a run of 4,000 in base 62 stays at four digits). Then the
    /// device's digits. (A midpoint at the neighbours' own length grew the key by the device's
    /// digits on every add, and a list of 4,050 added at once took minutes to read.)
    func between(_ lo: [Int]?, _ hi: [Int]?, device: Int64) -> [Int]? {
        if let lo, let hi, Self.compare(lo, hi) >= 0 { return nil }
        func cut(_ len: Int) -> (a: [Int], b: [Int]) {
            // a and b as len+1 digits (b may be base^len, one digit longer).
            ([0] + padded(lo ?? [], len), hi.map { [0] + padded($0, len) } ?? ([1] + [Int](repeating: 0, count: len)))
        }
        var least = 1
        while least <= 64, !gapAtLeastFour(cut(least).a, cut(least).b) { least += 1 }
        guard least <= 64 else { return nil }
        let atEnd = (lo == nil) != (hi == nil)
        let len = atEnd && least * 2 <= 64 ? least * 2 : least
        let (a, b) = cut(len)
        let m: [Int]
        if !atEnd {
            m = Array(halve(add(a, b)).suffix(len + 1))
        } else if hi == nil {
            m = addSmall(a, 2)
        } else {
            m = addSmall(b, -2)
        }
        return Array(m.suffix(len)) + deviceDigits(device)
    }

    /// `a` (len+1 digits) plus a small `n`, which may be negative; the result stays in range.
    private func addSmall(_ a: [Int], _ n: Int) -> [Int] {
        var out = a
        var carry = n
        for i in stride(from: out.count - 1, through: 0, by: -1) where carry != 0 {
            let s = out[i] + carry
            out[i] = ((s % base) + base) % base
            carry = s >= 0 ? s / base : -((-s + base - 1) / base)
        }
        return out
    }

    private func add(_ a: [Int], _ b: [Int]) -> [Int] {
        var out = [Int](repeating: 0, count: a.count + 1)
        var carry = 0
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            let s = a[i] + b[i] + carry
            out[i + 1] = s % base
            carry = s / base
        }
        out[0] = carry
        return out
    }

    private func halve(_ a: [Int]) -> [Int] {
        var out = [Int](repeating: 0, count: a.count)
        var rest = 0
        for i in 0..<a.count {
            let v = rest * base + a[i]
            out[i] = v / 2
            rest = v % 2
        }
        return out
    }

    private func gapAtLeastFour(_ a: [Int], _ b: [Int]) -> Bool {
        var diff = [Int](repeating: 0, count: a.count)
        var borrow = 0
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            var d = b[i] - a[i] - borrow
            borrow = 0
            if d < 0 { d += base; borrow = 1 }
            diff[i] = d
        }
        if borrow != 0 { return false }
        for i in 0..<(diff.count - 1) where diff[i] != 0 { return true }
        return diff[diff.count - 1] >= 4
    }

    /// Keys for `order` (elements in the order wanted) that keep as many of `current` as
    /// stand in that order already (a longest strictly rising run by key), and give the others
    /// new keys between their neighbours. Returns only the elements whose key changes.
    func rekey(_ order: [String], current: [String: [Int]], device: Int64) -> [String: [Int]] {
        let indexed = order.enumerated().compactMap { i, e in current[e].map { (i, $0) } }
        var tails: [Int] = []
        var previous = [Int](repeating: -1, count: indexed.count)
        for (j, item) in indexed.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if Self.compare(indexed[tails[mid]].1, item.1) < 0 { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { previous[j] = tails[lo - 1] }
            if lo == tails.count { tails.append(j) } else { tails[lo] = j }
        }
        var keep = Set<Int>()
        var j = tails.last ?? -1
        while j >= 0 { keep.insert(indexed[j].0); j = previous[j] }

        var keys: [[Int]?] = order.indices.map { keep.contains($0) ? current[order[$0]] : nil }
        var changed: [String: [Int]] = [:]
        var i = 0
        while i < order.count {
            guard keys[i] == nil else { i += 1; continue }
            var end = i
            while end < order.count, keys[end] == nil { end += 1 }
            var lo = i > 0 ? keys[i - 1] : nil
            let hi = end < order.count ? keys[end] : nil
            for k in i..<end {
                let key = between(lo, hi, device: device) ?? (lo ?? []) + deviceDigits(device)
                keys[k] = key
                changed[order[k]] = key
                lo = key
            }
            i = end
        }
        return changed
    }
}
