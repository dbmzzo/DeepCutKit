// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Manual Order: moving a list's hand-added episodes among themselves.
///
/// Their order is `position` in `episode_list_members`, a projection of each member's `ord.`
/// order key on the list's record. A move rewrites the places inside `withSyncListWrites`,
/// which turns the new order into order keys: only the members that have to change get a new
/// key (`SyncOrderKey.rekey`, which keeps the longest run still in order), written as one stamp
/// on the list's record, and the tables are projected back.
extension PodcastDatabase {
    /// A list's hand-added episodes in their order: by place, then row id, as the sync shape
    /// reads the table, so the two agree on a tie.
    func handAddedListOrder(listID: Int64) throws -> [(ref: ListMemberRef, position: Int64)] {
        try syncRows(
            """
            SELECT episode_id, position FROM episode_list_members
            WHERE list_id = ? AND disposition != 'excluded' ORDER BY position, episode_id;
            """,
            [.int(listID)],
            row: { (ref: ListMemberRef.library(sqlite3_column_int64($0, 0)), position: sqlite3_column_int64($0, 1)) }
        )
    }

    /// A list's hand-added episodes by row id, in their manual order.
    public func handAddedEpisodeIDs(listID: Int64) throws -> [Int64] {
        try handAddedListOrder(listID: listID).compactMap {
            if case .library(let id) = $0.ref { id } else { nil }
        }
    }

    /// A member named by feed and GUID as its row.
    private func rowRef(_ ref: ListMemberRef) throws -> ListMemberRef? {
        switch ref {
        case .library: return ref
        case .held(let feedKey, let guid):
            return try syncLibraryEpisodeID(element: Self.syncListElement(feedKey: feedKey, guid: guid)).map { .library($0) }
        }
    }

    /// Moves hand-added episodes of a list to before or after another of them. One that isn't
    /// the list's by hand, or a neighbour that isn't, moves nothing. Returns whether the order
    /// changed.
    @discardableResult
    func moveListMembers(
        listID: Int64, _ moving: [ListMemberRef], to original: ManualOrder.Placement<ListMemberRef>
    ) throws -> Bool {
        try withSyncListWrites(lists: [listID]) {
            try inTransaction {
                let current = try handAddedListOrder(listID: listID)
                let order = current.map(\.ref)
                let moving = try moving.compactMap { try rowRef($0) }
                guard let anchor = try rowRef(original.anchor) else { return false }
                let placement: ManualOrder.Placement<ListMemberRef>
                if case .before = original { placement = .before(anchor) } else { placement = .after(anchor) }
                let moved = ManualOrder.apply(moving, placement, to: order)
                guard moved != order else { return false }
                // The moved members take the new keys, not their neighbours: swapped with the
                // one beside it, the longest run in order could as well keep the moved one.
                for case .library(let episodeID) in moving {
                    if let element = try syncListElement(episodeID: episodeID) { syncListMovedElements.insert(element) }
                }
                let positions = Dictionary(current.map { ($0.ref, $0.position) }, uniquingKeysWith: { a, _ in a })
                // Every member at its rank, written only where that changes. The next added
                // still goes last: it takes the highest place plus one.
                for (index, ref) in moved.enumerated() where positions[ref] != Int64(index) {
                    guard case .library(let episodeID) = ref else { continue }
                    try syncRun(
                        "UPDATE episode_list_members SET position = ? WHERE list_id = ? AND episode_id = ?;",
                        [.int(Int64(index)), .int(listID), .int(episodeID)]
                    )
                }
                try syncRun("UPDATE episode_lists SET updated_at = ? WHERE id = ?;",
                            [.double(Date().timeIntervalSince1970), .int(listID)])
                return true
            }
        }
    }

    /// Puts episodes just put back into a list where they stood in `orderBefore`: each after
    /// the nearest episode before it there that the list holds now, or first where there is
    /// none. Taken in the old order, so ones put back together keep theirs.
    func restoreListPlaces(listID: Int64, of putBack: Set<Int64>, orderBefore: [Int64]) throws {
        for (index, episodeID) in orderBefore.enumerated() where putBack.contains(episodeID) {
            let current = try handAddedEpisodeIDs(listID: listID)
            let present = Set(current)
            guard present.contains(episodeID) else { continue }
            if let before = orderBefore[..<index].reversed().first(where: { present.contains($0) }) {
                try moveListMembers(listID: listID, [.library(episodeID)], to: .after(.library(before)))
            } else if let first = current.first(where: { $0 != episodeID }) {
                try moveListMembers(listID: listID, [.library(episodeID)], to: .before(.library(first)))
            }
        }
    }
}
