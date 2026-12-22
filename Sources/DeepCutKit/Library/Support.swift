// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(Network)
import Network
#endif

/// `Int(_:)` traps on infinity, NaN and anything past `Int.max`, and a feed's duration (or one
/// stored before feeds were checked) can be any of those. Every seconds-to-`Int` goes through this.
enum WholeSeconds: Sendable {
    static func of(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else {
            return 0
        }
        return value >= Double(Int.max) ? Int.max : Int(value)
    }
}

/// An error whose own description is written for the reader, so `ErrorAlert` shows it as it is.
public protocol ReaderFacingError: LocalizedError {}

/// What kind of network the device is on, asked once. Waits an instant for the first report.
public enum NetworkConditions: Sendable {
    /// Whether the current network is in Low Data Mode.
    public static func isConstrained() async -> Bool {
        #if canImport(Network)
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor {
            return path.isConstrained
        }
        #endif
        return false
    }

    /// Whether the current network is cellular, a hotspot or in Low Data Mode: one a download
    /// nobody is watching shouldn't start on.
    public static func isMetered() async -> Bool {
        #if canImport(Network)
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        for await path in monitor {
            return path.isExpensive || path.isConstrained
        }
        #endif
        return false
    }
}
