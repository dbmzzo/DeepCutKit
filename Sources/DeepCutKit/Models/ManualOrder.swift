// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One of a list's hand-added episodes: by its row id, or, for one in hand that still carries
/// the id it was drawn from a feed with, by its feed's key and GUID.
public enum ListMemberRef: Hashable, Sendable {
    case library(Int64)
    case held(feedKey: String, guid: String)

    /// The member an episode on a list's page is; nil for one that is neither.
    public init?(_ episode: PodcastEpisode) {
        if !episode.isPreview {
            self = .library(episode.id)
        } else if let feedURL = episode.previewFeedURL {
            self = .held(feedKey: FeedIdentity.key(for: feedURL), guid: episode.guid)
        } else {
            return nil
        }
    }
}

/// A list's own order for its hand-added episodes (the As Added sort, called Manual Order):
/// where a move puts what it moves. Moves name a neighbour rather than an index, so one made
/// from a page that shows only some of the members (a page not all loaded, a member the list's
/// settings leave out) lands right in the whole sequence and leaves the rest in their order.
public enum ManualOrder {
    public enum Placement<ID: Hashable & Sendable>: Hashable, Sendable {
        case before(ID)
        case after(ID)

        public var anchor: ID {
            switch self {
            case .before(let id), .after(let id): id
            }
        }
    }

    public enum Step: Sendable {
        case up
        case down
    }

    /// A drag as a List reports it (`onMove`): the rows moved, by their offsets in `rows`, and
    /// where they are dropped. Only `movable` rows move, and a drop past the last of them, among
    /// the rows that aren't, lands at the end of the movable run. Nil where nothing would move.
    public static func move<ID: Hashable & Sendable>(
        offsets: IndexSet, to destination: Int, in rows: [ID], movable: Set<ID>
    ) -> (moving: [ID], placement: Placement<ID>)? {
        let moving = offsets.filter { rows.indices.contains($0) }.map { rows[$0] }.filter { movable.contains($0) }
        guard !moving.isEmpty else { return nil }
        let moved = Set(moving)
        let staying = rows.filter { movable.contains($0) && !moved.contains($0) }
        guard let first = staying.first else { return nil }
        let above = rows.prefix(max(0, min(destination, rows.count))).last { movable.contains($0) && !moved.contains($0) }
        return (moving, above.map { .after($0) } ?? .before(first))
    }

    /// Move Up or Move Down: past the movable row before or after this one. Nil at either end
    /// of the run, or for a row that doesn't move.
    public static func step<ID: Hashable & Sendable>(
        _ id: ID, _ step: Step, in rows: [ID], movable: Set<ID>
    ) -> Placement<ID>? {
        guard movable.contains(id) else { return nil }
        let run = rows.filter { movable.contains($0) }
        guard let index = run.firstIndex(of: id) else { return nil }
        switch step {
        case .up: return index > 0 ? .before(run[index - 1]) : nil
        case .down: return index + 1 < run.count ? .after(run[index + 1]) : nil
        }
    }

    /// `order` with `moving` taken out and put back together by `placement`. Unchanged where
    /// the neighbour isn't in `order` or is itself among those moved.
    public static func apply<ID: Hashable & Sendable>(_ moving: [ID], _ placement: Placement<ID>, to order: [ID]) -> [ID] {
        let present = Set(order)
        var seen = Set<ID>()
        let moving = moving.filter { present.contains($0) && seen.insert($0).inserted }
        guard !moving.isEmpty, !seen.contains(placement.anchor) else { return order }
        var rest = order.filter { !seen.contains($0) }
        guard let index = rest.firstIndex(of: placement.anchor) else { return order }
        switch placement {
        case .before: rest.insert(contentsOf: moving, at: index)
        case .after: rest.insert(contentsOf: moving, at: index + 1)
        }
        return rest
    }
}
