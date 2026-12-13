import Foundation

/// Pure, engine-independent decisions and conversions used by AudioTranscriber (unit-tested in isolation).
public enum TranscriberLogic {
    /// Physical core count on macOS (Intel & Apple Silicon), preventing hyperthreading contention
    public static var physicalCoreCount: Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0 && count > 0 {
            return Int(count)
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    /// Whisper encoder window for a clip of 16 kHz samples (Issue 6).
    /// Up to 30 s: a dynamic audio context shrinks the encoder window to the clip (rounded up plus a
    /// 32-frame margin, since truncating to exactly dur*50 drops the final frames and clips the last word),
    /// decoded as a single segment. Over 30 s: full context (0) and multi-segment decoding, so whisper.cpp
    /// slides over the whole clip and trailing audio is not truncated.
    public static func whisperWindow(sampleCount: Int, useDynamicContext: Bool) -> (audioContext: Int32, singleSegment: Bool) {
        let dur = Double(sampleCount) / 16000.0
        let isLongAudio = dur > 30.0
        guard useDynamicContext && !isLongAudio else {
            return (0, !isLongAudio)
        }
        return (Int32(min(1500, max(64, Int((dur * 50.0).rounded(.up)) + 32))), true)
    }

    /// Returns `value`, or throws `error` when it is nil.
    static func _require<T>(_ value: T?, orThrow error: Error) throws -> T {
        guard let value = value else { throw error }
        return value
    }

    /// Throws `error` when `condition` holds.
    static func _throwIf(_ condition: Bool, _ error: Error) throws {
        if condition {
            throw error
        }
    }

    /// A model context must be (re)loaded unless one is loaded for exactly `requestedPath`.
    static func needsModelLoad(hasContext: Bool, currentPath: String?, requestedPath: String) -> Bool {
        return !hasContext || currentPath != requestedPath
    }

    /// The incremental stream is rebuilt on request, when none exists, or when it belongs to another model.
    static func shouldRestartStream(restart: Bool, hasStream: Bool, activePath: String?, requestedPath: String) -> Bool {
        return restart || !hasStream || activePath != requestedPath
    }

    /// Converts a failed integrity check into `contextInitializationFailed`.
    static func requireIntegrity(_ integrity: (isValid: Bool, error: String?), fallback: String) throws {
        guard integrity.isValid else {
            throw TranscriberError.contextInitializationFailed(integrity.error ?? fallback)
        }
    }

    /// The NUL-terminated native error message in `errBuf`, or `fallback` when it is empty.
    static func nativeErrorMessage(_ errBuf: [CChar], fallback: String) -> String {
        let msg = String(cString: errBuf)
        return msg.isEmpty ? fallback : msg
    }

    /// Picks the model for a transcription: explicit path, then the loaded model, then auto-detection.
    static func selectModelPath(requested: String?, loadedWhisper: String?, loadedAsr4all: String?, detect: () -> String?) throws -> String {
        return try _require(
            requested ?? loadedWhisper ?? loadedAsr4all ?? detect(),
            orThrow: TranscriberError.modelNotFound("No FUTO model found. Please verify an ASR4ALL or multilingual model exists in models directory.")
        )
    }

    /// Streaming tier for one-shot ASR4ALL decoding: small chunks for short dynamic clips, wide context otherwise.
    static func asr4allTierName(sampleCount: Int, useDynamicContext: Bool) -> String {
        guard useDynamicContext else { return "stream_c256r32" }
        return Double(sampleCount) / 16000.0 <= 2.5 ? "stream_c16r4" : "stream_c32r8"
    }

    /// Maps an ASR4ALL return code to cleaned text, or to cancellation (abort / rc -2) or failure (any other rc).
    static func interpretAsr4allResult(rc: Int32, aborted: Bool, recognized: String?) throws -> String {
        try _throwIf(aborted || rc == -2, TranscriberError.transcriptionCancelled)
        try _throwIf(rc != 0, TranscriberError.transcriptionFailed(rc))
        return _cleanAsr4allText(recognized ?? "")
    }

    /// True when every sample is exactly zero (no signal at all).
    static func isDigitalSilence(_ samples: [Float]) -> Bool {
        return samples.allSatisfy { $0 == 0 }
    }

    /// Whisper inference failed when it was aborted or returned non-zero.
    static func whisperFailed(aborted: Bool, status: Int32) -> Bool {
        return aborted || status != 0
    }

    /// The error reported for a failed whisper inference.
    static func whisperFailureError(aborted: Bool, status: Int32) -> TranscriberError {
        return aborted ? .transcriptionCancelled : .transcriptionFailed(status)
    }

    /// Language code handed to whisper: "auto" (detect) for an empty or "auto" setting.
    static func whisperLanguageCode(_ language: String) -> String {
        return (language.isEmpty || language.lowercased() == "auto") ? "auto" : language
    }

    /// Raw UTF-8 bytes of a whisper segment (empty for a null segment pointer).
    static func segmentBytes(_ segPtr: UnsafePointer<CChar>?) -> [UInt8] {
        guard let segPtr = segPtr else { return [] }
        return Array(UnsafeBufferPointer(start: UnsafeRawPointer(segPtr).assumingMemoryBound(to: UInt8.self), count: strlen(segPtr)))
    }

    /// Issue 8 Fix: Strip [BLANK_AUDIO]-style annotations and do NOT inject diagnostic messages
    /// into recognized output text. Silent audio returns empty text so it never pastes into apps.
    /// Also drop U+FFFD replacement chars left by incomplete UTF-8 sequences when decoding
    /// stops mid-character (shows up as garbage symbols at the end of the text).
    static func _cleanWhisperText(_ recognized: String) -> String {
        return recognized
            .replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\u{FFFD}", with: "")
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Real-time factor of an inference (0 for a zero-length clip).
    static func realTimeFactor(elapsedMs: Double, durationSec: Double) -> Double {
        return durationSec > 0 ? (elapsedMs / 1000.0) / durationSec : 0.0
    }

    /// Milliseconds elapsed since `start`.
    static func _elapsedMs(since start: DispatchTime) -> Double {
        return Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000.0
    }

    /// Assembles a transcription result; silence is an empty cleaned text.
    static func makeResult(text: String, originalDurationSec: Double, trimmedDurationSec: Double,
                           elapsedMs: Double, audioContextSize: Int, modelPath: String) -> TranscriptionResult {
        return TranscriptionResult(
            text: text,
            originalDurationSec: originalDurationSec,
            processedDurationSec: trimmedDurationSec,
            inferenceDurationMs: elapsedMs,
            realTimeFactor: realTimeFactor(elapsedMs: elapsedMs, durationSec: originalDurationSec),
            audioContextSize: audioContextSize,
            modelPath: modelPath,
            modelName: URL(fileURLWithPath: modelPath).lastPathComponent,
            isSilence: text.isEmpty
        )
    }

    /// Subsystem E: Bind thread count to physical cores on Intel to prevent hyperthreading cache thrashing
    static var inferenceThreadCount: Int32 {
        return Int32(min(8, max(1, physicalCoreCount)))
    }

    // MARK: - Model validation

    /// Checks that a whisper model file exists and, when its name is known, matches its size and SHA-256.
    static func validateWhisperModel(at path: String) throws {
        try _throwIf(!FileManager.default.fileExists(atPath: path), TranscriberError.modelNotFound(path))
        try requireIntegrity(ModelIntegrity.verifyKnownModelIntegrityIfMatched(at: path), fallback: "Model integrity check failed")
    }

    /// Checks that `path` is an ASR4ALL bundle and, when its name is known, that every file is intact.
    static func validateAsr4allBundle(at path: String) throws {
        try _throwIf(!ModelCatalog.isAsr4allBundle(at: path), TranscriberError.modelNotFound(path))
        try requireIntegrity(ModelIntegrity.verifyKnownModelIntegrityIfMatched(at: path), fallback: "ASR4ALL bundle integrity check failed")
    }

    /// Peak-normalizes quiet input so low-gain microphones produce usable log-mel features.
    /// Gain is capped to avoid amplifying pure background noise into phantom speech.
    static func normalizeGain(_ samples: [Float], targetPeak: Float = 0.9, maxGain: Float = 10.0) -> [Float] {
        var peak: Float = 0
        for s in samples { peak = max(peak, abs(s)) }
        guard peak > 0 else { return samples }
        let gain = min(maxGain, targetPeak / peak)
        guard gain > 1.05 else { return samples }
        return samples.map { $0 * gain }
    }

    static func _cleanAsr4allText(_ recognized: String) -> String {
        return recognized
            .replacingOccurrences(of: "\u{FFFD}", with: "")
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Whisper parameters

    /// Whisper decoding parameters: greedy, no translation/printing, single context, non-speech suppressed.
    static func _whisperParams(threads: Int32, window: (audioContext: Int32, singleSegment: Bool)) -> whisper_full_params {
        var wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        wparams.print_realtime = false
        wparams.print_progress = false
        wparams.print_timestamps = false
        wparams.print_special = false
        wparams.translate = false
        wparams.n_threads = threads
        wparams.no_context = true
        wparams.single_segment = window.singleSegment
        wparams.audio_ctx = window.audioContext
        // Suppress non-speech tokens (♪, *, brackets, etc.) that show up as stray symbols
        wparams.suppress_nst = true
        return wparams
    }
}
