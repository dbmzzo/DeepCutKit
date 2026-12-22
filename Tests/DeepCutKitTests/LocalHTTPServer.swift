// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if os(macOS)
import Foundation
import Network

/// An HTTP/1.1 server on 127.0.0.1, one request a connection, answering each with a closure:
/// for a program a test runs (the `deepcut` tool), which a `URLProtocol` can't reach.
final class LocalHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (_ method: String, _ path: String, _ headers: [String: String], _ body: Data)
        -> (status: Int, headers: [String: String], body: Data)

    /// A body sent a few bytes at a time: so many, then a wait.
    typealias Trickle = @Sendable (_ path: String) -> (bytes: Int, every: TimeInterval)?

    private let listener: NWListener
    private let handler: Handler
    private let trickle: Trickle?
    private let queue = DispatchQueue(label: "LocalHTTPServer")
    /// The port it listens on, once it is listening.
    private(set) var port: UInt16 = 0

    init(trickle: Trickle? = nil, handler: @escaping Handler) throws {
        self.trickle = trickle
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        self.handler = handler
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    deinit {
        listener.cancel()
    }

    var address: String { "http://127.0.0.1:\(port)" }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, into: Data())
    }

    private func read(_ connection: NWConnection, into buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.request(in: buffer) {
                let answer = self.handler(request.method, request.path, request.headers, request.body)
                var head = "HTTP/1.1 \(answer.status) Answer\r\nContent-Length: \(answer.body.count)\r\nConnection: close\r\n"
                for (name, value) in answer.headers { head += "\(name): \(value)\r\n" }
                var reply = Data((head + "\r\n").utf8)
                if let pace = self.trickle?(request.path) {
                    connection.send(content: reply, completion: .contentProcessed { _ in })
                    self.drip(answer.body, pace: pace, on: connection)
                    return
                }
                reply.append(answer.body)
                connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.read(connection, into: buffer)
            }
        }
    }

    /// Sends a body a few bytes at a time until it is all sent or the other end goes.
    private func drip(_ body: Data, pace: (bytes: Int, every: TimeInterval), on connection: NWConnection) {
        guard !body.isEmpty else {
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        connection.send(content: body.prefix(pace.bytes), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, connection.state == .ready else {
                connection.cancel()
                return
            }
            self.queue.asyncAfter(deadline: .now() + pace.every) {
                self.drip(Data(body.dropFirst(pace.bytes)), pace: pace, on: connection)
            }
        })
    }

    /// A whole request in what has come, or nil while more is to come.
    private static func request(in buffer: Data) -> (method: String, path: String, headers: [String: String], body: Data)? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }.flatMap { Int($0.value) } ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        let path = String(first[1]).removingPercentEncoding ?? String(first[1])
        return (String(first[0]), path, headers, Data(body.prefix(length)))
    }
}
#endif
