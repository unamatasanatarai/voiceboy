import Foundation
import Cocoa
import AVFoundation

// CRAP-driven tests for: AudioTranscriber.swift, AudioLoader.swift
extension VoiceBoyTests {
    static func runTranscriberTests() {
        print("\n[Transcriber] CRAP coverage tests...")
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceboy-transcriber-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        testTranscriberDurationFormatting()
        testTranscriberErrorDescriptions()
        testTranscriberPurePathHelpers()
        testTranscriberModelDiscovery(tmp)
        testTranscriberIntegrityAndValidation(tmp)
        testTranscriberDecisionHelpers()
        testTranscriberResultHelpers()
        testTranscriberInstanceFailurePaths(tmp)
        testAudioLoaderFileLoading(tmp)
        testAudioLoaderConversionHelpers()
        testAudioLoaderSilenceHelpers()
    }

    // MARK: - Helpers

    /// Runs `body`, returning the thrown error (nil when it did not throw).
    private static func transcriberCaught(_ body: () throws -> Void) -> Error? {
        do {
            try body()
            return nil
        } catch {
            return error
        }
    }

    private static func isCancelled(_ error: Error?) -> Bool {
        if case .transcriptionCancelled? = error as? TranscriberError { return true }
        return false
    }

    private static func isModelNotFound(_ error: Error?) -> Bool {
        if case .modelNotFound? = error as? TranscriberError { return true }
        return false
    }

    private static func initFailureMessage(_ error: Error?) -> String? {
        if case .contextInitializationFailed(let msg)? = error as? TranscriberError { return msg }
        return nil
    }

    @discardableResult
    private static func makeFile(_ url: URL, _ contents: String = "x") -> URL {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(contents.utf8))
        return url
    }

    /// A directory that passes `isAsr4allBundle` but holds an unparseable metadata.json.
    private static func makeFakeBundle(_ url: URL, extraFiles: [String] = []) -> URL {
        makeFile(url.appendingPathComponent("metadata.json"), "not json")
        makeFile(url.appendingPathComponent("asr4all.onnx.data"), "garbage")
        for name in extraFiles {
            makeFile(url.appendingPathComponent(name))
        }
        return url
    }

    // MARK: - TranscriptionResult formatting

    static func testTranscriberDurationFormatting() {
        let f = TranscriptionResult.formatHumanDuration
        assert(f(.nan) == "0s", "NaN duration formats as 0s")
        assert(f(.infinity) == "0s", "Infinite duration formats as 0s")
        assert(f(-1) == "0s", "Negative duration formats as 0s")
        assert(f(0) == "0ms", "Zero duration formats as 0ms")
        assert(f(0.1234) == "123ms", "Sub-second duration formats in ms")
        assert(f(14.2) == "14.2s", "Sub-minute duration formats with one decimal")
        assert(f(60) == "1m", "Whole minute drops seconds")
        assert(f(84) == "1m 24s", "Minutes and seconds")
        assert(f(7200) == "2h", "Whole hour drops minutes")
        assert(f(8100) == "2h 15m", "Hours and minutes")
        assert(TranscriptionResult._joinUnits(3, "h", 0, "m") == "3h", "joinUnits drops zero minor unit")
        assert(TranscriptionResult._joinUnits(3, "h", 1, "m") == "3h 1m", "joinUnits keeps non-zero minor unit")

        let l = TranscriptionResult.formatHumanLatency
        assert(l(.nan) == "0ms" && l(-5) == "0ms" && l(.infinity) == "0ms", "Invalid latency formats as 0ms")
        assert(l(142) == "142ms", "Sub-second latency in ms")
        assert(l(1240) == "1.24s", "Latency over a second in seconds")
        let r = TranscriptionResult(text: "t", originalDurationSec: 84, processedDurationSec: 14.2, inferenceDurationMs: 1240,
                                    realTimeFactor: 0.5, audioContextSize: 64, modelPath: "/m", modelName: "m", isSilence: false)
        assert(r.humanReadableDuration == "1m 24s" && r.humanReadableProcessedDuration == "14.2s" && r.humanReadableLatency == "1.24s", "Result accessors format")
        assert(r.summary.contains("2.0x faster than real-time") && r.summary.contains("Context: 64"), "Summary includes speed-up and context")
        let r0 = TranscriptionResult(text: "", originalDurationSec: 0, processedDurationSec: 0, inferenceDurationMs: 0,
                                     realTimeFactor: 0, audioContextSize: 0, modelPath: "/m", modelName: "m", isSilence: true)
        assert(r0.summary.contains("(N/A)"), "Summary without RTF says N/A")
    }

    // MARK: - Error descriptions

    static func testTranscriberErrorDescriptions() {
        let transcriberCases: [(TranscriberError, String)] = [
            (.modelNotFound("/m"), "Whisper model not found at: /m"),
            (.contextInitializationFailed("boom"), "Failed to initialize Whisper engine context: boom"),
            (.transcriptionFailed(7), "Transcription engine returned error code 7"),
            (.transcriptionCancelled, "Transcription was cancelled by user"),
            (.emptyAudio, "Provided audio stream contains no valid samples")
        ]
        for (error, expected) in transcriberCases {
            assert(error.errorDescription == expected, "TranscriberError description: \(expected)")
        }
        let loaderCases: [(AudioLoaderError, String)] = [
            (.fileNotFound("/a.wav"), "Audio file not found: /a.wav"),
            (.unsupportedFormat("bad"), "Unsupported audio format: bad"),
            (.conversionFailed("oops"), "Failed to convert audio to 16kHz mono PCM: oops")
        ]
        for (error, expected) in loaderCases {
            assert(error.errorDescription == expected, "AudioLoaderError description: \(expected)")
        }
    }

    // MARK: - Path and language helpers

    static func testTranscriberPurePathHelpers() {
        assert(AudioTranscriber.isPathTraversal("../x"), "'..' is traversal")
        assert(AudioTranscriber.isPathTraversal("a/b"), "Relative sub-path is traversal")
        assert(!AudioTranscriber.isPathTraversal("/abs/model.bin"), "Absolute path is not traversal")
        assert(!AudioTranscriber.isPathTraversal("asr4all-s"), "Plain name is not traversal")

        assert(!AudioTranscriber.isLookupableName(""), "Empty name is not lookupable")
        assert(!AudioTranscriber.isLookupableName("."), "'.' is not lookupable")
        assert(!AudioTranscriber.isLookupableName(".."), "'..' is not lookupable")
        assert(AudioTranscriber.isLookupableName("model.bin"), "Plain name is lookupable")

        assert(!AudioTranscriber.isNonEnglishLanguage(nil), "nil language is English")
        assert(!AudioTranscriber.isNonEnglishLanguage(""), "Empty language is English")
        assert(!AudioTranscriber.isNonEnglishLanguage("EN"), "EN is English")
        assert(!AudioTranscriber.isNonEnglishLanguage("Auto"), "auto is English")
        assert(AudioTranscriber.isNonEnglishLanguage("pl"), "pl is non-English")

        assert(AudioTranscriber.fallbackModelOrder(language: "pl").first == "voice-input-multilingual-74.bin", "Non-English fallback starts multilingual")
        assert(AudioTranscriber.fallbackModelOrder(language: nil).first == "asr4all-s", "English fallback starts ASR4ALL")
        assert(AudioTranscriber.fallbackModelOrder(language: "en").count == 8, "English fallback lists 8 models")

        var calls: [String] = []
        let found = AudioTranscriber.firstNonNil(["a", "b", "c"]) { item in
            calls.append(item)
            return item == "b" ? "B" : nil
        }
        assert(found == "B" && calls == ["a", "b"], "firstNonNil stops at the first hit")
        assert(AudioTranscriber.firstNonNil([]) { $0 } == nil, "firstNonNil of nothing is nil")
        assert(AudioTranscriber.firstNonNil(["x"]) { _ in nil } == nil, "firstNonNil without hits is nil")

        assert(AudioTranscriber.isEnglishOnlyModel("asr4all-s"), "Known ASR4ALL model is English-only")
        assert(!AudioTranscriber.isEnglishOnlyModel("voice-input-multilingual-74.bin"), "Known multilingual model is not English-only")
        assert(AudioTranscriber.isEnglishOnlyModel("custom-english.bin"), "Unknown english-named model is English-only")
        assert(AudioTranscriber.isEnglishOnlyModel("asr4all-custom"), "Unknown asr4all- model is English-only")
        assert(!AudioTranscriber.isEnglishOnlyModel("custom.bin"), "Unknown plain model is not English-only")

        let shortWindow = AudioTranscriber.whisperWindow(sampleCount: 16000, useDynamicContext: true)
        assert(shortWindow.audioContext == 82 && shortWindow.singleSegment, "1 s dynamic window is 50+32 frames, single segment")
        assert(AudioTranscriber.whisperWindow(sampleCount: 160, useDynamicContext: true).audioContext == 64, "Tiny clip window floors at 64")
        let fixedWindow = AudioTranscriber.whisperWindow(sampleCount: 16000, useDynamicContext: false)
        assert(fixedWindow.audioContext == 0 && fixedWindow.singleSegment, "Fixed context uses full window")
        let longWindow = AudioTranscriber.whisperWindow(sampleCount: 16000 * 31, useDynamicContext: true)
        assert(longWindow.audioContext == 0 && !longWindow.singleSegment, "Long clip uses full multi-segment window")

        assert(AudioTranscriber.resolveModelPath(named: "../../etc/passwd") == nil, "Traversal is rejected")
        assert(AudioTranscriber.resolveExactModel(named: "/nonexistent-voiceboy-dir/.") == nil, "Unlookupable '.' component resolves to nil")
        assert(AudioTranscriber.resolveExactModel(named: "voiceboy-no-such-model-\(UUID().uuidString)") == nil, "Unknown missing name has no exact match")
        let anyModel = AudioTranscriber.resolveModelPath(named: "voiceboy-no-such-model-\(UUID().uuidString)", language: "pl")
        assert(anyModel == nil || FileManager.default.fileExists(atPath: anyModel!), "Fallback resolution returns nil or an existing model")
    }

    // MARK: - Model discovery on disk

    static func testTranscriberModelDiscovery(_ tmp: URL) {
        let root = tmp.appendingPathComponent("discovery", isDirectory: true)
        let file = makeFile(root.appendingPathComponent("custom.bin"))
        let plainDir = root.appendingPathComponent("plain", isDirectory: true)
        try? FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)
        let bundle = makeFakeBundle(root.appendingPathComponent("bundle", isDirectory: true))
        let missing = root.appendingPathComponent("missing.bin").path

        assert(AudioTranscriber.isRegularFile(atPath: file.path), "Regular file detected")
        assert(!AudioTranscriber.isRegularFile(atPath: plainDir.path), "Directory is not a regular file")
        assert(!AudioTranscriber.isRegularFile(atPath: missing), "Missing path is not a regular file")

        assert(AudioTranscriber.isUsableModelPath(file.path), "Regular file is a usable model")
        assert(AudioTranscriber.isUsableModelPath(bundle.path), "Bundle dir is a usable model")
        assert(!AudioTranscriber.isUsableModelPath(plainDir.path), "Plain dir is not a usable model")
        assert(!AudioTranscriber.isUsableModelPath(missing), "Missing path is not a usable model")

        guard let whisperModel = AudioTranscriber.knownModels.first(where: { $0.engine == .whisper }),
              let asrModel = AudioTranscriber.knownModels.first(where: { $0.filename == "asr4all-s" }) else {
            assert(false, "Known model catalogue has whisper and asr4all-s entries")
            return
        }
        assert(AudioTranscriber.isModelInstalled(whisperModel, at: file.path), "Whisper model installed as a file")
        assert(!AudioTranscriber.isModelInstalled(whisperModel, at: plainDir.path), "Whisper model not installed as a dir")
        assert(!AudioTranscriber.isModelInstalled(asrModel, at: plainDir.path), "ASR4ALL model needs a bundle")
        assert(!AudioTranscriber.isModelInstalled(asrModel, at: bundle.path), "ASR4ALL bundle missing files is incomplete")
        let complete = makeFakeBundle(root.appendingPathComponent("complete", isDirectory: true),
                                      extraFiles: asrModel.bundleFiles.map { $0.relativePath })
        assert(AudioTranscriber.isModelInstalled(asrModel, at: complete.path), "ASR4ALL bundle with every file is installed")

        assert(AudioTranscriber.isCandidateInstalled(file.path, known: nil), "Unknown candidate file accepted")
        assert(!AudioTranscriber.isCandidateInstalled(plainDir.path, known: nil), "Unknown candidate dir rejected")
        assert(!AudioTranscriber.isCandidateInstalled(plainDir.path, known: asrModel), "Known candidate must be installed")

        assert(AudioTranscriber.resolveExactModel(named: file.path) == file.path, "Absolute file path resolves to itself")
        assert(AudioTranscriber.resolveModelPath(named: bundle.path) == bundle.path, "Absolute bundle path resolves to itself")
        assert(AudioTranscriber.findModelOnDisk(named: file.path) == file.path, "Absolute unknown name is found via its own path")
        assert(AudioTranscriber.modelSearchCandidates(for: "m.bin").count >= 5, "Search candidates cover several locations")

        // Step 3 directory scan.
        let scan = root.appendingPathComponent("scan", isDirectory: true)
        makeFile(scan.appendingPathComponent(".hidden.bin"))
        makeFile(scan.appendingPathComponent("a-notes.txt"))
        makeFile(scan.appendingPathComponent("b-model.bin"))
        assert(AudioTranscriber.firstModelInDirectory(scan) == scan.appendingPathComponent("b-model.bin").path, "Directory scan finds first visible .bin")
        let bundleScan = root.appendingPathComponent("bundlescan", isDirectory: true)
        _ = makeFakeBundle(bundleScan.appendingPathComponent("my-bundle", isDirectory: true))
        assert(AudioTranscriber.firstModelInDirectory(bundleScan) == bundleScan.appendingPathComponent("my-bundle").path, "Directory scan finds bundle")
        assert(AudioTranscriber.firstModelInDirectory(plainDir) == nil, "Empty directory has no model")
        assert(AudioTranscriber.firstModelInDirectory(root.appendingPathComponent("nope")) == nil, "Missing directory has no model")
        assert(AudioTranscriber.directoryModelCandidate(in: scan, file: "a-notes.txt") == nil, "Non-model file is not a candidate")
        assert(AudioTranscriber.directoryModelCandidate(in: scan, file: "gone.bin") == nil, "Missing .bin is not a candidate")
    }

    // MARK: - Integrity and model validation

    static func testTranscriberIntegrityAndValidation(_ tmp: URL) {
        let root = tmp.appendingPathComponent("integrity", isDirectory: true)
        let unknown = makeFile(root.appendingPathComponent("unknown-model.bin"))
        let fakeKnownWhisper = makeFile(root.appendingPathComponent("voice-input-multilingual-74.bin"), "tiny")
        let fakeKnownBundle = makeFakeBundle(root.appendingPathComponent("asr4all-s", isDirectory: true))

        assert(AudioTranscriber.verifyKnownModelIntegrityIfMatched(at: unknown.path).isValid, "Unknown model name skips integrity check")
        let whisperCheck = AudioTranscriber.verifyKnownModelIntegrityIfMatched(at: fakeKnownWhisper.path)
        assert(!whisperCheck.isValid && whisperCheck.error?.contains("size mismatch") == true, "Truncated known whisper model fails size check")
        assert(!AudioTranscriber.verifyKnownModelIntegrityIfMatched(at: fakeKnownBundle.path).isValid, "Corrupt known bundle fails integrity")

        assert(isModelNotFound(transcriberCaught { try AudioTranscriber.validateWhisperModel(at: root.appendingPathComponent("none.bin").path) }), "Missing whisper model is modelNotFound")
        assert(transcriberCaught { try AudioTranscriber.validateWhisperModel(at: unknown.path) } == nil, "Unknown whisper file passes validation")
        assert(initFailureMessage(transcriberCaught { try AudioTranscriber.validateWhisperModel(at: fakeKnownWhisper.path) })?.contains("size mismatch") == true, "Corrupt known whisper model fails validation")

        assert(isModelNotFound(transcriberCaught { try AudioTranscriber.validateAsr4allBundle(at: unknown.path) }), "File is not an ASR4ALL bundle")
        let unknownBundle = makeFakeBundle(root.appendingPathComponent("other-bundle", isDirectory: true))
        assert(transcriberCaught { try AudioTranscriber.validateAsr4allBundle(at: unknownBundle.path) } == nil, "Unknown bundle passes validation")
        assert(initFailureMessage(transcriberCaught { try AudioTranscriber.validateAsr4allBundle(at: fakeKnownBundle.path) }) != nil, "Corrupt known bundle fails validation")

        // Memoized verification: a matching file passes, then hits the cache; a changed file is re-hashed and rejected.
        let memo = makeFile(root.appendingPathComponent("memo.bin"), "memoized contents")
        if let sha = try? AudioTranscriber.computeSHA256(of: memo) {
            let size = Int64("memoized contents".utf8.count)
            assert(AudioTranscriber._verifyFileIntegrityMemoized(at: memo, expectedSize: size, expectedSHA256: sha).isValid, "Matching file verifies")
            assert(AudioTranscriber._verifyFileIntegrityMemoized(at: memo, expectedSize: size, expectedSHA256: sha).isValid, "Cached file verifies again")
            makeFile(memo, "changed contents!")
            assert(!AudioTranscriber._verifyFileIntegrityMemoized(at: memo, expectedSize: size, expectedSHA256: sha).isValid, "Changed file fails verification")
        } else {
            assert(false, "SHA-256 of test file computed")
        }
        assert(!AudioTranscriber._verifyFileIntegrityMemoized(at: root.appendingPathComponent("absent.bin"), expectedSize: 1, expectedSHA256: "00").isValid, "Missing file fails verification")

        assert(transcriberCaught { try AudioTranscriber.requireIntegrity((true, nil), fallback: "f") } == nil, "Valid integrity passes")
        assert(initFailureMessage(transcriberCaught { try AudioTranscriber.requireIntegrity((false, "bad"), fallback: "f") }) == "bad", "Integrity error message is kept")
        assert(initFailureMessage(transcriberCaught { try AudioTranscriber.requireIntegrity((false, nil), fallback: "f") }) == "f", "Missing integrity message uses fallback")
    }

    // MARK: - Engine decision helpers

    static func testTranscriberDecisionHelpers() {
        assert((try? AudioTranscriber._require(5, orThrow: TranscriberError.emptyAudio)) == 5, "require passes a value through")
        assert(transcriberCaught { _ = try AudioTranscriber._require(Int?.none, orThrow: TranscriberError.emptyAudio) } != nil, "require throws for nil")
        assert(transcriberCaught { try AudioTranscriber._throwIf(false, TranscriberError.emptyAudio) } == nil, "throwIf(false) passes")
        assert(transcriberCaught { try AudioTranscriber._throwIf(true, TranscriberError.emptyAudio) } != nil, "throwIf(true) throws")

        assert(AudioTranscriber.needsModelLoad(hasContext: false, currentPath: "/a", requestedPath: "/a"), "No context needs load")
        assert(AudioTranscriber.needsModelLoad(hasContext: true, currentPath: "/a", requestedPath: "/b"), "Other model needs load")
        assert(!AudioTranscriber.needsModelLoad(hasContext: true, currentPath: "/a", requestedPath: "/a"), "Same model is reused")

        assert(AudioTranscriber.shouldRestartStream(restart: true, hasStream: true, activePath: "/a", requestedPath: "/a"), "Explicit restart")
        assert(AudioTranscriber.shouldRestartStream(restart: false, hasStream: false, activePath: "/a", requestedPath: "/a"), "No stream restarts")
        assert(AudioTranscriber.shouldRestartStream(restart: false, hasStream: true, activePath: "/b", requestedPath: "/a"), "Stream of another model restarts")
        assert(!AudioTranscriber.shouldRestartStream(restart: false, hasStream: true, activePath: "/a", requestedPath: "/a"), "Matching stream is reused")

        assert(AudioTranscriber.nativeErrorMessage([0, 0], fallback: "fb") == "fb", "Empty native error uses fallback")
        let abc: [CChar] = [97, 98, 99, 0, 0]
        assert(AudioTranscriber.nativeErrorMessage(abc, fallback: "fb") == "abc", "Native error message is read up to NUL")

        var detectCalls = 0
        let detect: () -> String? = { detectCalls += 1; return "/detected" }
        assert((try? AudioTranscriber.selectModelPath(requested: "/r", loadedWhisper: "/w", loadedAsr4all: "/a", detect: detect)) == "/r", "Requested path wins")
        assert((try? AudioTranscriber.selectModelPath(requested: nil, loadedWhisper: "/w", loadedAsr4all: "/a", detect: detect)) == "/w", "Loaded whisper path next")
        assert((try? AudioTranscriber.selectModelPath(requested: nil, loadedWhisper: nil, loadedAsr4all: "/a", detect: detect)) == "/a", "Loaded ASR4ALL path next")
        assert(detectCalls == 0, "Detection is skipped when a path is known")
        assert((try? AudioTranscriber.selectModelPath(requested: nil, loadedWhisper: nil, loadedAsr4all: nil, detect: detect)) == "/detected", "Detection is the last resort")
        assert(isModelNotFound(transcriberCaught { _ = try AudioTranscriber.selectModelPath(requested: nil, loadedWhisper: nil, loadedAsr4all: nil, detect: { nil }) }), "No model anywhere is modelNotFound")

        assert(AudioTranscriber.asr4allTierName(sampleCount: 40000, useDynamicContext: true) == "stream_c16r4", "2.5 s dynamic clip uses c16r4")
        assert(AudioTranscriber.asr4allTierName(sampleCount: 48000, useDynamicContext: true) == "stream_c32r8", "3 s dynamic clip uses c32r8")
        assert(AudioTranscriber.asr4allTierName(sampleCount: 1000, useDynamicContext: false) == "stream_c256r32", "Fixed context uses c256r32")

        assert(isCancelled(transcriberCaught { _ = try AudioTranscriber.interpretAsr4allResult(rc: 0, aborted: true, recognized: "x") }), "Abort maps to cancelled")
        assert(isCancelled(transcriberCaught { _ = try AudioTranscriber.interpretAsr4allResult(rc: -2, aborted: false, recognized: nil) }), "rc -2 maps to cancelled")
        if case .transcriptionFailed(let code)? = transcriberCaught({ _ = try AudioTranscriber.interpretAsr4allResult(rc: 3, aborted: false, recognized: nil) }) as? TranscriberError {
            assert(code == 3, "Other rc maps to transcriptionFailed(rc)")
        } else {
            assert(false, "Other rc maps to transcriptionFailed(rc)")
        }
        assert((try? AudioTranscriber.interpretAsr4allResult(rc: 0, aborted: false, recognized: nil)) == "", "No text decodes to empty")
        assert((try? AudioTranscriber.interpretAsr4allResult(rc: 0, aborted: false, recognized: "  hi \u{FFFD}  there \n")) == "hi there", "Text is cleaned")

        assert(AudioTranscriber.whisperFailed(aborted: true, status: 0), "Abort is a whisper failure")
        assert(AudioTranscriber.whisperFailed(aborted: false, status: 1), "Non-zero status is a whisper failure")
        assert(!AudioTranscriber.whisperFailed(aborted: false, status: 0), "Clean status is success")
        assert(isCancelled(AudioTranscriber.whisperFailureError(aborted: true, status: 1)), "Aborted whisper failure is cancellation")
        if case .transcriptionFailed(let code) = AudioTranscriber.whisperFailureError(aborted: false, status: 4) {
            assert(code == 4, "Whisper failure carries status")
        } else {
            assert(false, "Whisper failure carries status")
        }

        assert(AudioTranscriber.whisperLanguageCode("") == "auto", "Empty language detects")
        assert(AudioTranscriber.whisperLanguageCode("AUTO") == "auto", "AUTO detects")
        assert(AudioTranscriber.whisperLanguageCode("pl") == "pl", "Explicit language passes through")

        let threads = AudioTranscriber.inferenceThreadCount
        assert(threads >= 1 && threads <= 8, "Inference threads within 1...8")
    }

    // MARK: - Result helpers

    static func testTranscriberResultHelpers() {
        assert(AudioTranscriber.segmentBytes(nil).isEmpty, "Null segment has no bytes")
        let bytes = "zażółć".withCString { AudioTranscriber.segmentBytes($0) }
        assert(String(decoding: bytes, as: UTF8.self) == "zażółć", "Segment bytes round-trip UTF-8")

        assert(AudioTranscriber._cleanWhisperText(" [BLANK_AUDIO] ") == "", "Blank-audio annotation cleans to empty")
        assert(AudioTranscriber._cleanWhisperText(" hello  [noise] world\u{FFFD} ") == "hello world", "Annotations, U+FFFD and extra spaces removed")

        assert(AudioTranscriber.realTimeFactor(elapsedMs: 500, durationSec: 2) == 0.25, "RTF is inference time over duration")
        assert(AudioTranscriber.realTimeFactor(elapsedMs: 500, durationSec: 0) == 0, "RTF of zero-length clip is 0")
        assert(AudioTranscriber._elapsedMs(since: DispatchTime.now()) >= 0, "Elapsed time is non-negative")

        let result = AudioTranscriber.makeResult(text: "", originalDurationSec: 2, trimmedDurationSec: 1,
                                                 elapsedMs: 100, audioContextSize: 3, modelPath: "/m/model.bin")
        assert(result.isSilence && result.modelName == "model.bin", "Empty result is silence with model file name")
        assert(result.realTimeFactor == 0.05 && result.processedDurationSec == 1 && result.audioContextSize == 3, "Result fields carried over")
        let spoken = AudioTranscriber.makeResult(text: "hi", originalDurationSec: 1, trimmedDurationSec: 1,
                                                 elapsedMs: 10, audioContextSize: 0, modelPath: "/m")
        assert(!spoken.isSilence, "Non-empty result is not silence")
    }

    // MARK: - Instance failure paths (no real model needed)

    static func testTranscriberInstanceFailurePaths(_ tmp: URL) {
        let root = tmp.appendingPathComponent("instance", isDirectory: true)
        let bundle = makeFakeBundle(root.appendingPathComponent("fake-asr-bundle", isDirectory: true))
        let garbageBin = makeFile(root.appendingPathComponent("garbage-model.bin"), "definitely not a ggml model")
        let audio = AudioData(samples: [Float](repeating: 0.01, count: 1600), originalDurationSec: 0.1, trimmedDurationSec: 0.1)
        let empty = AudioData(samples: [], originalDurationSec: 0, trimmedDurationSec: 0)

        do {
            // Deinit with nothing loaded.
            _ = AudioTranscriber()
        }
        let t = AudioTranscriber()

        let asrError = transcriberCaught { _ = try t.transcribe(audioData: audio, modelPath: bundle.path) }
        assert(initFailureMessage(asrError)?.isEmpty == false, "Unparseable ASR4ALL bundle fails init with a native message")
        assert(isModelNotFound(transcriberCaught { _ = try t.transcribe(audioData: audio, modelPath: root.appendingPathComponent("none.bin").path) }), "Missing whisper model is modelNotFound")
        assert(initFailureMessage(transcriberCaught { _ = try t.transcribe(audioData: audio, modelPath: garbageBin.path) }) != nil, "Garbage whisper file fails init")
        if case .emptyAudio? = transcriberCaught({ _ = try t.transcribe(audioData: empty, modelPath: garbageBin.path) }) as? TranscriberError {
            assert(true, "Empty audio is rejected")
        } else {
            assert(false, "Empty audio is rejected")
        }
        // Issue 8: pure digital silence short-circuits to an empty silence result before any model is loaded.
        let digitalSilence = AudioData(samples: [Float](repeating: 0, count: 24000), originalDurationSec: 1.5, trimmedDurationSec: 1.4)
        do {
            let r = try t.transcribe(audioData: digitalSilence, modelPath: garbageBin.path)
            assert(r.isSilence && r.text.isEmpty && r.modelName == "garbage-model.bin", "Digital silence returns an empty silence result")
            assert(r.originalDurationSec == 1.5 && r.processedDurationSec == 1.4 && r.inferenceDurationMs == 0, "Silence result carries durations")
        } catch {
            assert(false, "Digital silence does not reach the engine: \(error)")
        }
        assert(AudioTranscriber.isDigitalSilence([0, 0, -0.0]), "All-zero samples are digital silence")
        assert(!AudioTranscriber.isDigitalSilence([0, 1e-7, 0]), "Any non-zero sample is signal")
        let autoError = transcriberCaught { _ = try t.transcribe(audioData: empty) }
        assert(autoError != nil, "Auto-detected model with empty audio still throws")

        t.abortCurrentTranscription()
        assert(isCancelled(transcriberCaught { _ = try t.transcribe(audioData: audio, modelPath: garbageBin.path) }), "Aborted transcriber rejects ungated work")
        t.resetAbort()

        let gen = t.currentGeneration
        t.advanceGenerationWithoutAbort()
        assert(isCancelled(transcriberCaught { _ = try t.transcribe(audioData: audio, modelPath: bundle.path, expectedGeneration: gen) }), "Stale generation rejected")
        let provider: (Int) -> [Float] = { _ in [Float](repeating: 0, count: 160) }
        assert(isCancelled(transcriberCaught {
            _ = try t.stepAsr4allStream(modelPath: bundle.path, restartStream: true, expectedGeneration: gen, sampleSliceProvider: provider)
        }), "Stale generation rejected by stream step")
        assert(isCancelled(transcriberCaught {
            _ = try t.finishAsr4allStream(modelPath: bundle.path, originalDurationSec: 1, trimmedDurationSec: 1,
                                          expectedGeneration: gen, sampleSliceProvider: provider)
        }), "Stale generation rejected by stream finish")

        let current = t.currentGeneration
        assert(initFailureMessage(transcriberCaught {
            _ = try t.stepAsr4allStream(modelPath: bundle.path, restartStream: false, expectedGeneration: current, sampleSliceProvider: provider)
        }) != nil, "Stream step on unparseable bundle fails init")
        assert(initFailureMessage(transcriberCaught {
            _ = try t.finishAsr4allStream(modelPath: bundle.path, originalDurationSec: 1, trimmedDurationSec: 1,
                                          expectedGeneration: current, sampleSliceProvider: provider)
        }) != nil, "Stream finish on unparseable bundle fails init")

        t.cancelAsr4allStreamAsync()
        // A queue.sync call afterwards drains the async cancellation.
        _ = transcriberCaught { _ = try t.transcribe(audioData: empty, modelPath: garbageBin.path) }
        assert(!t.isAborted, "Failure paths leave the abort flag clear")
    }

    // MARK: - AudioLoader file loading

    private static func writeSineWav(_ url: URL, sampleRate: Double, seconds: Double) -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else { return false }
        let frames = AVAudioFrameCount(sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let channel = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = frames
        let third = Int(frames) / 3
        for i in 0..<Int(frames) {
            // Silence, then a 440 Hz tone, then silence.
            channel[i] = (i >= third && i < 2 * third) ? 0.5 * sin(Float(i) * 2 * .pi * 440 / Float(sampleRate)) : 0
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
            return true
        } catch {
            return false
        }
    }

    static func testAudioLoaderFileLoading(_ tmp: URL) {
        let root = tmp.appendingPathComponent("loader", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        if case .fileNotFound? = transcriberCaught({ _ = try AudioLoader.loadAudio(from: root.appendingPathComponent("none.wav")) }) as? AudioLoaderError {
            assert(true, "Missing audio file is fileNotFound")
        } else {
            assert(false, "Missing audio file is fileNotFound")
        }
        let garbage = makeFile(root.appendingPathComponent("garbage.wav"), "not audio at all")
        if case .unsupportedFormat? = transcriberCaught({ _ = try AudioLoader.loadAudio(from: garbage) }) as? AudioLoaderError {
            assert(true, "Garbage audio file is unsupportedFormat")
        } else {
            assert(false, "Garbage audio file is unsupportedFormat")
        }

        let wav = root.appendingPathComponent("tone.wav")
        guard writeSineWav(wav, sampleRate: 44100, seconds: 1.5) else {
            assert(false, "Test WAV written")
            return
        }
        do {
            let raw = try AudioLoader.loadAudio(from: wav, trimSilence: false)
            assert(abs(raw.originalDurationSec - 1.5) < 0.01, "Original duration measured")
            assert(raw.sampleRate == 16000 && abs(Double(raw.samples.count) - 24000) < 600, "Resampled to 16 kHz")
            assert(raw.trimmedDurationSec == raw.originalDurationSec, "Untrimmed duration equals original")
            let trimmed = try AudioLoader.loadAudio(from: wav, trimSilence: true)
            assert(trimmed.samples.count < raw.samples.count, "Silence trimmed from tone file")
            assert(trimmed.trimmedDurationSec < trimmed.originalDurationSec, "Trimmed duration shorter")
        } catch {
            assert(false, "Valid WAV loads: \(error)")
        }

        if let file = try? AVAudioFile(forReading: wav) {
            let (none, status) = AudioLoader.readChunk(from: file, format: file.processingFormat, frames: 0)
            assert(none == nil || status == .endOfStream || status == .haveData, "Zero-frame read is handled")
            let (chunk, chunkStatus) = AudioLoader.readChunk(from: file, format: file.processingFormat, frames: 1024)
            assert(chunk != nil && chunkStatus == .haveData, "Chunk read has data")
        }
    }

    // MARK: - AudioLoader conversion helpers

    static func testAudioLoaderConversionHelpers() {
        assert(AudioLoader.inputStatus(forFramesRead: 0) == .endOfStream, "Zero frames ends the stream")
        assert(AudioLoader.inputStatus(forFramesRead: 5) == .haveData, "Frames read means data")

        assert(transcriberCaught { try AudioLoader.checkConversion(status: .haveData, error: nil) } == nil, "Clean conversion passes")
        let statusError = transcriberCaught { try AudioLoader.checkConversion(status: .error, error: nil) }
        assert(statusError?.localizedDescription.contains("Conversion ended in error status") == true, "Error status reported")
        let nsError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "converter exploded"])
        let reported = transcriberCaught { try AudioLoader.checkConversion(status: .haveData, error: nsError) }
        assert(reported?.localizedDescription.contains("converter exploded") == true, "Converter error reported")

        assert((try? AudioLoader._require(1, orThrow: AudioLoaderError.conversionFailed("x"))) == 1, "Loader require passes value")
        assert(transcriberCaught { _ = try AudioLoader._require(Int?.none, orThrow: AudioLoaderError.conversionFailed("x")) } != nil, "Loader require throws for nil")

        let samples = [Float](repeating: 0, count: 100)
        let kept = AudioLoader.makeAudioData(samples, originalDurationSec: 2, trimSilence: false, sampleRate: 16000)
        assert(kept.samples.count == 100 && kept.trimmedDurationSec == 2, "Untrimmed data keeps samples and duration")
        let short = AudioLoader.makeAudioData(samples, originalDurationSec: 2, trimSilence: true, sampleRate: 16000)
        assert(short.samples.count == 100 && short.originalDurationSec == 2, "Trimmed short data keeps samples")
    }

    // MARK: - AudioLoader silence helpers

    static func testAudioLoaderSilenceHelpers() {
        let window = 800
        let quiet = [Float](repeating: 0, count: window)
        let loud = [Float](repeating: 0.5, count: window)

        assert(AudioLoader.windowRms(loud, at: 0, windowSize: window) == 0.5, "RMS of constant signal")
        assert(AudioLoader.windowLevels(quiet + loud + [0.1], windowSize: window) == [0, 0.5], "Window levels skip partial tail")
        assert(AudioLoader.adaptiveThreshold(levels: [0, 0, 0], threshold: 0.008) == 0.002, "Threshold floor 0.002")
        assert(AudioLoader.adaptiveThreshold(levels: [1, 1], threshold: 0.008) == 0.008, "Threshold capped")

        let speech = quiet + quiet + quiet + loud + quiet + quiet + quiet
        assert(AudioLoader.firstLoudWindow(speech, windowSize: window, threshold: 0.1) == 3 * window, "First loud window")
        assert(AudioLoader.firstLoudWindow(quiet + quiet, windowSize: window, threshold: 0.1) == nil, "No loud window")
        assert(AudioLoader.lastLoudWindow(speech, windowSize: window, lowerBound: 0, threshold: 0.1) == 3 * window, "Last loud window")
        assert(AudioLoader.lastLoudWindow(quiet + quiet, windowSize: window, lowerBound: 0, threshold: 0.1) == nil, "No last loud window")
        assert(AudioLoader.speechStart(quiet + quiet, windowSize: window, sampleRate: 16000, threshold: 0.1) == 0, "No onset starts at 0")
        assert(AudioLoader.speechStart(speech, windowSize: window, sampleRate: 16000, threshold: 0.1) == 3 * window - 1600, "Onset has 100ms lead-in")
        assert(AudioLoader.speechEnd(quiet + quiet, windowSize: window, sampleRate: 16000, startIndex: 0, threshold: 0.1) == 2 * window, "No offset ends at count")
        assert(AudioLoader.speechEnd(speech, windowSize: window, sampleRate: 16000, startIndex: 0, threshold: 0.1) == speech.count, "Offset lead-out clamped to count")

        let (emptyOut, emptyDur) = AudioLoader.stripLeadingAndTrailingSilence(samples: [])
        assert(emptyOut.isEmpty && emptyDur == 0, "Empty input stays empty")
        let (shortOut, _) = AudioLoader.stripLeadingAndTrailingSilence(samples: loud)
        assert(shortOut.count == window, "Short input is not trimmed")
        let longQuiet = [Float](repeating: 0, count: 16000)
        let longSpeech = longQuiet + [Float](repeating: 0.5, count: 8000) + longQuiet
        let (trimmed, dur) = AudioLoader.stripLeadingAndTrailingSilence(samples: longSpeech)
        assert(trimmed.count == 1600 + 8000 + 4800 && abs(dur - 0.9) < 1e-9, "Speech trimmed with lead-in and lead-out")
        let (allQuiet, _) = AudioLoader.stripLeadingAndTrailingSilence(samples: longQuiet)
        assert(allQuiet.count == longQuiet.count, "Pure silence is returned whole")

        assert(AudioLoader.isValidSearchRange(count: 10, start: 0, end: 10), "Full range valid")
        assert(!AudioLoader.isValidSearchRange(count: 10, start: -1, end: 5), "Negative start invalid")
        assert(!AudioLoader.isValidSearchRange(count: 10, start: 0, end: 11), "End past count invalid")
        assert(!AudioLoader.isValidSearchRange(count: 10, start: 5, end: 5), "Empty range invalid")
        assert(AudioLoader.findSilenceSplitPoint(samples: loud, searchStart: 5, searchEnd: 1) == nil, "Invalid range has no split")
        let allLoud = [Float](repeating: 0.5, count: 4 * window)
        assert(AudioLoader.findSilenceSplitPoint(samples: allLoud, searchStart: 0, searchEnd: allLoud.count) == nil, "No pause in loud audio")
        let valley = loud + [Float](repeating: 0.005, count: window) + quiet + loud
        assert(AudioLoader.findSilenceSplitPoint(samples: valley, searchStart: 0, searchEnd: valley.count) == 2 * window + window / 2, "Quietest pause chosen")
    }
}
