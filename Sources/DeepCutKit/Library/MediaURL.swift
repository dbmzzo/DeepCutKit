// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Turns a feed-supplied string into a URL we're willing to hand to a player or an
/// image loader, or nothing.
///
/// Feeds are not careful: values arrive padded with whitespace, empty, or pointing
/// at schemes we have no business following. The rules are deliberately narrow —
/// a local file has to actually exist, and anything remote has to be http(s), so a
/// `file://` path from a stale download record or a `javascript:` URL from a hostile
/// feed never reaches `AVPlayer` or `URLSession`.
public enum MediaURL: Sendable {
    public static func parse(_ rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        guard let url = URL(string: trimmed) else {
            return nil
        }

        if url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }

        return url
    }
}

/// Where a fetch may be redirected: only to http(s), and from a public host never into the local
/// network. Checked hop by hop, so a chain can't launder either. A redirect from https down to
/// http is allowed: plain-http feeds and audio are already allowed, and refusing the downgrade
/// broke real feeds that moved that way.
enum RedirectPolicy: Sendable {
    static func allows(from source: URL?, to target: URL?) -> Bool {
        guard let targetScheme = target?.scheme?.lowercased(),
              targetScheme == "http" || targetScheme == "https"
        else {
            return false
        }
        // A public host can't send the phone into its own network (a router's admin page, say).
        // A feed on that network can still redirect within it.
        if let targetHost = target?.host(), PrivateAddress.isPrivate(host: targetHost) {
            return source?.host().map(PrivateAddress.isPrivate(host:)) ?? false
        }
        return true
    }
}

/// Hosts on this device or its local network: loopback, link-local, private and shared ranges,
/// and `.local` names. `isPrivate(host:)` judges the name as written; `resolvesPrivately(host:)`
/// asks DNS too, for a public name that leads into the local network.
enum PrivateAddress: Sendable {
    static func isPrivate(host rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }
        if let v4 = ipv4Bytes(host) {
            return isPrivate(v4: v4)
        }
        if let v6 = ipv6Bytes(host) {
            if v6.allSatisfy({ $0 == 0 }) { return true } // ::
            if v6[0 ..< 15].allSatisfy({ $0 == 0 }), v6[15] == 1 { return true } // ::1
            // Link-local fe80::/10 and unique-local fc00::/7.
            if v6[0] == 0xFE, v6[1] & 0xC0 == 0x80 { return true }
            if v6[0] & 0xFE == 0xFC { return true }
            // Multicast ff00::/8.
            if v6[0] == 0xFF { return true }
            // NAT64 (64:ff9b::/96): an IPv4 address behind the well-known prefix.
            if v6[0] == 0, v6[1] == 0x64, v6[2] == 0xFF, v6[3] == 0x9B, v6[4 ..< 12].allSatisfy({ $0 == 0 }) {
                return isPrivate(v4: Array(v6[12 ..< 16]))
            }
            // An IPv4 address carried in IPv6: mapped (::ffff:a.b.c.d) or compatible (::a.b.c.d).
            if v6[0 ..< 10].allSatisfy({ $0 == 0 }), (v6[10] == 0xFF && v6[11] == 0xFF) || (v6[10] == 0 && v6[11] == 0) {
                return isPrivate(v4: Array(v6[12 ..< 16]))
            }
        }
        return false
    }

    private static func isPrivate(v4: [UInt8]) -> Bool {
        switch (v4[0], v4[1]) {
        case (0, _), (10, _), (127, _): return true
        case (169, 254), (192, 168): return true
        case (172, 16 ... 31): return true
        case (100, 64 ... 127): return true
        // Benchmarking (198.18/15), and multicast and reserved (224/3): none is a public host.
        case (198, 18 ... 19), (224 ... 255, _): return true
        default: return false
        }
    }

    /// Read as the system reads it, so every spelling it connects to counts: `2130706433`,
    /// `0x7f.1`, `017700000001` and `127.1` are all 127.0.0.1. Judged by four dotted decimals
    /// alone, those went through as public names.
    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        guard !host.isEmpty, host.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == "x" }) else { return nil }
        var address = in_addr()
        guard inet_aton(host, &address) != 0 else { return nil }
        let value = UInt32(bigEndian: address.s_addr)
        return [UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }

    /// Any IPv6 spelling (`0::1`, `::ffff:7f00:1`), with a zone (`%en0`) left off.
    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        guard host.contains(":") else { return nil }
        let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var address = in6_addr()
        guard inet_pton(AF_INET6, bare, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }
}

/// Applies `RedirectPolicy` to a task. A refused redirect leaves its 3xx as the reply, which
/// every caller already treats as a failed fetch.
public final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public static let shared = RedirectGuard()

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(RedirectPolicy.allows(from: response.url, to: request.url) ? request : nil)
    }
}

/// `RedirectGuard` for one download, with a size limit: the task is cancelled once more than
/// `limit` bytes have arrived, or are promised, so audio that never ends can't fill the device.
/// One per download: it watches the task it's given.
final class CappedDownloadGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Far past any real episode; clip export stops at the same size.
    static let maxEpisodeBytes: Int64 = 2 * 1024 * 1024 * 1024

    static func isTooLarge(written: Int64, expected: Int64, limit: Int64 = maxEpisodeBytes) -> Bool {
        written > limit || expected > limit
    }

    private let limit: Int64
    private let onProgress: (@Sendable (Double) -> Void)?
    private let onWaitingForConnectivity: (@Sendable () -> Void)?
    #if canImport(Darwin)
    private var observation: NSKeyValueObservation?
    #endif

    /// `onProgress` gets the download's fraction as it grows; `onWaitingForConnectivity` is told
    /// when the task is held back for a network it may use.
    init(
        limit: Int64 = maxEpisodeBytes,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onWaitingForConnectivity: (@Sendable () -> Void)? = nil
    ) {
        self.limit = limit
        self.onProgress = onProgress
        self.onWaitingForConnectivity = onWaitingForConnectivity
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        onWaitingForConnectivity?()
    }

    #if canImport(Darwin)
    /// The async download call never passes `didWriteData` to a task's own delegate (it never
    /// fired, so the cap was dead), so the bytes are watched through the task's progress, as the
    /// clip exporter does.
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted, options: [.initial, .new]) { [limit, onProgress, weak task] progress, _ in
            guard let task else { return }
            if Self.isTooLarge(written: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive, limit: limit) {
                task.cancel()
            }
            onProgress?(progress.fractionCompleted)
        }
    }
    #endif

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(RedirectPolicy.allows(from: response.url, to: request.url) ? request : nil)
    }
}

extension PodcastEpisode {
    /// The episode's download when its file is still there, otherwise the feed's audio link.
    public var playableAudioURL: URL? {
        if let localFileURL = download?.localFileURL,
           FileManager.default.fileExists(atPath: localFileURL.path)
        {
            return localFileURL
        }

        return MediaURL.parse(audioURL)
    }
}

extension PrivateAddress {
    /// Whether a name that is public as written resolves to a private address: a feed's link to
    /// `router.example` that DNS points at 192.168.1.1. A name private as written, or one that
    /// doesn't resolve, is false: the first was judged where the link was read, and the second
    /// fails to connect anyway. The answer can change between this lookup and the connection,
    /// so it stops a link, not a DNS server set on rebinding.
    static func resolvesPrivately(host: String) async -> Bool {
        guard !isPrivate(host: host) else { return false }
        let addresses = await Resolver.shared.addresses(of: host)
        return addresses.contains(where: isPrivate(host:))
    }

    /// Looks a name up off the caller's thread. Tests answer for it (`answer`), so they never
    /// reach real DNS.
    final class Resolver: @unchecked Sendable {
        static let shared = Resolver()
        private let lock = NSLock()
        private var answer: (@Sendable (String) -> [String])?

        func answer(with resolve: (@Sendable (String) -> [String])?) {
            lock.lock()
            answer = resolve
            lock.unlock()
        }

        func addresses(of host: String) async -> [String] {
            if let answer = lock.withLock({ answer }) { return answer(host) }
            return await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Self.systemAddresses(of: host))
                }
            }
        }

        private static func systemAddresses(of host: String) -> [String] {
            var hints = addrinfo()
            #if canImport(Darwin)
            hints.ai_socktype = SOCK_STREAM
            #else
            hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
            #endif
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
            defer { freeaddrinfo(first) }
            var addresses: [String] = []
            var entry: UnsafeMutablePointer<addrinfo>? = first
            while let current = entry {
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(
                    current.pointee.ai_addr, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST
                ) == 0 {
                    addresses.append(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
                }
                entry = current.pointee.ai_next
            }
            return addresses
        }
    }
}
