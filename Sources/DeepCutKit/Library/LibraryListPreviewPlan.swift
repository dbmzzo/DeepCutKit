// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Load-shape rules for a list's preview. Kept separate from the store so they're testable
/// without a database.
public enum LibraryListPreviewPlan: Sendable {
    /// How many episodes a preview shows where nothing says otherwise: what a list left open
    /// under the old expanders is carried over to.
    public static let episodeLimit = 3

    /// What Preview Size offers: the list's first one, three, five or ten episodes under its
    /// name while it is open. Ten is the ceiling, so the root stays an overview; the list's own
    /// page is a tap away. None is not a choice: shutting the list is.
    public static let amountChoices = [1, 3, 5, 10]

    /// The most rows a list can show, which is how many a preview as rows reads, whatever its
    /// amount: a smaller amount shows fewer of them, so changing it reads nothing and the rows
    /// it puts away fold up rather than being taken out.
    public static var mostShown: Int { amountChoices.last ?? episodeLimit }

    /// How many episodes a list shows while open. A stored 0 (None, from before the chevron, or
    /// a starting list that begins shut) opens to three.
    public static func shownAmount(_ stored: Int) -> Int {
        let amount = amount(stored)
        return amount > 0 ? amount : episodeLimit
    }

    /// A stored amount as one of the choices: the largest that isn't over it. A number from
    /// another build, or a damaged one, never asks for more rows than the library offers.
    public static func amount(_ stored: Int) -> Int {
        amountChoices.last { $0 <= stored } ?? 0
    }

    /// SQL `LIMIT` for a plain query list, or `nil` when the repository has to rank/shuffle the
    /// whole result set before the first N rows mean anything (same rule the full list uses:
    /// list-baked search text is fuzzy-ranked in Swift, random sort needs the complete set).
    ///
    /// Asks for one row past the limit by default, so the caller can tell "exactly full" from
    /// "there's more".
    public static func sqlLimit(
        searchText: String,
        sortOption: EpisodeSortOption,
        rows: Int = episodeLimit + 1
    ) -> Int? {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }
        if sortOption == .random {
            return nil
        }
        return rows
    }

    /// Trims a loaded result down to the preview's window, reporting whether anything was left over.
    public static func trim(
        _ episodes: [PodcastEpisode],
        limit: Int = episodeLimit
    ) -> (episodes: [PodcastEpisode], hasMore: Bool) {
        (Array(episodes.prefix(limit)), episodes.count > limit)
    }
}
