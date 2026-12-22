// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#if canImport(Speech)
@preconcurrency import AVFoundation
import Speech
#endif
import Foundation

/// A transcript made on the device, for an episode whose publisher gave none: the system's own
/// speech analysis (`SpeechTranscriber`) run over the episode's audio file. Nothing leaves the
/// device; the system downloads its language model once.
///
/// What it makes is an ordinary `EpisodeTranscript` (timed lines, no speakers: the system names
/// none), kept in `episode_transcripts` under a marker in `source_url` that says it was made
/// here (`sourceMarker(for:)`), so it is read, searched and shown as a publisher's is.
public enum TranscriptGeneration: Sendable {
    /// Whether this device can make a transcript itself.
    public static var isAvailable: Bool {
        #if canImport(Speech)
        SpeechTranscriber.isAvailable
        #else
        false
        #endif
    }

    // MARK: What a made transcript is kept under

    static let sourcePrefix = "generated:"

    /// The `source_url` a transcript made in `locale` is kept under.
    static func sourceMarker(for locale: Locale) -> String {
        sourcePrefix + locale.identifier
    }

    /// Whether a kept transcript's `source_url` says it was made on the device.
    static func isGenerated(sourceURL: String) -> Bool {
        sourceURL.hasPrefix(sourcePrefix)
    }

    #if canImport(Speech)
    // MARK: Language

    /// The locale to transcribe in: the device's own where the system can transcribe it (or the
    /// nearest it can), else nil.
    public static func supportedLocale() async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: .autoupdatingCurrent)
    }

    /// Whether the language's model is on the device already, so the first run needn't fetch it.
    public static func isModelInstalled(for locale: Locale) async -> Bool {
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        return await AssetInventory.status(forModules: [transcriber]) == .installed
    }

    // MARK: Making one

    /// One stretch of speech the system finished with.
    struct Phrase: Sendable, Equatable {
        var text: String
        var start: TimeInterval
        var end: TimeInterval
    }

    /// Transcribes the audio file, calling `onProgress` (0 to 1) as the analysis reaches further
    /// into it. Throws `CancellationError` when cancelled, `TranscriptGenerationError` when it
    /// can't be made.
    public static func generate(
        from file: URL,
        locale: Locale,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> EpisodeTranscript {
        guard isAvailable else { throw TranscriptGenerationError.unavailable }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        do {
            if await AssetInventory.status(forModules: [transcriber]) != .installed,
               let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw TranscriptGenerationError.languageUnavailable
        }

        let audio: AVAudioFile
        do {
            audio = try AVAudioFile(forReading: file)
        } catch {
            throw TranscriptGenerationError.unreadableAudio
        }
        let duration = max(Double(audio.length) / audio.processingFormat.sampleRate, 1)

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collector = Task { () throws -> [Phrase] in
            var phrases: [Phrase] = []
            for try await result in transcriber.results where result.isFinal {
                let phrase = Phrase(
                    text: String(result.text.characters),
                    start: result.range.start.seconds,
                    end: result.range.end.seconds
                )
                phrases.append(phrase)
                onProgress(min(max(phrase.end / duration, 0), 1))
            }
            return phrases
        }

        let phrases: [Phrase]
        do {
            phrases = try await withTaskCancellationHandler {
                if let last = try await analyzer.analyzeSequence(from: audio) {
                    try await analyzer.finalizeAndFinish(through: last)
                } else {
                    await analyzer.cancelAndFinishNow()
                }
                return try await collector.value
            } onCancel: {
                collector.cancel()
                Task { await analyzer.cancelAndFinishNow() }
            }
        } catch {
            collector.cancel()
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw TranscriptGenerationError.failed
        }

        let cues = cues(from: phrases)
        guard !cues.isEmpty else { throw TranscriptGenerationError.noSpeech }
        onProgress(1)
        return EpisodeTranscript(cues: cues, isTimed: true)
    }

    /// The phrases as transcript lines: trimmed, the empty ones dropped, in time order, numbered,
    /// and held to the same bounds as a publisher's file.
    static func cues(from phrases: [Phrase]) -> [TranscriptCue] {
        let lines = phrases
            .map { Phrase(text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), start: $0.start, end: $0.end) }
            .filter { !$0.text.isEmpty && $0.start.isFinite }
            .sorted { $0.start < $1.start }
            .map { TranscriptCue(id: 0, start: max($0.start, 0), end: $0.end.isFinite ? $0.end : nil, text: $0.text) }
        return TranscriptLoading.bounded(lines)
    }
    #endif
}

/// Why a transcript couldn't be made, in words for the reader.
public enum TranscriptGenerationError: ReaderFacingError, Sendable {
    case unavailable
    case languageUnavailable
    case unreadableAudio
    case downloadFailed
    case noSpeech
    case failed

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            String(localized: "This device can’t make a transcript itself.", bundle: .module)
        case .languageUnavailable:
            String(localized: "The language for this transcript couldn’t be downloaded.", bundle: .module)
        case .unreadableAudio:
            String(localized: "The episode’s audio couldn’t be read.", bundle: .module)
        case .downloadFailed:
            String(localized: "The episode couldn’t be downloaded.", bundle: .module)
        case .noSpeech:
            String(localized: "No speech was found in the episode.", bundle: .module)
        case .failed:
            String(localized: "The transcript couldn’t be made.", bundle: .module)
        }
    }
}
