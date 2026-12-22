// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if os(macOS)
import Foundation
import XCTest
@testable import DeepCutKit

/// What the capped fetch asks for and refuses, against a server on 127.0.0.1.
final class CappedFetchCompressionTests: XCTestCase {
    override func tearDown() {
        PrivateAddress.Resolver.shared.answer(with: nil)
        CappedFetch.CompressedHosts.forgetAll()
        super.tearDown()
    }

    func testAFetchAsksForItsBodyUncompressed() async throws {
        let asked = Box<String?>(nil)
        let server = try LocalHTTPServer { _, _, headers, _ in
            asked.value = headers.first { $0.key.caseInsensitiveCompare("Accept-Encoding") == .orderedSame }?.value
            return (200, [:], Data("WEBVTT".utf8))
        }
        for kind in [CappedFetch.Kind.linked, .standard] {
            asked.value = nil
            _ = try await CappedFetch.data(for: URLRequest(url: URL(string: server.address + "/x.vtt")!), limit: 1024, kind: kind)
            XCTAssertEqual(asked.value, "identity", "\(kind)")
        }
    }

    /// A server that sends a gzip bomb though asked for plain bytes: URLSession inflates it a
    /// network read at a time, so the fetch is cancelled at the first piece past the cap, before
    /// the rest of the gigabyte is unpacked.
    func testABodyCompressedAnywayIsStoppedBeforeItUnpacks() async throws {
        let bomb = autoreleasepool { GzipFixture.gzip(zeroes: 1 << 30) }
        let server = try LocalHTTPServer { _, _, _, _ in
            (200, ["Content-Encoding": "gzip", "Content-Type": "application/xml"], bomb)
        }
        let before = MemoryFootprint.megabytes()
        let peak = MemoryFootprint.Peak()
        defer { peak.stop() }
        do {
            _ = try await CappedFetch.data(
                for: URLRequest(url: URL(string: server.address + "/feed.xml")!), limit: 64 * 1024 * 1024
            )
            XCTFail("A gigabyte was handed back")
        } catch is CappedFetch.Compressed {}
        try await Task.sleep(for: .seconds(1))
        let grew = peak.stop() - before
        print("Gzip bomb: footprint grew \(grew) MB")
        XCTAssertLessThan(grew, 200)
    }

    /// Bombs one after another, as a page of covers or a podroll's feeds would fetch them: each
    /// is refused as compressed, and once the first has answered the host isn't asked again, so
    /// the run costs no more than the fetches under way when it did.
    func testARunOfCompressedBodiesCostsNoMoreThanThoseUnderWay() async throws {
        let bomb = autoreleasepool { GzipFixture.gzip(zeroes: 1 << 30) }
        let asked = Box(0)
        let server = try LocalHTTPServer { _, _, _, _ in
            asked.mutate { $0 += 1 }
            return (200, ["Content-Encoding": "gzip", "Content-Type": "application/xml"], bomb)
        }
        let before = MemoryFootprint.megabytes()
        let peak = MemoryFootprint.Peak()
        defer { peak.stop() }
        var refused = 0
        await withTaskGroup(of: Bool.self) { group in
            // Four at a time, as feeds are fetched.
            var next = 0
            func add() {
                guard next < 20 else { return }
                let url = URL(string: server.address + "/feed.xml?n=\(next)")!
                next += 1
                group.addTask {
                    do {
                        _ = try await CappedFetch.data(for: URLRequest(url: url), limit: CappedFetch.artworkLimit)
                        return false
                    } catch { return error is CappedFetch.Compressed }
                }
            }
            for _ in 0 ..< 4 { add() }
            for await wasRefused in group {
                if wasRefused { refused += 1 }
                add()
            }
        }
        try await Task.sleep(for: .seconds(1))
        let grew = peak.stop() - before
        print("Twenty gzip bombs: footprint grew \(grew) MB, \(asked.value) asked for")
        XCTAssertEqual(refused, 20, "each is refused as compressed")
        XCTAssertLessThanOrEqual(asked.value, 4, "the host is left alone once one has answered")
        XCTAssertLessThan(grew, 200)
    }

    /// A host that answered compressed is asked again once its rest is over, and another host
    /// (or port) is never held for it.
    func testAHostThatAnsweredCompressedIsLeftAloneOnlyForAWhile() {
        let url = URL(string: "http://Cdn.Example.com/a.xml")!
        let now = Date()
        CappedFetch.CompressedHosts.note(url, now: now)
        XCTAssertTrue(CappedFetch.CompressedHosts.isResting(URL(string: "http://cdn.example.com/b.jpg"), now: now.addingTimeInterval(5)))
        XCTAssertFalse(CappedFetch.CompressedHosts.isResting(URL(string: "http://cdn.example.com:8080/b.jpg"), now: now))
        XCTAssertFalse(CappedFetch.CompressedHosts.isResting(URL(string: "http://other.example.com/b.jpg"), now: now))
        XCTAssertFalse(CappedFetch.CompressedHosts.isResting(url, now: now.addingTimeInterval(CappedFetch.CompressedHosts.rest + 1)))
    }

    /// A reply with no body may name an encoding: an unchanged feed's 304 is still taken.
    func testAnUnchangedReplyNamingAnEncodingIsTaken() async throws {
        let server = try LocalHTTPServer { _, _, _, _ in (304, ["Content-Encoding": "gzip"], Data()) }
        let (_, response) = try await CappedFetch.data(for: URLRequest(url: URL(string: server.address + "/feed.xml")!), limit: 1024)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 304)
    }

    /// A cover as large as a real feed's (27 MB, a PNG) is fetched whole.
    func testACoverOfTensOfMegabytesIsFetched() async throws {
        let cover = Data(count: 27_000_974)
        let server = try LocalHTTPServer { _, _, _, _ in (200, ["Content-Type": "image/png"], cover) }
        let (data, _) = try await CappedFetch.data(
            for: URLRequest(url: URL(string: server.address + "/cover.png")!),
            limit: CappedFetch.artworkLimit, kind: .linked
        )
        XCTAssertEqual(data.count, cover.count)
    }

    func testALinkByAPublicNameLeadingIntoTheLocalNetworkIsNotFetched() async throws {
        PrivateAddress.Resolver.shared.answer { $0 == "router.test" ? ["192.168.1.1"] : ["93.184.216.34"] }
        do {
            _ = try await CappedFetch.data(
                for: URLRequest(url: URL(string: "http://router.test/chapters.json")!), limit: 1024, kind: .linked
            )
            XCTFail("Fetched")
        } catch is CappedFetch.PrivateHost {}
    }

    func testARedirectByAPublicNameIntoTheLocalNetworkIsRefused() async throws {
        PrivateAddress.Resolver.shared.answer { $0 == "nas.test" ? ["10.0.0.2"] : [] }
        let server = try LocalHTTPServer { _, _, _, _ in (302, ["Location": "http://nas.test/secret.vtt"], Data()) }
        do {
            _ = try await CappedFetch.data(
                for: URLRequest(url: URL(string: server.address + "/x.vtt")!), limit: 1024, kind: .linked
            )
            XCTFail("Followed")
        } catch is CappedFetch.PrivateHost {}
    }

    func testANameIsJudgedByWhereItLeads() async {
        PrivateAddress.Resolver.shared.answer { host in
            ["rebind.test": ["127.0.0.1"], "v6.test": ["93.184.216.34", "fd00::1"], "cdn.test": ["93.184.216.34"]][host] ?? []
        }
        let leadsIn = await PrivateAddress.resolvesPrivately(host: "rebind.test")
        let eitherFamily = await PrivateAddress.resolvesPrivately(host: "v6.test")
        let publicName = await PrivateAddress.resolvesPrivately(host: "cdn.test")
        let unresolved = await PrivateAddress.resolvesPrivately(host: "nothing.test")
        // A name private as written was judged where the link was read.
        let written = await PrivateAddress.resolvesPrivately(host: "192.168.1.1")
        XCTAssertTrue(leadsIn)
        XCTAssertTrue(eitherFamily)
        XCTAssertFalse(publicName)
        XCTAssertFalse(unresolved)
        XCTAssertFalse(written)
    }
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func mutate(_ change: (inout Value) -> Void) {
        lock.withLock { change(&stored) }
    }
}

enum MemoryFootprint {
    static func megabytes() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : 0
    }

    /// The largest footprint seen, sampled every few milliseconds until stopped.
    final class Peak: @unchecked Sendable {
        private let highest = Box(0)
        private let running = Box(true)

        init() {
            Thread.detachNewThread { [highest, running] in
                while running.value {
                    highest.value = max(highest.value, MemoryFootprint.megabytes())
                    usleep(2_000)
                }
            }
        }

        @discardableResult
        func stop() -> Int {
            running.value = false
            return max(highest.value, MemoryFootprint.megabytes())
        }
    }
}

enum GzipFixture {
    /// `count` zero bytes gzipped as a server would send them, but for the trailer's checksum,
    /// which is left zero: nothing here reads that far.
    static func gzip(zeroes count: Int) -> Data {
        let deflated = try! (Data(count: count) as NSData).compressed(using: .zlib) as Data
        var out = Data([0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0, 0, 0xFF])
        out.append(deflated)
        out.append(contentsOf: [0, 0, 0, 0])
        var size = UInt32(truncatingIfNeeded: count).littleEndian
        withUnsafeBytes(of: &size) { out.append(contentsOf: $0) }
        return out
    }
}
#endif
