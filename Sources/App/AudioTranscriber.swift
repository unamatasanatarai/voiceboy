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
    
    public enum ModelEngine: String, Hashable {
        case whisper
        case asr4all
    }
    
    public struct BundleFile: Hashable {
        public let relativePath: String
        public let downloadURL: String
        public let expectedSizeBytes: Int64
        public let sha256: String
        
        public init(relativePath: String, downloadURL: String, expectedSizeBytes: Int64, sha256: String) {
            self.relativePath = relativePath
            self.downloadURL = downloadURL
            self.expectedSizeBytes = expectedSizeBytes
            self.sha256 = sha256
        }
    }
    
    public struct ModelInfo: Identifiable, Hashable {
        public var id: String { filename }
        public let filename: String
        public let displayName: String
        public let category: String
        public let parameterCount: String
        public let bestFor: String
        public let recommendation: String
        public let downloadURL: String
        public let expectedSizeBytes: Int64
        public let sha256: String
        public let engine: ModelEngine
        public let bundleFiles: [BundleFile]
        
        public init(
            filename: String,
            displayName: String,
            category: String,
            parameterCount: String,
            bestFor: String,
            recommendation: String,
            downloadURL: String,
            expectedSizeBytes: Int64,
            sha256: String,
            engine: ModelEngine = .whisper,
            bundleFiles: [BundleFile] = []
        ) {
            self.filename = filename
            self.displayName = displayName
            self.category = category
            self.parameterCount = parameterCount
            self.bestFor = bestFor
            self.recommendation = recommendation
            self.downloadURL = downloadURL
            self.expectedSizeBytes = expectedSizeBytes
            self.sha256 = sha256
            self.engine = engine
            self.bundleFiles = bundleFiles
        }
    }
    
    public static let knownModels: [ModelInfo] = [
        // Multilingual Models
        ModelInfo(
            filename: "voice-input-multilingual-74.bin",
            displayName: "Multilingual-74",
            category: "Multilingual",
            parameterCount: "74M params (~82 MB)",
            bestFor: "Balance between speed and accuracy - fast",
            recommendation: "Recommended for Chinese, German, Spanish, Russian, French, Portuguese, Korean, and Japanese.",
            downloadURL: "https://keyboard.futo.org/voice-input-multilingual-74.bin",
            expectedSizeBytes: 81768602,
            sha256: "e44f352c9aa2c3609dece20c733c4ad4a75c28cd9ab07d005383df55fa96efc4"
        ),
        ModelInfo(
            filename: "voice-input-multilingual-244.bin",
            displayName: "Multilingual-244",
            category: "Multilingual",
            parameterCount: "244M params (~264 MB)",
            bestFor: "Most accurate results - slow",
            recommendation: "Recommended for all other supported languages and nuanced multilingual speech.",
            downloadURL: "https://keyboard.futo.org/voice-input-multilingual-244.bin",
            expectedSizeBytes: 264464624,
            sha256: "15ef255465a6dc582ecf1ec651a4618c7ee2c18c05570bbe46493d248d465ac4"
        ),
        // English ASR4ALL Streaming Models (ONNX + PCEC)
        ModelInfo(
            filename: "asr4all-s",
            displayName: "ASR4ALL Small (English)",
            category: "English (ASR4ALL)",
            parameterCount: "28M params (~106 MB)",
            bestFor: "Streaming CPU dictation - ultra fast",
            recommendation: "28M-param English streaming CTC + PCEC model.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 111226832,
            sha256: "9e6b8b118bbbc0139ecd788825c1d993d82653db4ab63467476606bd7dc271e0",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 108249312, sha256: "9e6b8b118bbbc0139ecd788825c1d993d82653db4ab63467476606bd7dc271e0"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/metadata.json", expectedSizeBytes: 91004, sha256: "b73014a78a53883202752c6c451eb8aa4bd691e8eb96d7de083bb0c3b2894926"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 138808, sha256: "b1a7c11bcdd123e87756e585f930f03fb9818f3569099e5b1e4d3a56ea25a04e"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 135815, sha256: "a1a716ad9932fc6956e025589a0563c0546ec6691f302b336cb867d35c16071b"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 139657, sha256: "ecd0fe45a97df4d55cd93e8370aa7247c0f6624151e9bbf6a9354f43f26e3e96"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 135923, sha256: "b6fe820e89d414c570db9b5c568915e5ae48961c205340617d54902fcc3388cd"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 388188, sha256: "594aa7b80ecb186e9dc612a2c58e4c6db6330bc3eee31c58d6085080757e77de"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 381779, sha256: "9e1fc04c729606231a3a3f6794c92f790ba04eef5cdbf65d09ea5c1cb4ea8821"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 388707, sha256: "2510876e2be3dda4ea654b88295ea607e87c4b1d6fa446d275340e599d766324"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 385402, sha256: "9075799dd97a16297f2948d460de2eefc248c793425de51aa220c7034be8fe21"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 389191, sha256: "fd53d23d2389d12fd0714cd4d131fd8aeb6308128f65c06fb636524b6e39b06f"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 388229, sha256: "81eef9e892591a001b29e7a92e3b819fc6367a8a0d84c87632a3a930f05b80ba"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s/resolve/main/onnx/vad.onnx", expectedSizeBytes: 14817, sha256: "2f5d03c3bd904938fdb2917f37d78792572fc7188cefad3a20e7ab3c7c993d3e")
            ]
        ),
        ModelInfo(
            filename: "asr4all-m",
            displayName: "ASR4ALL Medium (English)",
            category: "English (ASR4ALL)",
            parameterCount: "56M params (~208 MB)",
            bestFor: "Balanced streaming CPU speed & accuracy",
            recommendation: "56M-param English streaming CTC + PCEC model.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 217886952,
            sha256: "f915ab3cb21b0012b8c65214d8920b349ae8ddaa133511407b605dd8d6ae54a6",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 214322720, sha256: "f915ab3cb21b0012b8c65214d8920b349ae8ddaa133511407b605dd8d6ae54a6"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/metadata.json", expectedSizeBytes: 91006, sha256: "e32f62550eaf2de70fadf7bd043ee96e1e34a9c3cb74ca968e5d5f258538edc5"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 139240, sha256: "39180a8ac65c853aea126301fa6b5be4602ad1c968ba98517d60076f61e2292c"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 136367, sha256: "7201783d866d306ca0a53616dc9800d2146c9bd6a4d4bd6557690b71da942582"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 140361, sha256: "5550c150a8935127c191d0ee3d65607c32fbd41b34ba10b9ad71d9189f56a35b"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 136171, sha256: "85089b3f00e874766f56646aaba7d47f73f3529d2321e59313fc7fcef241356e"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 486573, sha256: "c5ab5fdc33be2fe281dfc32cb69f650ba7ba0a6d5d9ca4253ccb151e744e7d9b"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 478373, sha256: "a91550578e1f02f2e53a99a6102969b862bc142a88c5dbe89d8eb96dc4758b3c"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 486802, sha256: "046621e19dbf0a482b3a8ea17c8adfe760e6829de4b36fadb002300c1c4b3a05"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 482459, sha256: "0e462a809e254026385e6deca4677ed961278918b17c64384acd82d000a3d24d"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 486511, sha256: "60a31bad078718ca3f78f2d3b34a26da3706dd3d57a15d14d84ab8c89a22850a"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 485549, sha256: "ff1d6c4431a7f62b02089d3fc35fefffc5edd5022974e4a891ed61ec363d927c"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m/resolve/main/onnx/vad.onnx", expectedSizeBytes: 14820, sha256: "22a811e376a988ff5a59ea77288bd07077a9d5f910378b4152237efa6efe5187")
            ]
        ),
        ModelInfo(
            filename: "asr4all-l",
            displayName: "ASR4ALL Large (English)",
            category: "English (ASR4ALL)",
            parameterCount: "97M params (~361 MB)",
            bestFor: "High-accuracy English streaming & PCEC",
            recommendation: "97M-param English streaming CTC + PCEC model.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 377993607,
            sha256: "4d03c883a8947e70a55de6e56705b153639739ae6c22a2707193be995143c281",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 373837536, sha256: "4d03c883a8947e70a55de6e56705b153639739ae6c22a2707193be995143c281"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/metadata.json", expectedSizeBytes: 91009, sha256: "63c6b2b00249d904e40092483626eb1e4578cea0753845a2c2a2fe9bb4ff7708"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 139617, sha256: "df00b022d8ff1f60fa8bcb646f6a7acd693c0450f45d54d54d09e43cafeb6fc5"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 136414, sha256: "17d492f0f639a339c9a1894efc64dab13234104924853ef93e80f7f875099059"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 140559, sha256: "2a8a312255ca284021b7a2d63907ea52668a8f4ecccbaeb17f1d3233e8812bd6"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 136622, sha256: "25ef88e1370436874c7777c8a525e03690cdc7fc9527f10d975147cb7cfa7229"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 585337, sha256: "bafee8da9c5e056d36b57337f73459c043853d30e8d4d3ed4617738a3138c750"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 576247, sha256: "1c0d0e31a55a3284f9157a217ab45689a3bf01cae1d47fb0eb18b0e833976fc1"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 585566, sha256: "1e44a50a5b15ea0599e89c662eacb1aa40a4d91203e419b47aad01b33361d793"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 580674, sha256: "8efbd8a9342ea035f8db42fe88a5e59b7f4a35f253d7be38fd9d4cb9d49d6050"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 585753, sha256: "e669a94796cfdccbc4901b5ab74f157363b274659d1b3791c4dc1b9d42f9c872"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 583423, sha256: "d1a4fc405c7772521b480829725616403c5590b1a5de303564034a0fd2ff73cb"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l/resolve/main/onnx/vad.onnx", expectedSizeBytes: 14850, sha256: "ea15b0b527b70c9e0dae6c9fa91a6381e7a6c8359fc5982be61ea8b344489eb0")
            ]
        ),
        ModelInfo(
            filename: "asr4all-s-plus",
            displayName: "ASR4ALL Small+ (English)",
            category: "English (ASR4ALL)",
            parameterCount: "33M params (~125 MB)",
            bestFor: "Fast streaming + speaker/diarization heads",
            recommendation: "33M-param English ASR4ALL Small bundle with speaker segmentation & verification.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 130683332,
            sha256: "1281c7e51d784dd40abed8703e982572b1267e601896f066c9f1ab72cdc6779c",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 127105152, sha256: "1281c7e51d784dd40abed8703e982572b1267e601896f066c9f1ab72cdc6779c"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/metadata.json", expectedSizeBytes: 91190, sha256: "b01c050624398aef5a61a1f97b5faf201f0d3e0ed0277d45ef50a4fa5de20a76"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 138808, sha256: "06055719448006a2f041b5cd97c74997d5f3b8700b79b0a630369a65219fc41f"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 135815, sha256: "8d70b6f45cfcfd553b6fa00fd0756f4fd782715aedad215f85d24632a56af393"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 139657, sha256: "ebac73520641ff133de0d8ac87fa0bb4561e33c9781226304a8af19a5ea44f4f"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 135923, sha256: "73069a2ace136b6235579bd618fbee96c019f236a78555b36d462521ebf97f4f"),
                BundleFile(relativePath: "seg.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/seg.onnx", expectedSizeBytes: 386292, sha256: "94991c941ec2e23782d5bfd2de4085a588a770d0542a3d3071062b9f98093b7a"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 365583, sha256: "d18550d081b4efcc94802730bf35a29580bab2270ab29a4f0fea55cc4c0aea85"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 359174, sha256: "791d442b0928b47d73bc4f0666c9f56d5dfffce9840a230c3122e9678dd93e0c"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 366102, sha256: "e5238e01fd58db631f8dd511b74d9b193cdf4cc21dc5f577296b7c2d45dcf988"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 362797, sha256: "c6c7dee4c96c8d636844c138606519d354065a26884731b22db73f78508ad6e8"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 366586, sha256: "65dcaa340d83fb7818e2032c836ce2c0ec44fce9f717f4dda25e79e8b48d5647"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 365624, sha256: "00d26a0ea18398b310057996ef2c7ba248168dbf6eb371796f8462a6bfb8dd50"),
                BundleFile(relativePath: "sv.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/sv.onnx", expectedSizeBytes: 306782, sha256: "ea2192e0fc8c164b13629ba0ac4968799c5803c9380a34199e00ddee52b43307"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-s-plus/resolve/main/onnx/vad.onnx", expectedSizeBytes: 57847, sha256: "be5bfa256b6af354b08a451caaabc5ad20b8a225e7de8c31f596545f3c74b171")
            ]
        ),
        ModelInfo(
            filename: "asr4all-m-plus",
            displayName: "ASR4ALL Medium+ (English)",
            category: "English (ASR4ALL)",
            parameterCount: "61M params (~229 MB)",
            bestFor: "Balanced streaming + speaker/diarization heads",
            recommendation: "61M-param English ASR4ALL Medium bundle with speaker segmentation & verification.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 240349984,
            sha256: "04e8c6cf813a1ddef785ce1b4766431cc2407e9668e23011dac43fe68f6c55c3",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 236242368, sha256: "04e8c6cf813a1ddef785ce1b4766431cc2407e9668e23011dac43fe68f6c55c3"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/metadata.json", expectedSizeBytes: 91192, sha256: "963ddff1540cb3ecf7c216a50e99ab349c145a84c37322cd067f3ce44028654d"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 139240, sha256: "bb87c4793619b3ef4b47b51682092090365b2db4902557d7dfaf2433783ae916"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 136367, sha256: "39602815718e4020df44cb8f72acf68ce690730ed8c1c725f92437bfa740b741"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 140361, sha256: "0b9d35e2d3a95c79c3d86325aa8992c3d4edfeae9e495a57d3aef99cf8ee0aaf"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 136171, sha256: "7703c763d587ef883a6dcb4885a8af384faf944a1222a292fe0c64191c3b509c"),
                BundleFile(relativePath: "seg.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/seg.onnx", expectedSizeBytes: 294668, sha256: "b2e18abcb01ca9f31161af7bfd577ec917a82efae429aa0d3e04076116346a11"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 468574, sha256: "8811ba38a70fc52eb680362cc92baa81d794cfeeb37037bf8cf81cae6a68a291"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 460374, sha256: "ba83061f4b954a7f16e67ab47ce0a4bb891064c8ccfdd04c7e7a1816f2c3c696"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 468803, sha256: "43cf8d3e629199c2e663b02ac429db5bd84fa2d94df72911fc6d56b45e4e6397"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 464460, sha256: "052e44f7372bcf9f673c2ba1476dc757e199e04579da827be0ba04ddb13ace33"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 468512, sha256: "1a009e4c4d3862f943f905ee29ddfbe072db00ff09d595892cf8ea73ee397761"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 467550, sha256: "8cc0aae3643274bab4fa3611dffa03d29b6b66e821e0550c4a9fb24f7e20adb9"),
                BundleFile(relativePath: "sv.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/sv.onnx", expectedSizeBytes: 313270, sha256: "ab7a81a26cc08a9ec821da83ca03edc423d969d666f0fb1339690c29cebc99e3"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-m-plus/resolve/main/onnx/vad.onnx", expectedSizeBytes: 58074, sha256: "a2ce6d0ee47115be4f0355fe6303567962ac453d3cba9ebc16d96e8a61f8df36")
            ]
        ),
        ModelInfo(
            filename: "asr4all-l-plus",
            displayName: "ASR4ALL Large+ (English)",
            category: "English (ASR4ALL)",
            parameterCount: "104M params (~386 MB)",
            bestFor: "Top ASR4ALL accuracy + speaker/diarization heads",
            recommendation: "104M-param English ASR4ALL Large bundle with speaker segmentation & verification.",
            downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/asr4all.onnx.data",
            expectedSizeBytes: 404899509,
            sha256: "6244044d75815baa5103014176f4d6126a5fdead9908c978fad0ef659e622841",
            engine: .asr4all,
            bundleFiles: [
                BundleFile(relativePath: "asr4all.onnx.data", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/asr4all.onnx.data", expectedSizeBytes: 400193664, sha256: "6244044d75815baa5103014176f4d6126a5fdead9908c978fad0ef659e622841"),
                BundleFile(relativePath: "metadata.json", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/metadata.json", expectedSizeBytes: 91195, sha256: "3b86876ea902f0f7d5dc306d2be8408087e2f200dbb3a3699f5779844ddb5cec"),
                BundleFile(relativePath: "pcec_c16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/pcec_c16.onnx", expectedSizeBytes: 139617, sha256: "bf673db58064ca7fb37a5e3cfe77e6063c732f4d937b1c4cf1cb107926ae5d86"),
                BundleFile(relativePath: "pcec_c16_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/pcec_c16_flush.onnx", expectedSizeBytes: 136414, sha256: "322f5dce66844c9c6b9e93d0f1dd1b35d2b208554c1ff0105cf7bdec350f4472"),
                BundleFile(relativePath: "pcec_c64.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/pcec_c64.onnx", expectedSizeBytes: 140559, sha256: "74d668866d983399665451a6328888f85f2fc8674ba6e0d89707dd8ad487767f"),
                BundleFile(relativePath: "pcec_c64_flush.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/pcec_c64_flush.onnx", expectedSizeBytes: 136622, sha256: "111c850112fab1c29d0e6b3a36afb16cf7c18bf80b1ae6639147c200ff6aef7c"),
                BundleFile(relativePath: "seg.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/seg.onnx", expectedSizeBytes: 298229, sha256: "5149aa43c3b968b8f54bef62e0125260cd8ea373dfa4c9f461caca368452e885"),
                BundleFile(relativePath: "stream_c128r24.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c128r24.onnx", expectedSizeBytes: 567284, sha256: "e7e4a3023a0ab62300936146684827c8dfadab3bc1c1d0f723e15cc9ac38e1d6"),
                BundleFile(relativePath: "stream_c16r4.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c16r4.onnx", expectedSizeBytes: 558194, sha256: "4ca24b8f075811929607f7ef49f1183b66aa7380b0823caaa6be6cea74888a3b"),
                BundleFile(relativePath: "stream_c256r32.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c256r32.onnx", expectedSizeBytes: 567513, sha256: "7b59d0b599b8e40521d9b24ad6c43c9eeaa657ca78412ea21535b44a4068a634"),
                BundleFile(relativePath: "stream_c32r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c32r8.onnx", expectedSizeBytes: 562621, sha256: "2292ee5c3d1569e50b29b8c3453e69397689f93a1cc1a93c5da6019b586c0952"),
                BundleFile(relativePath: "stream_c512r8.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c512r8.onnx", expectedSizeBytes: 567700, sha256: "5ab52c153b1022fbc966f08fd6a570925e7e3d648c656f8cd5c691220bf278f0"),
                BundleFile(relativePath: "stream_c64r16.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/stream_c64r16.onnx", expectedSizeBytes: 565370, sha256: "2c039064d43edbe9d917d4c2468e5713f64b04403eaf18bc18a7815b4447150d"),
                BundleFile(relativePath: "sv.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/sv.onnx", expectedSizeBytes: 316266, sha256: "bf4c1244ca405833ffe2fda4f6cde19fb95461fe108e7c40adba1057d8271ef9"),
                BundleFile(relativePath: "vad.onnx", downloadURL: "https://huggingface.co/futo-org/asr4all-l-plus/resolve/main/onnx/vad.onnx", expectedSizeBytes: 58261, sha256: "e54a906f9f55f33718e69bd6ff33617256546e59adb390ef82d0f06beecc6b7c")
            ]
        )
    ]
    
    /// XDG-compliant base models directory: ${XDG_DATA_HOME:-$HOME/.local/share}/voiceboy/models
    public static var xdgModelsDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        let baseURL: URL
        if let xdgData = env["XDG_DATA_HOME"], !xdgData.trimmingCharacters(in: .whitespaces).isEmpty {
            baseURL = URL(fileURLWithPath: xdgData)
        } else {
            baseURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local")
                .appendingPathComponent("share")
        }
        let dir = baseURL.appendingPathComponent("voiceboy").appendingPathComponent("models")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    
    /// Physical core count on macOS (Intel & Apple Silicon), preventing hyperthreading contention
    public static var physicalCoreCount: Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0 && count > 0 {
            return Int(count)
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }
    
    /// Returns true if the model supports English only (does not support Polish or other languages).
    public static func isEnglishOnlyModel(_ filename: String) -> Bool {
        if let info = knownModels.first(where: { $0.filename == filename }) {
            return info.category.localizedCaseInsensitiveContains("English")
        }
        return filename.contains("english") || filename.hasPrefix("asr4all-")
    }
    
    /// Returns true if `path` points to an ASR4ALL ONNX bundle directory.
    public static func isAsr4allBundle(at path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        let meta = (path as NSString).appendingPathComponent("metadata.json")
        let weights = (path as NSString).appendingPathComponent("asr4all.onnx.data")
        return FileManager.default.fileExists(atPath: meta) && FileManager.default.fileExists(atPath: weights)
    }
    
    /// Checks whether a known model (single .bin or multi-file ASR4ALL bundle) is completely installed at `path`.
    public static func isModelInstalled(_ model: ModelInfo, at path: String) -> Bool {
        switch model.engine {
        case .whisper:
            return isRegularFile(atPath: path)
        case .asr4all:
            return isAsr4allBundle(at: path) && model.bundleFiles.allSatisfy {
                FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent($0.relativePath))
            }
        }
    }

    /// True if `path` exists and is not a directory.
    static func isRegularFile(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// True if `path` is a usable model of unknown name: a regular file or an ASR4ALL bundle directory.
    static func isUsableModelPath(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue || isAsr4allBundle(at: path)
    }

    /// Path traversal sanitization: rejects names containing relative dots or relative sub-paths.
    static func isPathTraversal(_ name: String) -> Bool {
        return name.contains("..") || (name.contains("/") && !name.hasPrefix("/"))
    }

    /// A last path component that can safely be looked up in the model directories.
    static func isLookupableName(_ safeName: String) -> Bool {
        return !safeName.isEmpty && safeName != "." && safeName != ".."
    }

    /// True for a language code that asks for a non-English model ("en", "auto", empty or nil do not).
    static func isNonEnglishLanguage(_ language: String?) -> Bool {
        guard let lang = language?.lowercased() else { return false }
        return !lang.isEmpty && lang != "en" && lang != "auto"
    }

    static let nonEnglishFallbackOrder = [
        "voice-input-multilingual-74.bin",
        "voice-input-multilingual-244.bin",
        "asr4all-s",
        "asr4all-m",
        "asr4all-l"
    ]

    static let englishFallbackOrder = [
        "asr4all-s",
        "asr4all-m",
        "asr4all-l",
        "asr4all-s-plus",
        "asr4all-m-plus",
        "asr4all-l-plus",
        "voice-input-multilingual-74.bin",
        "voice-input-multilingual-244.bin"
    ]

    /// Order in which installed models are tried when the requested one is not on disk.
    static func fallbackModelOrder(language: String?) -> [String] {
        return isNonEnglishLanguage(language) ? nonEnglishFallbackOrder : englishFallbackOrder
    }

    /// Returns the first non-nil `transform` result, in order, without evaluating later items.
    static func firstNonNil(_ items: [String], _ transform: (String) -> String?) -> String? {
        for item in items {
            if let value = transform(item) {
                return value
            }
        }
        return nil
    }

    /// Resolves the absolute path for a model file name or returns a standard fallback.
    public static func resolveModelPath(named name: String = "asr4all-s", language: String? = nil) -> String? {
        guard !isPathTraversal(name) else { return nil }
        // 1. Direct path or exact name lookup; 2. installed fallbacks; 3. anything usable in the XDG directory.
        return resolveExactModel(named: name)
            ?? firstNonNil(fallbackModelOrder(language: language)) { findModelOnDisk(named: $0) }
            ?? firstModelInDirectory(xdgModelsDirectory)
    }

    /// Step 1 of `resolveModelPath`: an absolute path to a usable model, or the model's own name on disk.
    static func resolveExactModel(named name: String) -> String? {
        if name.hasPrefix("/") && isUsableModelPath(name) {
            return name
        }
        let safeName = URL(fileURLWithPath: name).lastPathComponent
        guard isLookupableName(safeName) else { return nil }
        return findModelOnDisk(named: safeName)
    }

    /// Step 3 of `resolveModelPath`: the first (sorted, non-hidden) `.bin` model or ASR4ALL bundle in `dir`.
    static func firstModelInDirectory(_ dir: URL) -> String? {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let visible = contents.sorted().filter { !$0.hasPrefix(".") }
        return firstNonNil(visible) { directoryModelCandidate(in: dir, file: $0) }
    }

    /// The full path of `file` in `dir` if it is an existing `.bin` model or an ASR4ALL bundle.
    static func directoryModelCandidate(in dir: URL, file: String) -> String? {
        let fullPath = dir.appendingPathComponent(file).path
        let isBinModel = file.hasSuffix(".bin") && FileManager.default.fileExists(atPath: fullPath)
        return (isBinModel || isAsr4allBundle(at: fullPath)) ? fullPath : nil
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
    
    /// Locations searched for a model named `safeName`, in priority order.
    static func modelSearchCandidates(for safeName: String) -> [String] {
        let candidateList: [String?] = [
            // 1. XDG Models Directory (~/.local/share/voiceboy/models)
            xdgModelsDirectory.appendingPathComponent(safeName).path,
            // 2. Bundle Resources
            Bundle.main.path(forResource: (safeName as NSString).deletingPathExtension, ofType: (safeName as NSString).pathExtension),
            Bundle.main.resourceURL?.appendingPathComponent(safeName).path,
            Bundle.main.resourceURL?.appendingPathComponent("models/\(safeName)").path,
            // 3. Fallback for CLI development in repo
            URL(fileURLWithPath: "models/\(safeName)").path,
            URL(fileURLWithPath: safeName).path,
            // 4. Relative to binary
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("models/\(safeName)").path,
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("../Resources/models/\(safeName)").path
        ]
        return candidateList.compactMap { $0 }
    }

    /// A known model must be completely installed; an unknown name only has to be a usable file or bundle.
    static func isCandidateInstalled(_ path: String, known: ModelInfo?) -> Bool {
        guard let known = known else { return isUsableModelPath(path) }
        return isModelInstalled(known, at: path)
    }

    public static func findModelOnDisk(named safeName: String) -> String? {
        let known = knownModels.first(where: { $0.filename == safeName })
        return firstNonNil(modelSearchCandidates(for: safeName)) { isCandidateInstalled($0, known: known) ? $0 : nil }
    }

    // MARK: - Integrity Verification (Shared SHA-256 & Size Check)
    public static func computeSHA256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty {
                return false
            }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
    
    public static func verifyFileIntegrity(at url: URL, expectedSize: Int64, expectedSHA256: String) -> (isValid: Bool, error: String?) {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let fileSize = attrs[.size] as? Int64 else {
                return (false, "Could not determine file size for \(url.lastPathComponent)")
            }
            if fileSize != expectedSize {
                return (false, "Integrity check failed for \(url.lastPathComponent): file size mismatch (expected \(expectedSize) bytes, got \(fileSize) bytes)")
            }
            let computedSHA = try computeSHA256(of: url)
            if computedSHA.lowercased() != expectedSHA256.lowercased() {
                return (false, "Integrity check failed for \(url.lastPathComponent): SHA-256 checksum mismatch (expected \(expectedSHA256), got \(computedSHA))")
            }
            return (true, nil)
        } catch {
            return (false, "Integrity check failed for \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
    
    /// Identity of a file on disk; any write, replace, or rename-over changes at least one field.
    private struct FileIdentity: Hashable {
        let dev: Int32
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let expectedSHA256: String
    }

    private static let verifiedFilesLock = NSLock()
    private static var verifiedFiles: [String: FileIdentity] = [:]

    private static func _fileIdentity(of url: URL, expectedSHA256: String) -> FileIdentity? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileIdentity(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            expectedSHA256: expectedSHA256.lowercased()
        )
    }

    /// Verifies a model file, skipping the full SHA-256 when this exact file (same inode, size, mtime, ctime)
    /// already passed in this process. Only successes are cached.
    static func _verifyFileIntegrityMemoized(at url: URL, expectedSize: Int64, expectedSHA256: String) -> (isValid: Bool, error: String?) {
        let key = url.standardizedFileURL.path
        let before = _fileIdentity(of: url, expectedSHA256: expectedSHA256)
        if _isVerifiedInCache(key: key, identity: before) {
            return (true, nil)
        }
        let result = verifyFileIntegrity(at: url, expectedSize: expectedSize, expectedSHA256: expectedSHA256)
        _recordVerification(key: key, isValid: result.isValid, before: before, url: url, expectedSHA256: expectedSHA256)
        return result
    }

    /// True when this exact file identity already passed verification in this process.
    private static func _isVerifiedInCache(key: String, identity: FileIdentity?) -> Bool {
        guard let identity = identity else { return false }
        verifiedFilesLock.lock()
        let cached = verifiedFiles[key]
        verifiedFilesLock.unlock()
        return cached == identity
    }

    /// Caches a success only if the file did not change during hashing; anything else evicts the entry.
    private static func _recordVerification(key: String, isValid: Bool, before: FileIdentity?, url: URL, expectedSHA256: String) {
        verifiedFilesLock.lock()
        if isValid, let before = before, _fileIdentity(of: url, expectedSHA256: expectedSHA256) == before {
            verifiedFiles[key] = before
        } else {
            verifiedFiles.removeValue(forKey: key)
        }
        verifiedFilesLock.unlock()
    }

    public static func verifyKnownModelIntegrityIfMatched(at path: String) -> (isValid: Bool, error: String?) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard let model = knownModels.first(where: { $0.filename == name }) else {
            return (true, nil)
        }
        switch model.engine {
        case .whisper:
            return _verifyFileIntegrityMemoized(at: URL(fileURLWithPath: path), expectedSize: model.expectedSizeBytes, expectedSHA256: model.sha256)
        case .asr4all:
            return _verifyBundleIntegrity(of: model, at: path)
        }
    }

    /// Verifies every file of an ASR4ALL bundle, returning the first failure.
    private static func _verifyBundleIntegrity(of model: ModelInfo, at path: String) -> (isValid: Bool, error: String?) {
        let baseURL = URL(fileURLWithPath: path, isDirectory: true)
        for file in model.bundleFiles {
            let fileURL = baseURL.appendingPathComponent(file.relativePath)
            let check = _verifyFileIntegrityMemoized(at: fileURL, expectedSize: file.expectedSizeBytes, expectedSHA256: file.sha256)
            if !check.isValid {
                return check
            }
        }
        return (true, nil)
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

    // MARK: - Pure decision helpers (engine-independent, unit-tested)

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

    // MARK: - Model loading

    /// Checks that a whisper model file exists and, when its name is known, matches its size and SHA-256.
    static func validateWhisperModel(at path: String) throws {
        try _throwIf(!FileManager.default.fileExists(atPath: path), TranscriberError.modelNotFound(path))
        try requireIntegrity(verifyKnownModelIntegrityIfMatched(at: path), fallback: "Model integrity check failed")
    }

    /// Checks that `path` is an ASR4ALL bundle and, when its name is known, that every file is intact.
    static func validateAsr4allBundle(at path: String) throws {
        try _throwIf(!isAsr4allBundle(at: path), TranscriberError.modelNotFound(path))
        try requireIntegrity(verifyKnownModelIntegrityIfMatched(at: path), fallback: "ASR4ALL bundle integrity check failed")
    }

    private func _loadModelUnlocked(at path: String) throws {
        guard Self.needsModelLoad(hasContext: context != nil, currentPath: currentModelPath, requestedPath: path) else {
            return // Already loaded
        }
        _freeAllContextsUnlocked()
        try Self.validateWhisperModel(at: path)

        var cparams = whisper_context_default_params()
        cparams.use_gpu = false
        cparams.flash_attn = false

        self.context = try Self._require(
            whisper_init_from_file_with_params(path, cparams),
            orThrow: TranscriberError.contextInitializationFailed("whisper_init_from_file_with_params returned null for \(path)")
        )
        self.currentModelPath = path
    }

    private func _loadAsr4allUnlocked(at path: String, threads: Int32) throws {
        guard Self.needsModelLoad(hasContext: asr4allContext != nil, currentPath: currentAsr4allPath, requestedPath: path) else {
            return
        }
        _freeAllContextsUnlocked()
        try Self.validateAsr4allBundle(at: path)

        var errBuf = [CChar](repeating: 0, count: 512)
        let created = asr4all_init(path, threads, &errBuf, errBuf.count)
        let newCtx = try Self._require(
            created,
            orThrow: TranscriberError.contextInitializationFailed(Self.nativeErrorMessage(errBuf, fallback: "asr4all_init failed for \(path)"))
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
        return try Self._require(asr4allContext, orThrow: TranscriberError.contextInitializationFailed("No active ASR4ALL context"))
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

    private static func _cleanAsr4allText(_ recognized: String) -> String {
        return recognized
            .replacingOccurrences(of: "\u{FFFD}", with: "")
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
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
            try Self._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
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
            let activeModelPath = try Self.selectModelPath(
                requested: modelPath,
                loadedWhisper: self.currentModelPath,
                loadedAsr4all: self.currentAsr4allPath,
                detect: { AudioTranscriber.resolveModelPath() }
            )
            try Self._throwIf(audioData.samples.isEmpty, TranscriberError.emptyAudio)
            // Issue 8: pure digital silence (e.g. a muted input) holds no speech, and whisper hallucinates
            // words such as "you" on all-zero input, so it is reported as silence without running inference.
            if Self.isDigitalSilence(audioData.samples) {
                return Self.makeResult(
                    text: "",
                    originalDurationSec: audioData.originalDurationSec,
                    trimmedDurationSec: audioData.trimmedDurationSec,
                    elapsedMs: 0,
                    audioContextSize: 0,
                    modelPath: activeModelPath
                )
            }
            let samples = AudioTranscriber.normalizeGain(audioData.samples)
            let threads = Self.inferenceThreadCount

            if AudioTranscriber.isAsr4allBundle(at: activeModelPath) {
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

    /// Whisper decoding parameters: greedy, no translation/printing, single context, non-speech suppressed.
    private static func _whisperParams(threads: Int32, window: (audioContext: Int32, singleSegment: Bool)) -> whisper_full_params {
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

    /// Frees a context left corrupted by an aborted or failed whisper_full so the next call re-initializes it.
    private func _handleWhisperStatus(_ status: Int32) throws {
        guard Self.whisperFailed(aborted: self.isAborted, status: status) else { return }
        _freeWhisperContextUnlocked()
        throw Self.whisperFailureError(aborted: self.isAborted, status: status)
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
        let ctx = try Self._require(context, orThrow: TranscriberError.contextInitializationFailed("No active context"))

        let window = AudioTranscriber.whisperWindow(sampleCount: samples.count, useDynamicContext: useDynamicContext)
        var wparams = Self._whisperParams(threads: threads, window: window)

        // Issue 5 Fix: Hook ggml_abort_callback with atomic reads to enable instant race-free cancellation
        try Self._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
        wparams.abort_callback = { userData in
            guard let ptr = userData?.assumingMemoryBound(to: Int32.self) else { return false }
            return asr4all_atomic_load_i32(ptr) != 0
        }
        wparams.abort_callback_user_data = UnsafeMutableRawPointer(self.abortFlagPtr)

        let start = DispatchTime.now()
        let status: Int32 = Self.whisperLanguageCode(language).withCString { langPtr in
            wparams.language = langPtr
            return samples.withUnsafeBufferPointer { buf in
                whisper_full(ctx, wparams, buf.baseAddress, Int32(buf.count))
            }
        }
        let elapsedMs = Self._elapsedMs(since: start)
        try _handleWhisperStatus(status)

        // Concatenate raw bytes across segments before decoding so multi-byte UTF-8
        // characters split across segment boundaries are reassembled correctly.
        let recognizedBytes = (0..<whisper_full_n_segments(ctx)).flatMap { i in
            Self.segmentBytes(whisper_full_get_segment_text(ctx, i))
        }
        let recognized = String(decoding: recognizedBytes, as: UTF8.self)

        return Self.makeResult(
            text: Self._cleanWhisperText(recognized),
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
        try Self._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)
        let ctx = try self._ensureAsr4allContextUnlocked(modelPath: modelPath, threads: threads)
        try Self._throwIf(self.isAborted, TranscriberError.transcriptionCancelled)

        let tierName = Self.asr4allTierName(sampleCount: samples.count, useDynamicContext: useDynamicContext)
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
        let elapsedMs = Self._elapsedMs(since: start)
        let cleanText = try self._decodeAsr4allResult(rc: rc, outTextPtr: outTextPtr)

        return Self.makeResult(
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
        return try Self.interpretAsr4allResult(rc: rc, aborted: aborted, recognized: recognized)
    }

    private func _ensureActiveStreamLocked(
        modelPath: String,
        tierName: String,
        restart: Bool,
        threads: Int32
    ) throws -> OpaquePointer {
        let ctx = try self._ensureAsr4allContextUnlocked(modelPath: modelPath, threads: threads)
        guard Self.shouldRestartStream(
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
        let stream = try Self._require(
            begun,
            orThrow: TranscriberError.contextInitializationFailed(Self.nativeErrorMessage(errBuf, fallback: "asr4all_stream_begin failed"))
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
                threads: Self.inferenceThreadCount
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
                threads: Self.inferenceThreadCount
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
            let elapsedMs = Self._elapsedMs(since: start)
            let cleanText = try self._decodeAsr4allResult(rc: finishRc, outTextPtr: finishTextPtr)

            return Self.makeResult(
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
