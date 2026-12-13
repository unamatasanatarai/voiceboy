import Foundation
import CryptoKit

public struct TranscriptionResult {
    public let text: String
    public let originalDurationSec: Double
    public let processedDurationSec: Double
    public let inferenceDurationMs: Double
    public let realTimeFactor: Double
    public let audioContextSize: Int
    public let modelPath: String
    public let modelName: String
    public let isSilence: Bool
    
    /// Formats seconds into human-readable text (e.g. "14.2s", "1m 24s", "2h 15m")
    public static func formatHumanDuration(seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0s" }
        return seconds < 60.0 ? _formatSubMinute(seconds) : _formatMinutesOrHours(seconds)
    }

    /// "142ms" below one second, otherwise "14.2s".
    static func _formatSubMinute(_ seconds: Double) -> String {
        return seconds < 1.0 ? String(format: "%dms", Int(round(seconds * 1000.0))) : String(format: "%.1fs", seconds)
    }

    /// "1m 24s" / "1m" below one hour, otherwise "2h 15m" / "2h".
    static func _formatMinutesOrHours(_ seconds: Double) -> String {
        let whole = Int(seconds)
        return seconds < 3600.0
            ? _joinUnits(whole / 60, "m", whole % 60, "s")
            : _joinUnits(whole / 3600, "h", (whole % 3600) / 60, "m")
    }

    /// Joins a major and minor unit, dropping the minor one when it is zero.
    static func _joinUnits(_ major: Int, _ majorUnit: String, _ minor: Int, _ minorUnit: String) -> String {
        return minor > 0 ? "\(major)\(majorUnit) \(minor)\(minorUnit)" : "\(major)\(majorUnit)"
    }
    
    /// Formats latency milliseconds into human-readable text (e.g. "142ms", "1.24s", "3.5s")
    public static func formatHumanLatency(ms: Double) -> String {
        guard ms.isFinite && ms >= 0 else { return "0ms" }
        return ms < 1000.0 ? String(format: "%.0fms", ms) : String(format: "%.2fs", ms / 1000.0)
    }
    
    public var humanReadableDuration: String {
        Self.formatHumanDuration(seconds: originalDurationSec)
    }
    
    public var humanReadableProcessedDuration: String {
        Self.formatHumanDuration(seconds: processedDurationSec)
    }
    
    public var humanReadableLatency: String {
        Self.formatHumanLatency(ms: inferenceDurationMs)
    }
    
    public var summary: String {
        let speedup = realTimeFactor > 0 ? String(format: "%.1fx faster than real-time", 1.0 / realTimeFactor) : "N/A"
        return "[\(humanReadableLatency) (\(String(format: "%.1f", inferenceDurationMs))ms) | Duration: \(humanReadableDuration) | RTF: \(String(format: "%.3f", realTimeFactor)) (\(speedup)) | Context: \(audioContextSize)]"
    }
}

public enum TranscriberError: LocalizedError {
    case modelNotFound(String)
    case contextInitializationFailed(String)
    case transcriptionFailed(Int32)
    case transcriptionCancelled
    case emptyAudio
    
    public var errorDescription: String? {
        switch self {
        case .modelNotFound(let path):
            return "Whisper model not found at: \(path)"
        case .contextInitializationFailed(let msg):
            return "Failed to initialize Whisper engine context: \(msg)"
        case .transcriptionFailed(let code):
            return "Transcription engine returned error code \(code)"
        case .transcriptionCancelled:
            return "Transcription was cancelled by user"
        case .emptyAudio:
            return "Provided audio stream contains no valid samples"
        }
    }
}

public final class AudioTranscriber {
    private var context: OpaquePointer?
    private var currentModelPath: String?
    private var asr4allContext: OpaquePointer?
    private var currentAsr4allPath: String?
    private var activeAsr4allStream: OpaquePointer?
    private var activeStreamPath: String?
    private var activeStreamSampleOffset: Int = 0
    private let queue = DispatchQueue(label: "org.futo.voiceboy.transcriber", qos: .userInitiated)
    private let stateLock = NSLock()
    private var abortGeneration: UInt64 = 0
    
    // Issue 5 Fix: Pinned heap pointer for native ggml_abort_callback, immune to Swift exclusivity and copy-in/out.
    // All reads/writes go through C11 atomic helpers in asr4all_engine to eliminate TSan data races.
    private let abortFlagPtr: UnsafeMutablePointer<Int32>
    
    public static let shared = AudioTranscriber()
    
    public init() {
        abortFlagPtr = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        abortFlagPtr.initialize(to: 0)
        asr4all_atomic_store_i32(abortFlagPtr, 0)
    }
    
    deinit {
        // Free order matters: the stream borrows the ASR4ALL context, so it goes first.
        _ = activeAsr4allStream.map { asr4all_stream_free($0) }
        _ = context.map { whisper_free($0) }
        _ = asr4allContext.map { asr4all_free($0) }
        abortFlagPtr.deallocate()
    }
    
    private func _abortUnlockedState() -> UInt64 {
        asr4all_atomic_store_i32(abortFlagPtr, 1)
        stateLock.lock()
        abortGeneration &+= 1
        let gen = abortGeneration
        let asrCtx = asr4allContext
        if let asrCtx = asrCtx {
            asr4all_abort(asrCtx)
        }
        stateLock.unlock()
        return gen
    }
    
    /// Requests immediate cancellation of any active in-flight whisper_full or ASR4ALL inference call.
    public func abortCurrentTranscription() {
        _ = _abortUnlockedState()
    }
    
    /// Aborts any active inference and returns a new monotonically increasing generation token.
    /// Tasks enqueued with an older generation token are rejected cleanly without racing on resetAbort().
    @discardableResult
    public func abortAndAdvanceGeneration() -> UInt64 {
        return _abortUnlockedState()
    }

    /// Advances the generation token WITHOUT interrupting in-flight inference. Queued work minted with an older
    /// token is still rejected, but a step that is already running completes and keeps its incremental stream
    /// state, so a subsequent finish only has to process the unconsumed tail.
    @discardableResult
    public func advanceGenerationWithoutAbort() -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        abortGeneration &+= 1
        return abortGeneration
    }
    
    /// Clears any pending cancellation request before starting a new dictation session.
    public func resetAbort() {
        asr4all_atomic_store_i32(abortFlagPtr, 0)
        stateLock.lock()
        if let asrCtx = asr4allContext {
            asr4all_reset_abort(asrCtx)
        }
        stateLock.unlock()
    }
    
    /// Clears cancellation ONLY if no abort/session-advance happened since `expectedGeneration` was minted.
    public func resetAbort(ifMatchingGeneration expectedGeneration: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard abortGeneration == expectedGeneration else {
            return false
        }
        asr4all_atomic_store_i32(abortFlagPtr, 0)
        if let asrCtx = asr4allContext {
            asr4all_reset_abort(asrCtx)
        }
        return true
    }
    
    public var currentGeneration: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return abortGeneration
    }
    
    public var isAborted: Bool {
        return asr4all_atomic_load_i32(abortFlagPtr) != 0
    }
    
    private func _freeActiveStreamUnlocked() {
        stateLock.lock()
        let oldStream = activeAsr4allStream
        activeAsr4allStream = nil
        activeStreamPath = nil
        activeStreamSampleOffset = 0
        stateLock.unlock()
        if let stream = oldStream {
            asr4all_stream_free(stream)
        }
    }
    
    private func _freeWhisperContextUnlocked() {
        if let ctx = context {
            whisper_free(ctx)
            context = nil
            currentModelPath = nil
        }
    }

    private func _freeAllContextsUnlocked() {
        _freeActiveStreamUnlocked()
        _freeWhisperContextUnlocked()
        stateLock.lock()
        let oldAsrCtx = asr4allContext
        asr4allContext = nil
        currentAsr4allPath = nil
        stateLock.unlock()
        if let asrCtx = oldAsrCtx {
            asr4all_free(asrCtx)
        }
    }

    // MARK: - Model loading

    private func _loadModelUnlocked(at path: String) throws {
        guard TranscriberLogic.needsModelLoad(hasContext: context != nil, currentPath: currentModelPath, requestedPath: path) else {
            return // Already loaded
        }
        _freeAllContextsUnlocked()
        try TranscriberLogic.validateWhisperModel(at: path)

        var cparams = whisper_context_default_params()
        cparams.use_gpu = false
        cparams.flash_attn = false

        self.context = try TranscriberLogic._require(
            whisper_init_from_file_with_params(path, cparams),
            orThrow: TranscriberError.contextInitializationFailed("whisper_init_from_file_with_params returned null for \(path)")
        )
        self.currentModelPath = path
    }

    private func _loadAsr4allUnlocked(at path: String, threads: Int32) throws {
        guard TranscriberLogic.needsModelLoad(hasContext: asr4allContext != nil, currentPath: currentAsr4allPath, requestedPath: path) else {
            return
        }
        _freeAllContextsUnlocked()
        try TranscriberLogic.validateAsr4allBundle(at: path)

        var errBuf = [CChar](repeating: 0, count: 512)
        let created = asr4all_init(path, threads, &errBuf, errBuf.count)
        let newCtx = try TranscriberLogic._require(
            created,
            orThrow: TranscriberError.contextInitializationFailed(TranscriberLogic.nativeErrorMessage(errBuf, fallback: "asr4all_init failed for \(path)"))
        )
        _installAsr4allContext(newCtx, path: path)
    }

    /// Publishes a freshly created ASR4ALL context, aborting it at once if a cancellation is already pending.
    private func _installAsr4allContext(_ newCtx: OpaquePointer, path: String) {
        stateLock.lock()
        if self.isAborted {
            asr4all_abort(newCtx)
        }
        self.asr4allContext = newCtx
        self.currentAsr4allPath = path
        stateLock.unlock()
    }

    /// Loads (if needed) the ASR4ALL bundle at `modelPath` and returns its context.
    private func _ensureAsr4allContextUnlocked(modelPath: String, threads: Int32) throws -> OpaquePointer {
        try self._loadAsr4allUnlocked(at: modelPath, threads: threads)
        return try TranscriberLogic._require(asr4allContext, orThrow: TranscriberError.contextInitializationFailed("No active ASR4ALL context"))
    }

    // MARK: - Transcription

    /// Rejects work minted with a stale generation token, clearing the abort flag otherwise.
    private func _requireGeneration(_ expectedGeneration: UInt64) throws {
        guard self.resetAbort(ifMatchingGeneration: expectedGeneration) else {
            throw TranscriberError.transcriptionCancelled
        }
    }

    /// With a generation token, admits only matching work; without one, rejects work while aborted.
    private func _admit(expectedGeneration: UInt64?) throws {
        if let expectedGen = expectedGeneration {
            try _requireGeneration(expectedGen)
        } else {
            try TranscriberLogic._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
        }
    }

    /// Transcribes audio samples using FUTO Whisper ACFT or ASR4ALL ONNX models without translation.
    public func transcribe(audioData: AudioData,
                           modelPath: String? = nil,
                           useDynamicContext: Bool = true,
                           language: String = "auto",
                           expectedGeneration: UInt64? = nil) throws -> TranscriptionResult {
        return try queue.sync {
            try self._admit(expectedGeneration: expectedGeneration)
            let activeModelPath = try TranscriberLogic.selectModelPath(
                requested: modelPath,
                loadedWhisper: self.currentModelPath,
                loadedAsr4all: self.currentAsr4allPath,
                detect: { ModelLocator.resolveModelPath() }
            )
            try TranscriberLogic._throwIf(audioData.samples.isEmpty, TranscriberError.emptyAudio)
            // Issue 8: pure digital silence (e.g. a muted input) holds no speech, and whisper hallucinates
            // words such as "you" on all-zero input, so it is reported as silence without running inference.
            if TranscriberLogic.isDigitalSilence(audioData.samples) {
                return TranscriberLogic.makeResult(
                    text: "",
                    originalDurationSec: audioData.originalDurationSec,
                    trimmedDurationSec: audioData.trimmedDurationSec,
                    elapsedMs: 0,
                    audioContextSize: 0,
                    modelPath: activeModelPath
                )
            }
            let samples = TranscriberLogic.normalizeGain(audioData.samples)
            let threads = TranscriberLogic.inferenceThreadCount

            if ModelCatalog.isAsr4allBundle(at: activeModelPath) {
                return try self._transcribeAsr4allUnlocked(
                    samples: samples,
                    audioData: audioData,
                    modelPath: activeModelPath,
                    useDynamicContext: useDynamicContext,
                    threads: threads
                )
            }
            return try self._transcribeWhisperUnlocked(
                samples: samples,
                audioData: audioData,
                modelPath: activeModelPath,
                useDynamicContext: useDynamicContext,
                language: language,
                threads: threads
            )
        }
    }

    /// Frees a context left corrupted by an aborted or failed whisper_full so the next call re-initializes it.
    private func _handleWhisperStatus(_ status: Int32) throws {
        guard TranscriberLogic.whisperFailed(aborted: self.isAborted, status: status) else { return }
        _freeWhisperContextUnlocked()
        throw TranscriberLogic.whisperFailureError(aborted: self.isAborted, status: status)
    }

    private func _transcribeWhisperUnlocked(
        samples: [Float],
        audioData: AudioData,
        modelPath activeModelPath: String,
        useDynamicContext: Bool,
        language: String,
        threads: Int32
    ) throws -> TranscriptionResult {
        try self._loadModelUnlocked(at: activeModelPath)
        let ctx = try TranscriberLogic._require(context, orThrow: TranscriberError.contextInitializationFailed("No active context"))

        let window = TranscriberLogic.whisperWindow(sampleCount: samples.count, useDynamicContext: useDynamicContext)
        var wparams = TranscriberLogic._whisperParams(threads: threads, window: window)

        // Issue 5 Fix: Hook ggml_abort_callback with atomic reads to enable instant race-free cancellation
        try TranscriberLogic._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
        wparams.abort_callback = { userData in
            guard let ptr = userData?.assumingMemoryBound(to: Int32.self) else { return false }
            return asr4all_atomic_load_i32(ptr) != 0
        }
        wparams.abort_callback_user_data = UnsafeMutableRawPointer(self.abortFlagPtr)

        let start = DispatchTime.now()
        let status: Int32 = TranscriberLogic.whisperLanguageCode(language).withCString { langPtr in
            wparams.language = langPtr
            return samples.withUnsafeBufferPointer { buf in
                whisper_full(ctx, wparams, buf.baseAddress, Int32(buf.count))
            }
        }
        let elapsedMs = TranscriberLogic._elapsedMs(since: start)
        try _handleWhisperStatus(status)

        // Concatenate raw bytes across segments before decoding so multi-byte UTF-8
        // characters split across segment boundaries are reassembled correctly.
        let recognizedBytes = (0..<whisper_full_n_segments(ctx)).flatMap { i in
            TranscriberLogic.segmentBytes(whisper_full_get_segment_text(ctx, i))
        }
        let recognized = String(decoding: recognizedBytes, as: UTF8.self)

        return TranscriberLogic.makeResult(
            text: TranscriberLogic._cleanWhisperText(recognized),
            originalDurationSec: audioData.originalDurationSec,
            trimmedDurationSec: audioData.trimmedDurationSec,
            elapsedMs: elapsedMs,
            audioContextSize: Int(window.audioContext),
            modelPath: activeModelPath
        )
    }

    private func _transcribeAsr4allUnlocked(
        samples: [Float],
        audioData: AudioData,
        modelPath: String,
        useDynamicContext: Bool,
        threads: Int32
    ) throws -> TranscriptionResult {
        try TranscriberLogic._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
        let ctx = try self._ensureAsr4allContextUnlocked(modelPath: modelPath, threads: threads)
        try TranscriberLogic._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)

        let tierName = TranscriberLogic.asr4allTierName(sampleCount: samples.count, useDynamicContext: useDynamicContext)
        var outTextPtr: UnsafeMutablePointer<CChar>? = nil
        var outWindowSamples: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 512)

        let start = DispatchTime.now()
        let rc = samples.withUnsafeBufferPointer { buf in
            asr4all_transcribe(
                ctx,
                buf.baseAddress,
                buf.count,
                tierName,
                true,
                &outTextPtr,
                &outWindowSamples,
                &errBuf,
                errBuf.count
            )
        }
        let elapsedMs = TranscriberLogic._elapsedMs(since: start)
        let cleanText = try self._decodeAsr4allResult(rc: rc, outTextPtr: outTextPtr)

        return TranscriberLogic.makeResult(
            text: cleanText,
            originalDurationSec: audioData.originalDurationSec,
            trimmedDurationSec: audioData.trimmedDurationSec,
            elapsedMs: elapsedMs,
            audioContextSize: Int(outWindowSamples / 640),
            modelPath: modelPath
        )
    }

    /// Releases any in-flight incremental ASR4ALL stream asynchronously on the transcriber serial queue.
    public func cancelAsr4allStreamAsync() {
        queue.async {
            self._freeActiveStreamUnlocked()
        }
    }

    /// Takes ownership of a native result string: reads it, frees it, and maps `rc` to text or an error.
    private func _decodeAsr4allResult(
        rc: Int32,
        outTextPtr: UnsafeMutablePointer<CChar>?
    ) throws -> String {
        let aborted = self.isAborted
        let recognized = outTextPtr.map { String(cString: $0) }
        _ = outTextPtr.map { asr4all_free_string($0) }
        return try TranscriberLogic.interpretAsr4allResult(rc: rc, aborted: aborted, recognized: recognized)
    }

    private func _ensureActiveStreamLocked(
        modelPath: String,
        tierName: String,
        restart: Bool,
        threads: Int32
    ) throws -> OpaquePointer {
        let ctx = try self._ensureAsr4allContextUnlocked(modelPath: modelPath, threads: threads)
        guard TranscriberLogic.shouldRestartStream(
            restart: restart,
            hasStream: activeAsr4allStream != nil,
            activePath: activeStreamPath,
            requestedPath: modelPath
        ) else {
            return activeAsr4allStream!
        }
        return try _beginStreamUnlocked(ctx: ctx, modelPath: modelPath, tierName: tierName)
    }

    /// Replaces the active incremental stream with a fresh one for `modelPath`.
    private func _beginStreamUnlocked(ctx: OpaquePointer, modelPath: String, tierName: String) throws -> OpaquePointer {
        _freeActiveStreamUnlocked()
        var errBuf = [CChar](repeating: 0, count: 512)
        let begun = asr4all_stream_begin(ctx, tierName, true, &errBuf, errBuf.count)
        let stream = try TranscriberLogic._require(
            begun,
            orThrow: TranscriberError.contextInitializationFailed(TranscriberLogic.nativeErrorMessage(errBuf, fallback: "asr4all_stream_begin failed"))
        )
        stateLock.lock()
        activeAsr4allStream = stream
        activeStreamPath = modelPath
        activeStreamSampleOffset = 0
        stateLock.unlock()
        return stream
    }

    /// Feeds only newly captured PCM samples (since the last committed stream offset) into the stateful
    /// ONNX ASR4ALL stream and returns the updated transcript preview in O(delta) time per tick.
    public func stepAsr4allStream(
        modelPath: String,
        tierName: String = "stream_c16r4",
        restartStream: Bool,
        expectedGeneration: UInt64,
        sampleSliceProvider: (_ fromOffset: Int) -> [Float]
    ) throws -> (text: String, windowSamples: Int) {
        return try queue.sync {
            try self._requireGeneration(expectedGeneration)
            let stream = try self._ensureActiveStreamLocked(
                modelPath: modelPath,
                tierName: tierName,
                restart: restartStream,
                threads: TranscriberLogic.inferenceThreadCount
            )

            let newSamples = sampleSliceProvider(self.activeStreamSampleOffset)
            var outTextPtr: UnsafeMutablePointer<CChar>? = nil
            var outWindowSamples: Int32 = 0
            var errBuf = [CChar](repeating: 0, count: 512)

            let rc: Int32 = newSamples.withUnsafeBufferPointer { buf in
                asr4all_stream_step(
                    stream,
                    buf.baseAddress,
                    buf.count,
                    &outTextPtr,
                    &outWindowSamples,
                    &errBuf,
                    errBuf.count
                )
            }

            do {
                let text = try self._decodeAsr4allResult(rc: rc, outTextPtr: outTextPtr)
                self.activeStreamSampleOffset += newSamples.count
                return (text, Int(outWindowSamples))
            } catch {
                self._freeActiveStreamUnlocked()
                throw error
            }
        }
    }

    /// Feeds `trailingSamples` (if any) into `stream`, advancing the committed offset on success.
    private func _feedTrailingSamplesUnlocked(_ trailingSamples: [Float], stream: OpaquePointer, outWindowSamples: inout Int32) throws {
        guard !trailingSamples.isEmpty else { return }
        var stepTextPtr: UnsafeMutablePointer<CChar>? = nil
        var errBuf = [CChar](repeating: 0, count: 512)
        let stepRc: Int32 = trailingSamples.withUnsafeBufferPointer { buf in
            asr4all_stream_step(
                stream,
                buf.baseAddress,
                buf.count,
                &stepTextPtr,
                &outWindowSamples,
                &errBuf,
                errBuf.count
            )
        }
        _ = try self._decodeAsr4allResult(rc: stepRc, outTextPtr: stepTextPtr)
        self.activeStreamSampleOffset += trailingSamples.count
    }

    /// Feeds remaining trailing samples and flushes right-context padding + PCEC end-of-utterance,
    /// freeing the active stream regardless of outcome.
    public func finishAsr4allStream(
        modelPath: String,
        tierName: String = "stream_c16r4",
        originalDurationSec: Double,
        trimmedDurationSec: Double,
        expectedGeneration: UInt64,
        sampleSliceProvider: (_ fromOffset: Int) -> [Float]
    ) throws -> TranscriptionResult {
        return try queue.sync {
            defer {
                self._freeActiveStreamUnlocked()
            }
            try self._requireGeneration(expectedGeneration)
            let stream = try self._ensureActiveStreamLocked(
                modelPath: modelPath,
                tierName: tierName,
                restart: false,
                threads: TranscriberLogic.inferenceThreadCount
            )

            let start = DispatchTime.now()
            var outWindowSamples: Int32 = 0
            try self._feedTrailingSamplesUnlocked(
                sampleSliceProvider(self.activeStreamSampleOffset),
                stream: stream,
                outWindowSamples: &outWindowSamples
            )

            var finishTextPtr: UnsafeMutablePointer<CChar>? = nil
            var errBuf = [CChar](repeating: 0, count: 512)
            let finishRc = asr4all_stream_finish(
                stream,
                &finishTextPtr,
                &outWindowSamples,
                &errBuf,
                errBuf.count
            )
            let elapsedMs = TranscriberLogic._elapsedMs(since: start)
            let cleanText = try self._decodeAsr4allResult(rc: finishRc, outTextPtr: finishTextPtr)

            return TranscriberLogic.makeResult(
                text: cleanText,
                originalDurationSec: originalDurationSec,
                trimmedDurationSec: trimmedDurationSec,
                elapsedMs: elapsedMs,
                audioContextSize: Int(outWindowSamples / 640),
                modelPath: modelPath
            )
        }
    }
}
