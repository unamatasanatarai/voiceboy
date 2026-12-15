import Foundation

/// Transcribes one prepared slice of audio (injected so the live / final pipelines can be tested without a model).
typealias SliceTranscriber = (AudioData) throws -> TranscriptionResult

/// Pure decisions of the dictation pipeline: when to transcribe, what to paste, how to join and trim.
enum DictationRules {
    static let sampleRate = 16000
    static let silenceMarker = "[Silence / No speech detected]"

    /// Whether stopRecording may paste the live text directly instead of running a final pass.
    /// ASR4ALL streams always need finish(): the engine holds up to one window of unprocessed audio
    /// (plus the PCEC end-of-utterance flush) that is never reflected in the live preview.
    static func shouldPasteLivePreviewOnStop(
        enableFinalizing: Bool,
        usingIncrementalAsr4allStream: Bool,
        totalSamples: Int,
        lastTranscribedSampleCount: Int,
        liveText: String
    ) -> Bool {
        guard !enableFinalizing, !usingIncrementalAsr4allStream else { return false }
        let liveCoversAllAudio = totalSamples - lastTranscribedSampleCount < 16000 / 10
        return liveCoversAllAudio && !liveText.isEmpty && liveText != "[Silence / No speech detected]"
    }

    /// Errors that will recur on every live tick (model missing, integrity/load failure) and should stop
    /// further live steps for the session instead of being retried every 0.7 s.
    static func isFatalLiveStreamError(_ error: Error) -> Bool {
        if case TranscriberError.transcriptionCancelled = error { return false }
        return true
    }

    // MARK: - Pure helpers

    /// Live cycles only run once at least 0.5 s of new audio is available.
    static func hasEnoughNewAudio(_ sampleCount: Int) -> Bool {
        Double(sampleCount) / Double(sampleRate) >= 0.5
    }

    /// Joins the committed (stabilised) prefix with the text of the active window.
    static func joinTranscript(prefix: String, active: String) -> String {
        if prefix.isEmpty { return active }
        if active.isEmpty { return prefix }
        return "\(prefix) \(active)"
    }

    /// Whether a final transcript holds real speech worth pasting.
    static func isPasteableTranscript(_ text: String) -> Bool {
        !text.isEmpty && text != silenceMarker
    }

    /// Wraps a slice in AudioData with leading/trailing silence stripped (falling back to the raw slice when all of it is silence).
    static func trimmedAudio(_ slice: [Float]) -> AudioData {
        let dur = Double(slice.count) / Double(sampleRate)
        let (trimmed, trimmedDur) = AudioLoader.stripLeadingAndTrailingSilence(samples: slice, sampleRate: sampleRate)
        return AudioData(
            samples: trimmed.isEmpty ? slice : trimmed,
            originalDurationSec: dur,
            trimmedDurationSec: trimmed.isEmpty ? dur : trimmedDur,
            sampleRate: sampleRate
        )
    }

    /// Samples from `offset` to the end (empty once the offset reaches the end).
    static func sampleTail(_ samples: [Float], from offset: Int) -> [Float] {
        guard offset < samples.count else { return [] }
        return Array(samples[offset..<samples.count])
    }

    /// Audio the Whisper final pass still has to transcribe, and the committed prefix to prepend to its text.
    static func finalTranscriptionWindow(samples: [Float], committedOffset: Int, committedPrefix: String) -> (samples: [Float], prefix: String) {
        guard committedOffset > 0, !committedPrefix.isEmpty, committedOffset < samples.count else { return (samples, "") }
        return (Array(samples[committedOffset..<samples.count]), committedPrefix)
    }

    /// Transcribes a prefix slice verbatim; nil when transcription fails or yields no words.
    static func transcribePrefix(_ slice: [Float], with transcribe: SliceTranscriber) -> String? {
        let dur = Double(slice.count) / Double(sampleRate)
        let audio = AudioData(samples: slice, originalDurationSec: dur, trimmedDurationSec: dur, sampleRate: sampleRate)
        guard let result = try? transcribe(audio) else { return nil }
        let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func finalPassErrorMessage(_ error: Error) -> String {
        if case TranscriberError.transcriptionCancelled = error { return "Transcription cancelled" }
        return "Transcription failed: \(error.localizedDescription)"
    }
}
