// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// A group of lists on the root: a heading that folds in place. A list stands in one group
/// or none (`EpisodeList.groupID`).
///
/// Sync (`Docs/SyncModel.md`, "Groups"): a group is two fields of the `prefs` record,
/// `group.<id>.name` (its name; `false` once removed) and `group.<id>.order` (where it stands
/// among the root's rows, in the numbering of the lists' `display_order`). A list's group is its
/// `list_group` field. The read rule: a list whose group is removed, or never came, stands in
/// none. Removing a group writes nothing to its lists.
public struct ListGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var order: Int

    public init(id: String, name: String, order: Int) {
        self.id = id
        self.name = name
        self.order = order
    }

    /// The prefs field of a group's name, and of its place.
    static func nameKey(_ id: String) -> String { "group.\(id).name" }
    static func orderKey(_ id: String) -> String { "group.\(id).order" }

    /// The group a list stands in: its stored group while that group is there, else none.
    public static func resolve(_ groupID: String?, in groups: [ListGroup]) -> String? {
        guard let groupID, !groupID.isEmpty, groups.contains(where: { $0.id == groupID }) else { return nil }
        return groupID
    }

    /// The groups in `prefs` (as `library_prefs` projects them: a removed group's name is no
    /// row), in their order, ties by name.
    static func read(_ prefs: [String: String]) -> [ListGroup] {
        var groups: [ListGroup] = []
        for (key, name) in prefs where key.hasPrefix("group.") && key.hasSuffix(".name") {
            let id = String(key.dropFirst("group.".count).dropLast(".name".count))
            guard !id.isEmpty, !name.isEmpty else { continue }
            groups.append(ListGroup(id: id, name: name, order: prefs[orderKey(id)].flatMap { Int($0) } ?? 0))
        }
        return groups.sorted { ($0.order, $0.name, $0.id) < ($1.order, $1.name, $1.id) }
    }
}

extension PodcastDatabase {
    /// Every group there is, in order.
    public func listGroups() throws -> [ListGroup] {
        try seedSyncPrefsIfNeeded()
        return ListGroup.read(try allLibraryPreferences())
    }

    /// A new group, named, at `order`: both fields in one write. Only where its id has never
    /// named a group here: one removed stays removed.
    @discardableResult
    func syncGroupCreate(id: String, name: String, order: Int) throws -> SyncStamp? {
        try seedSyncPrefsIfNeeded()
        guard try syncField(.prefs, ListGroup.nameKey(id)) == nil else { return nil }
        let stamp = try writeSyncFields([
            (SyncFieldRef(.prefs, ListGroup.nameKey(id)), .value(.string(name))),
            (SyncFieldRef(.prefs, ListGroup.orderKey(id)), .value(.string(String(order)))),
        ])
        try projectSyncPrefs()
        return stamp
    }

    /// A group renamed, only while it is there: a rename never brings back a group removed.
    @discardableResult
    func syncGroupRename(id: String, name: String) throws -> SyncStamp? {
        try seedSyncPrefsIfNeeded()
        guard let current = try syncField(.prefs, ListGroup.nameKey(id))?.value.stringValue, current != name else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(.prefs, ListGroup.nameKey(id)), .value(.string(name)))])
        try projectSyncPrefs()
        return stamp
    }

    /// A group removed (Ungroup): its lists stand where they are, in none. Nothing is written to
    /// them; the read rule leaves them out of it.
    @discardableResult
    func syncGroupRemove(id: String) throws -> SyncStamp? {
        try seedSyncPrefsIfNeeded()
        guard try syncField(.prefs, ListGroup.nameKey(id))?.value.stringValue != nil else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(.prefs, ListGroup.nameKey(id)), .value(.bool(false)))])
        try projectSyncPrefs()
        return stamp
    }

    /// A list put in a group (nil: none), through its record as any list setting is.
    @discardableResult
    func syncListSetGroup(syncID: String, group: String?) throws -> SyncStamp? {
        let record = SyncRecordKey.list(syncID: syncID)
        let value = SyncValue.string(group ?? "")
        let live = Set(try listGroups().map(\.id))
        let stored = try syncField(record, "list_group")?.value.stringValue
        // As the reader sees it: a group removed reads as none, and only a group there is offered.
        let reads = stored.flatMap { live.contains($0) ? $0 : nil }
        guard try syncListIsLive(syncID), reads != group, group.map(live.contains) ?? true else { return nil }
        let stamp = try writeSyncFields([(SyncFieldRef(record, SyncListField.live), .value(.bool(true))),
                                         (SyncFieldRef(record, "list_group"), .value(value))])
        try projectSyncLists([syncID])
        return stamp
    }

    // MARK: What the app calls

    /// Makes a group, named, standing at `order`; its id.
    public func createListGroup(name: String, order: Int) throws -> ListGroup {
        let id = UUID().uuidString.lowercased()
        try syncGroupCreate(id: id, name: name, order: order)
        return ListGroup(id: id, name: name, order: order)
    }

    public func renameListGroup(id: String, name: String) throws {
        try syncGroupRename(id: id, name: name)
    }

    /// Ungroup: the group goes, its lists stay where they are in no group.
    public func removeListGroup(id: String) throws {
        try syncGroupRemove(id: id)
    }

    /// Puts a list in a group, or in none. Not a change to what the list holds, so
    /// `updated_at` stays.
    /// `checkingGroup` false: a backup's, whose groups come after its lists.
    public func setListGroup(listID: Int64, groupID: String?, checkingGroup: Bool = true) throws {
        // Only a group that is there, and only where the list reads otherwise (a group removed
        // reads as none).
        let live = checkingGroup ? Set(try listGroups().map(\.id)) : Set(groupID.map { [$0] } ?? [])
        guard groupID.map(live.contains) ?? true else { return }
        let stored = try syncRows("SELECT list_group FROM episode_lists WHERE id = ?;", [.int(listID)]) {
            sqlite3_column_text($0, 0).map { String(cString: $0) }
        }.first ?? nil
        guard stored.flatMap({ live.contains($0) ? $0 : nil }) != groupID else { return }
        try withSyncListWrites(lists: [listID]) {
            try syncRun(
                "UPDATE episode_lists SET list_group = ? WHERE id = ? AND COALESCE(list_group, '') != ?;",
                [.text(groupID ?? ""), .int(listID), .text(groupID ?? "")]
            )
        }
    }

    /// The root's one order, written: each list's `display_order` and each group's place, from
    /// one numbering, and the lists' groups where a drag moved one in or out. One write a
    /// list and one for the groups.
    public func applyRootOrder(listOrders: [Int64: Int], groupOrders: [String: Int], listGroups: [Int64: String?] = [:]) throws {
        try inTransaction {
            if !listOrders.isEmpty || !listGroups.isEmpty {
                try withSyncListWrites(lists: Set(listOrders.keys).union(listGroups.keys)) {
                    for (id, order) in listOrders {
                        try syncRun("UPDATE episode_lists SET display_order = ? WHERE id = ? AND display_order != ?;",
                                    [.int(Int64(order)), .int(id), .int(Int64(order))])
                    }
                    for (id, group) in listGroups {
                        try syncRun("UPDATE episode_lists SET list_group = ? WHERE id = ? AND COALESCE(list_group, '') != ?;",
                                    [.text(group ?? ""), .int(id), .text(group ?? "")])
                    }
                }
            }
            let groups = Dictionary(uniqueKeysWithValues: try self.listGroups().map { ($0.id, $0) })
            var writes: [(SyncFieldRef, SyncWrite)] = []
            for (id, order) in groupOrders where groups[id] != nil && groups[id]?.order != order {
                writes.append((SyncFieldRef(.prefs, ListGroup.orderKey(id)), .value(.string(String(order)))))
            }
            if !writes.isEmpty {
                try writeSyncFields(writes)
                try projectSyncPrefs()
            }
        }
    }

    /// When each hand-made list was last added to, by list id: the latest stamp among its
    /// members that are in (`mem.<element>` `in` or `shown`), which is when that member was
    /// written so, here or on another device. A member seeded from a library older than its
    /// sync carries no time and is passed over.
    public func listsLastAdded() throws -> [Int64: Date] {
        let ids = Dictionary(
            try syncRows("SELECT sync_id, id FROM episode_lists WHERE sync_id IS NOT NULL;") {
                (string(from: $0, column: 0), sqlite3_column_int64($0, 1))
            },
            uniquingKeysWith: { a, _ in a }
        )
        // Before 2001: no device stamps a write so early; a seeded field is at (1, 0).
        let earliest: Int64 = 978_307_200 * 1_000_000
        var out: [Int64: Date] = [:]
        for (syncID, fields) in try allSyncListFields() {
            guard let id = ids[syncID] else { continue }
            var latest: Int64 = 0
            for (name, field) in fields where name.hasPrefix(SyncListField.member) {
                guard let value = field.value.stringValue, value == "in" || value == "shown" else { continue }
                latest = max(latest, field.stamp.hlc)
            }
            if latest >= earliest {
                out[id] = Date(timeIntervalSince1970: Double(latest / 1000) / 1000)
            }
        }
        return out
    }
}
