// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import Foundation

private struct ChapterMetadataBoundedCache<Key: Hashable, Value> {
    private var storage: [Key: Value] = [:]
    private var insertionOrder: [Key] = []
    let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    subscript(key: Key) -> Value? {
        get { storage[key] }
        set {
            if let newValue {
                if storage[key] == nil {
                    insertionOrder.append(key)
                }
                storage[key] = newValue
                while insertionOrder.count > limit {
                    let evict = insertionOrder.removeFirst()
                    storage.removeValue(forKey: evict)
                }
            } else if storage.removeValue(forKey: key) != nil,
                      let idx = insertionOrder.firstIndex(of: key) {
                insertionOrder.remove(at: idx)
            }
        }
    }
}

@MainActor
final class ChapterMetadataController {
    typealias ChaptersHandler = @MainActor ([EpisodeChapter]) -> Void

    private var loadTask: Task<Void, Never>?
    private var activeEpisodeID: Int64?
    private var chapterCacheByAudioURL = ChapterMetadataBoundedCache<String, [EpisodeChapter]>(limit: 32)

    deinit {
        loadTask?.cancel()
    }

    func loadChapters(
        for item: AVPlayerItem,
        audioURL: URL,
        audioURLCacheKey: String,
        episodeID: Int64,
        episodeDuration: TimeInterval?,
        feedChaptersURL: @escaping @Sendable () async -> URL? = { nil },
        onChapters: @escaping ChaptersHandler
    ) {
        loadTask?.cancel()
        activeEpisodeID = episodeID

        if let cachedChapters = chapterCacheByAudioURL[audioURLCacheKey] {
            onChapters(cachedChapters)
            return
        }

        loadTask = Task { [weak self] in
            var loadedChapters = await ChapterLoading.loadChapters(
                from: item.asset,
                sourceURL: audioURL,
                assetDuration: episodeDuration
            )
            // None in the audio: the feed may name a chapters file instead.
            if loadedChapters.isEmpty, !Task.isCancelled, let chaptersURL = await feedChaptersURL() {
                loadedChapters = await ChapterLoading.loadJSONChapters(from: chaptersURL, assetDuration: episodeDuration)
            }

            guard let self else {
                return
            }

            guard !Task.isCancelled else {
                return
            }

            guard self.activeEpisodeID == episodeID else {
                return
            }

            self.chapterCacheByAudioURL[audioURLCacheKey] = loadedChapters
            onChapters(loadedChapters)
        }
    }
}
#endif
