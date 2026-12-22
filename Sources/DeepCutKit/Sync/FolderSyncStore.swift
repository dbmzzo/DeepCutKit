// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// A `SyncStore` that is a folder: one small file a record, so a folder kept in step by
/// anything (a shared drive, a file-sync service, `rsync`) carries a library between
/// machines. Each file is a record's body (`SyncBody`), the join of everything sent to it;
/// a save reads it, joins, and writes it back by atomic replace. Every file is read on each
/// fetch, so this suits a tool and a modest library, not a phone's hundred thousand records.
///
/// `deepcut.json` beside the records says the format; a build that doesn't know it is told it
/// needs an update and writes nothing. The files are plain JSON and not encrypted: whoever
/// can read the folder can read what was listened to.
public struct FolderSyncStore: SyncStore {
    public let folder: URL
    /// Fixed storage names, not a version of anything the reader sees: the format number in
    /// `deepcut.json` (a build that finds a higher one is told it needs an update) and the
    /// folder of records. Changing either means a new copy in every folder.
    static let format = 3
    static let recordsFolderName = "records4"

    public init(folder: URL) {
        self.folder = folder
    }

    private var recordsFolder: URL {
        folder.appending(path: Self.recordsFolderName, directoryHint: .isDirectory)
    }

    private var metaFile: URL { folder.appending(path: "deepcut.json") }

    private struct Meta: Codable {
        var format: Int
    }

    private func file(for record: SyncRecordKey) -> URL {
        recordsFolder.appending(path: record.wireName + ".json")
    }

    /// Refuses a folder a later build wrote; marks one this build is the first to write.
    private func checkFormat(writing: Bool) throws {
        if let data = try? Data(contentsOf: metaFile) {
            guard let meta = try? JSONDecoder().decode(Meta.self, from: data) else { return }
            if meta.format > Self.format { throw SyncStoreError.needsUpdate }
            if meta.format == Self.format || !writing { return }
        } else if !writing {
            return
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(Meta(format: Self.format)).write(to: metaFile, options: .atomic)
    }

    /// The group is the whole folder: a fetch either reads every file (and says so) or hands
    /// over only the changed ones.
    public func group(of record: SyncRecordKey) -> String { "" }

    public func changes(since cursor: Data?) async throws -> SyncStoreFetch {
        try checkFormat(writing: false)
        // The cursor is a digest of each file's contents as last seen.
        let seen = cursor.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        var now: [String: String] = [:]
        var read: [String: SyncBody] = [:]
        var unreadable = 0
        let files = (try? FileManager.default.contentsOfDirectory(at: recordsFolder, includingPropertiesForKeys: nil)) ?? []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            now[url.lastPathComponent] = digest
            // A file that won't read (damaged, or a later format) hands nothing over; this
            // device's record of it goes up again, as for one missing.
            do {
                read[url.lastPathComponent] = try SyncBody.decode(data).refusingFarFuture(nowMs: SyncStamp.systemNowMs())
            } catch SyncBody.DecodingError.newerFormat {
                throw SyncStoreError.needsUpdate
            } catch {
                unreadable += 1
            }
        }
        let next = try JSONEncoder().encode(now)
        // Never read before, or a file gone or changed into one that won't read: everything,
        // read whole, so what the folder lost goes up again.
        let lost = seen.map { seen in
            seen.keys.contains { now[$0] == nil } || now.contains { name, digest in seen[name] != digest && read[name] == nil }
        } ?? true
        if lost {
            return SyncStoreFetch(bodies: read.keys.sorted().compactMap { read[$0] }, wholeGroups: [""], cursor: next,
                                  unreadableFiles: unreadable)
        }
        let changed = now.keys.sorted().filter { seen?[$0] != now[$0] }.compactMap { read[$0] }
        return SyncStoreFetch(bodies: changed, cursor: next, unreadableFiles: unreadable)
    }

    public func merge(_ bodies: [SyncBody]) async throws -> [SyncBody] {
        try checkFormat(writing: true)
        try FileManager.default.createDirectory(at: recordsFolder, withIntermediateDirectories: true)
        var answers: [SyncBody] = []
        for body in bodies {
            let url = file(for: body.record)
            var joined = body.refusingFarFuture(nowMs: SyncStamp.systemNowMs())
            // A file there that can't be read (locked, or not downloaded yet) fails the save: it
            // isn't absent, and writing over it would replace what other devices put in it. A
            // file that reads but is damaged is written afresh.
            let data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
            if let data {
                do {
                    let held = try SyncBody.decode(data).refusingFarFuture(nowMs: SyncStamp.systemNowMs())
                    if held.record == body.record {
                        joined = held.joined(with: body)
                        if joined == held {
                            answers.append(held)
                            continue
                        }
                    }
                } catch SyncBody.DecodingError.newerFormat {
                    // A later build's record isn't a damaged file: writing over it would lose its fields.
                    throw SyncStoreError.needsUpdate
                } catch {}
            }
            try joined.encoded().write(to: url, options: .atomic)
            answers.append(joined)
        }
        return answers
    }

    public func deleteEverything() async throws {
        if FileManager.default.fileExists(atPath: recordsFolder.path) {
            try FileManager.default.removeItem(at: recordsFolder)
        }
        try? FileManager.default.removeItem(at: metaFile)
    }
}
