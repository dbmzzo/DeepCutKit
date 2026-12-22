// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// The player and what serves it are Apple's frameworks: not built elsewhere.
#if canImport(AVFoundation)
import Foundation

/// A sleep timer's time: so much listening, counted only while playing. Paused, the time
/// left stands still; playing, it runs to an end time.
struct SleepCountdown: Equatable, Sendable {
    /// The length the timer was set for.
    let total: TimeInterval
    /// The time left when it last started or stopped counting.
    private var left: TimeInterval
    /// Since when it has been counting; nil while it stands still.
    private var countingSince: Date?

    init(total: TimeInterval, left: TimeInterval? = nil) {
        self.total = total
        self.left = max(0, left ?? total)
    }

    var isCounting: Bool { countingSince != nil }

    func remaining(at now: Date) -> TimeInterval {
        guard let countingSince else { return left }
        return max(0, left - now.timeIntervalSince(countingSince))
    }

    /// When it runs out, while it is counting.
    var endDate: Date? { countingSince?.addingTimeInterval(left) }

    mutating func setPlaying(_ playing: Bool, at now: Date) {
        guard playing != isCounting else { return }
        left = remaining(at: now)
        countingSince = playing ? now : nil
    }
}

@MainActor
final class SleepTimerController {
    typealias StateHandler = @MainActor (_ remaining: TimeInterval?, _ total: TimeInterval?) -> Void
    typealias ElapsedHandler = @MainActor () -> Void

    private var task: Task<Void, Never>?

    deinit {
        task?.cancel()
    }

    /// `total` is the length the timer was set for, which a timer put back after a relaunch
    /// keeps, so its ring shows the time already gone.
    func start(
        until endDate: Date,
        total seconds: TimeInterval,
        onStateChange: @escaping StateHandler,
        onElapsed: @escaping ElapsedHandler
    ) {
        task?.cancel()

        onStateChange(max(0, endDate.timeIntervalSinceNow), seconds)

        task = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                let remaining = endDate.timeIntervalSinceNow
                onStateChange(max(0, remaining), seconds)

                if remaining <= 0 {
                    break
                }

                try? await Task.sleep(for: .seconds(1))
            }

            guard !Task.isCancelled else {
                return
            }

            task = nil
            onStateChange(nil, nil)
            onElapsed()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
#endif
