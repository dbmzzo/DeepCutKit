// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

// What Apple's Foundation has and the open one doesn't, for the engine's own use where it
// is built without Apple's frameworks.

#if !canImport(Darwin)

/// The words of a `String(localized:)`, as written in the source: English, with what was
/// interpolated put in. There is no catalog to read here, so a count's plural forms are not
/// chosen: "1 episodes".
public struct SourceLocalizationValue: ExpressibleByStringInterpolation, Sendable {
    var text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: DefaultStringInterpolation) { text = String(stringInterpolation: stringInterpolation) }
}

extension String {
    /// The bundle is never looked at, so the tool runs with no resource bundle beside it.
    public init(localized value: SourceLocalizationValue, bundle: @autoclosure () -> Bundle? = nil, comment: StaticString? = nil) {
        self = value.text
    }
}

#endif

#if !canImport(os)

/// Apple's log, where there is none: said on standard error when `DEEPCUT_LOG` is set, and
/// otherwise nowhere, so a tool's own output stays its own.
public struct Logger: Sendable {
    private let category: String
    private static let isOn = ProcessInfo.processInfo.environment["DEEPCUT_LOG"].map { !$0.isEmpty } ?? false

    public init(subsystem: String, category: String) { self.category = category }

    private func write(_ level: String, _ message: LogMessage) {
        guard Self.isOn else { return }
        FileHandle.standardError.write(Data("[\(category)] \(level): \(message.text)\n".utf8))
    }

    public func log(_ message: LogMessage) { write("log", message) }
    public func debug(_ message: LogMessage) { write("debug", message) }
    public func info(_ message: LogMessage) { write("info", message) }
    public func notice(_ message: LogMessage) { write("notice", message) }
    public func warning(_ message: LogMessage) { write("warning", message) }
    public func error(_ message: LogMessage) { write("error", message) }
    public func fault(_ message: LogMessage) { write("fault", message) }
}

public enum LogPrivacy: Sendable {
    case `public`, `private`, auto, sensitive
    public enum Mask: Sendable { case hash, none }
    public static func `private`(mask: Mask) -> LogPrivacy { .private }
}

public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    var text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: StringInterpolation) { text = stringInterpolation.text }

    public struct StringInterpolation: StringInterpolationProtocol {
        var text = ""
        public init(literalCapacity: Int, interpolationCount: Int) {}
        public mutating func appendLiteral(_ literal: String) { text += literal }
        public mutating func appendInterpolation<Value>(_ value: Value, privacy: LogPrivacy = .public) {
            text += privacy == .public || privacy == .auto ? "\(value)" : "<private>"
        }
    }
}

/// A value behind a lock, as Apple's `OSAllocatedUnfairLock` holds one.
final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(initialState: State) { state = initialState }

    func withLock<Result>(_ body: (inout State) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}

#endif

#if !canImport(Darwin)

/// Words kept for later, as Apple's `LocalizedStringResource` keeps a catalog's key: here,
/// the words as written.
public struct LocalizedStringResource: ExpressibleByStringInterpolation, Sendable {
    public enum BundleDescription: Sendable {
        case main
        case atURL(URL)
    }

    var text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: DefaultStringInterpolation) { text = String(stringInterpolation: stringInterpolation) }
    public init(_ value: SourceLocalizationValue, bundle: BundleDescription = .main) { text = value.text }
}

extension String {
    @_disfavoredOverload
    public init(localized resource: LocalizedStringResource) {
        self = resource.text
    }
}

#endif

#if !canImport(Darwin)
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A task's own delegate, where the open Foundation takes one and never calls it: a session
/// made by `session(_:)` has this as its delegate, and it hands each call to the delegate a
/// task was given through `attach`.
final class TaskDelegateRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = TaskDelegateRouter()
    /// The plain session, as `URLSession.shared` is, with the router behind it.
    static let standard = session(.default)

    static func session(_ configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }

    private let lock = NSLock()
    private var delegates: [ObjectIdentifier: URLSessionDataDelegate] = [:]

    func attach(_ delegate: URLSessionDataDelegate, to task: URLSessionTask) {
        lock.lock()
        delegates[ObjectIdentifier(task)] = delegate
        lock.unlock()
    }

    private func delegate(of task: URLSessionTask) -> URLSessionDataDelegate? {
        lock.lock()
        defer { lock.unlock() }
        return delegates[ObjectIdentifier(task)]
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let delegate = delegate(of: task) else {
            // No task of the engine's goes unguarded.
            completionHandler(RedirectPolicy.allows(from: response.url, to: request.url) ? request : nil)
            return
        }
        // Every protocol method has a default here, so a delegate without one of its own is
        // answered as the session would answer it.
        delegate.urlSession(
            session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // A sign-in is the task's to answer (WebDAV's); with none of its own, the default,
        // which sends nothing it wasn't given.
        guard let delegate = delegate(of: task) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        delegate.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let delegate = delegate(of: dataTask) else {
            completionHandler(.allow)
            return
        }
        delegate.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        delegate(of: dataTask)?.urlSession(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let delegate = delegates.removeValue(forKey: ObjectIdentifier(task))
        lock.unlock()
        delegate?.urlSession(session, task: task, didCompleteWithError: error)
    }
}

#endif
