import Foundation
import Cocoa
import AVFoundation

// CRAP-driven tests for: AppState.swift
// Everything here calls the extracted decision logic directly with prepared state, so coverage does
// not depend on the microphone or on how many 0.7 s live-timer ticks happen to fire.

/// Records what DockIcon.applyDockIconSetting asks of the application.
private final class FakeDockIconHost: DockIconHost {
    var policy: NSApplication.ActivationPolicy
    var setPolicies: [NSApplication.ActivationPolicy] = []
    var iconApplied = 0
    var activated = 0

    init(policy: NSApplication.ActivationPolicy) { self.policy = policy }

    func activationPolicy() -> NSApplication.ActivationPolicy { policy }
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        setPolicies.append(policy)
        self.policy = policy
    }
    func applyAppIcon() { iconApplied += 1 }
    func activateAndShowMainWindow() { activated += 1 }
}

private struct AppStateTestError: Error {}

extension VoiceBoyTests {
    static func runAppStateTests() {
        print("\n[AppState] CRAP coverage tests...")
        testAppStatePureHelpers()
        testAppStateSettingsRestoreHelpers()
        testAppStateDockIconSetting()
        testAppStateRecordingsDirectory()
        testAppStateStartRecordingDecisions()
        testAppStateSessionCallbacks()
        testAppStateLiveCycleGuards()
        testAppStateAsr4allLiveStep()
        testAppStateWhisperLiveStep()
        testAppStatePrefixStabilisation()
        testAppStateStopHandOff()
        testAppStateFinalPassDelivery()
        testAppStateWhisperFinalTranscript()
        testAppStateToggleRecording()
        testAppStateWhisperLiveStepWithRealModel()
        testAppStateDeviceChangeWhileRecording()
        AppState.shared.cancelRecording()
    }

    // MARK: - Helpers

    private static func fakeResult(_ text: String) -> TranscriptionResult {
        TranscriptionResult(
            text: text,
            originalDurationSec: 1.0,
            processedDurationSec: 1.0,
            inferenceDurationMs: 12.0,
            realTimeFactor: 0.012,
            audioContextSize: 0,
            modelPath: "/fake/model",
            modelName: "model",
            isSilence: text.isEmpty
        )
    }

    /// Runs every main-queue block posted so far: the main queue is FIFO, so once a sentinel block
    /// posted now has run, all blocks posted by the code under test before it have run too.
    private static func spinMainQueue(timeout: Double = 10) {
        var drained = false
        DispatchQueue.main.async { drained = true }
        let until = Date().addingTimeInterval(timeout)
        while !drained && Date() < until {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    /// Puts AppState.shared into a "recording" session without touching the microphone.
    @discardableResult
    private static func fakeLiveSession(_ appState: AppState) -> UUID {
        let id = UUID()
        appState.activeSessionID = id
        appState.isRecording = true
        appState.isTranscribingChunk = false
        return id
    }

    private static func resetSession(_ appState: AppState) {
        appState.cancelRecording()
        appState.activeSessionID = nil
        appState.isRecording = false
        appState.isTranscribingChunk = false
        appState.committedPrefixText = ""
        appState.committedSampleOffset = 0
        appState.lastTranscribedSampleCount = 0
        appState.usingIncrementalAsr4allStream = false
        appState.asr4allLiveStreamDisabled = false
        appState.asr4allStreamStartedForSession = false
        appState.liveText = ""
    }

    /// 7 s of loud tone with a silent valley around 4 s (the only quiet spot in the 3–5 s search range).
    private static func speechWithPause() -> [Float] {
        (0..<(16000 * 7)).map { i in
            (i >= 62400 && i < 65600) ? 0 : Float(sin(Double(i) * 0.05) * 0.5)
        }
    }

    // MARK: - Pure helpers

    static func testAppStatePureHelpers() {
        assert(!DictationRules.hasEnoughNewAudio(7999), "AppState: < 0.5 s of new audio does not start a live cycle")
        assert(DictationRules.hasEnoughNewAudio(8000), "AppState: 0.5 s of new audio starts a live cycle")
        assert(!DictationRules.hasEnoughNewAudio(-5), "AppState: negative new-audio count does not start a live cycle")

        assert(DictationRules.joinTranscript(prefix: "", active: "b") == "b", "AppState: join without prefix is the active text")
        assert(DictationRules.joinTranscript(prefix: "a", active: "") == "a", "AppState: join with empty active text is the prefix")
        assert(DictationRules.joinTranscript(prefix: "a", active: "b") == "a b", "AppState: join separates prefix and active text by a space")
        assert(DictationRules.joinTranscript(prefix: "", active: "") == "", "AppState: join of two empty texts is empty")

        assert(!DictationRules.isPasteableTranscript(""), "AppState: empty transcript is not pasted")
        assert(!DictationRules.isPasteableTranscript("[Silence / No speech detected]"), "AppState: silence marker is not pasted")
        assert(DictationRules.isPasteableTranscript("hello"), "AppState: real transcript is pasted")

        let empty = DictationRules.trimmedAudio([])
        assert(empty.samples.isEmpty && empty.originalDurationSec == 0 && empty.trimmedDurationSec == 0, "AppState: trimmedAudio of no samples falls back to the raw (empty) slice")
        let tone: [Float] = (0..<16000).map { Float(sin(Double($0) * 0.05) * 0.5) }
        let toneAudio = DictationRules.trimmedAudio(tone)
        assert(!toneAudio.samples.isEmpty && toneAudio.originalDurationSec == 1.0 && toneAudio.sampleRate == 16000, "AppState: trimmedAudio keeps speech and reports the original duration")

        let samples: [Float] = [1, 2, 3, 4]
        assert(DictationRules.sampleTail(samples, from: 0) == samples, "AppState: sampleTail from 0 is everything")
        assert(DictationRules.sampleTail(samples, from: 2) == [3, 4], "AppState: sampleTail from the middle")
        assert(DictationRules.sampleTail(samples, from: 4).isEmpty, "AppState: sampleTail at the end is empty")
        assert(DictationRules.sampleTail(samples, from: 9).isEmpty, "AppState: sampleTail past the end is empty")

        let whole = DictationRules.finalTranscriptionWindow(samples: samples, committedOffset: 0, committedPrefix: "x")
        assert(whole.samples == samples && whole.prefix == "", "AppState: final window without committed offset is the whole recording")
        let noPrefix = DictationRules.finalTranscriptionWindow(samples: samples, committedOffset: 2, committedPrefix: "")
        assert(noPrefix.samples == samples && noPrefix.prefix == "", "AppState: final window without committed text is the whole recording")
        let pastEnd = DictationRules.finalTranscriptionWindow(samples: samples, committedOffset: 4, committedPrefix: "x")
        assert(pastEnd.samples == samples && pastEnd.prefix == "", "AppState: committed offset at the end falls back to the whole recording")
        let tail = DictationRules.finalTranscriptionWindow(samples: samples, committedOffset: 1, committedPrefix: "hello")
        assert(tail.samples == [2, 3, 4] && tail.prefix == "hello", "AppState: final window is the uncommitted tail plus the committed prefix")

        assert(DictationRules.transcribePrefix([0, 0], with: { _ in throw AppStateTestError() }) == nil, "AppState: failed prefix transcription commits nothing")
        assert(DictationRules.transcribePrefix([0, 0], with: { _ in fakeResult("  \n") }) == nil, "AppState: blank prefix transcription commits nothing")
        var seenDuration = -1.0
        let prefix = DictationRules.transcribePrefix([Float](repeating: 0, count: 8000), with: { audio in
            seenDuration = audio.trimmedDurationSec
            return fakeResult("  hello world ")
        })
        assert(prefix == "hello world" && seenDuration == 0.5, "AppState: prefix transcription is trimmed and transcribes the untrimmed slice")

        assert(DictationRules.finalPassErrorMessage(TranscriberError.transcriptionCancelled) == "Transcription cancelled", "AppState: cancelled final pass message")
        assert(DictationRules.finalPassErrorMessage(AppStateTestError()).hasPrefix("Transcription failed: "), "AppState: failed final pass message")
    }

    // MARK: - Settings restore

    static func testAppStateSettingsRestoreHelpers() {
        let suiteName = "VoiceBoyTests-AppState-\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suiteName) {
            assert(StoredSettings.storedBool("k", default: true, in: defaults), "AppState: missing bool setting uses its default (true)")
            assert(!StoredSettings.storedBool("k", default: false, in: defaults), "AppState: missing bool setting uses its default (false)")
            defaults.set(false, forKey: "k")
            assert(!StoredSettings.storedBool("k", default: true, in: defaults), "AppState: stored false overrides a true default")
            defaults.set(true, forKey: "k")
            assert(StoredSettings.storedBool("k", default: false, in: defaults), "AppState: stored true overrides a false default")
            defaults.removePersistentDomain(forName: suiteName)
        } else {
            assert(false, "AppState: could not create a private UserDefaults suite")
        }

        assert(StoredSettings.initialLanguage(stored: nil) == "en", "AppState: no stored language falls back to English")
        assert(StoredSettings.initialLanguage(stored: "pl") == "pl", "AppState: supported stored language is restored")
        assert(StoredSettings.initialLanguage(stored: "xx") == "en", "AppState: unsupported stored language falls back to English")

        let defaultDir = StoredSettings.defaultRecordingsDirectory()
        assert(defaultDir.deletingLastPathComponent().lastPathComponent == "Music", "AppState: default recordings directory is in Music")
        testDefaultRecordingsDirectoryName()
        let fallback = URL(fileURLWithPath: "/tmp/fallback")
        assert(StoredSettings.initialRecordingsDirectory(saved: nil, fallback: fallback) == fallback, "AppState: no saved recordings directory uses the default")
        assert(StoredSettings.initialRecordingsDirectory(saved: "/tmp/saved", fallback: fallback).path == "/tmp/saved", "AppState: saved recordings directory is restored")

        assert(StoredSettings.initialModelName(stored: nil) == "asr4all-s", "AppState: no stored model uses asr4all-s")
        assert(StoredSettings.initialModelName(stored: "no-such-model.bin") == "asr4all-s", "AppState: unknown stored model uses asr4all-s")
        if let known = ModelCatalog.knownModels.last?.filename {
            assert(StoredSettings.initialModelName(stored: known) == known, "AppState: known stored model is restored")
        }
        // Unknown names fall back to any installed model; only rejected names (path traversal) resolve to nothing.
        assert(StoredSettings.resolvedModelName("../no-such-model.bin") == "../no-such-model.bin", "AppState: unresolvable model keeps its name")
        if let path = ModelLocator.resolveModelPath(named: "asr4all-s") {
            assert(StoredSettings.resolvedModelName("asr4all-s") == URL(fileURLWithPath: path).lastPathComponent, "AppState: resolvable model uses its on-disk name")
        }
    }

    /// The folder is VoiceBoy-Recordings; the misspelled VaultBoy-Recordings of v1.1.2 is kept only while it is the one that exists.
    static func testDefaultRecordingsDirectoryName() {
        let fm = FileManager.default
        let music = fm.temporaryDirectory.appendingPathComponent("VoiceBoyTests-Music-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: music) }
        let current = music.appendingPathComponent("VoiceBoy-Recordings")
        let legacy = music.appendingPathComponent("VaultBoy-Recordings")

        assert(StoredSettings.defaultRecordingsDirectory(in: music).path == current.path, "AppState: no recordings folder yet uses VoiceBoy-Recordings")
        try? fm.createDirectory(at: legacy, withIntermediateDirectories: true)
        assert(StoredSettings.defaultRecordingsDirectory(in: music).path == legacy.path, "AppState: an existing VaultBoy-Recordings folder keeps being used")
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        assert(StoredSettings.defaultRecordingsDirectory(in: music).path == current.path, "AppState: VoiceBoy-Recordings wins once it exists")
        try? fm.removeItem(at: legacy)
        assert(StoredSettings.defaultRecordingsDirectory(in: music).path == current.path, "AppState: only VoiceBoy-Recordings uses it")
    }

    // MARK: - Dock icon

    static func testAppStateDockIconSetting() {
        assert(DockIcon.activationPolicy(showDockIcon: true) == .regular, "AppState: shown Dock icon means a regular app")
        assert(DockIcon.activationPolicy(showDockIcon: false) == .accessory, "AppState: hidden Dock icon means an accessory app")
        _ = DockIcon.loadAppIcon()
        assert(true, "AppState: loadAppIcon falls back through its icon sources without crashing")

        let unchanged = FakeDockIconHost(policy: .regular)
        DockIcon.applyDockIconSetting(true, to: unchanged)
        assert(unchanged.setPolicies.isEmpty && unchanged.activated == 0 && unchanged.iconApplied == 0, "AppState: Dock setting matching the current policy does nothing")

        let show = FakeDockIconHost(policy: .accessory)
        DockIcon.applyDockIconSetting(true, to: show)
        assert(show.setPolicies == [.regular] && show.iconApplied == 1 && show.activated == 1, "AppState: showing the Dock icon switches to regular, sets the icon and activates")

        let hide = FakeDockIconHost(policy: .regular)
        DockIcon.applyDockIconSetting(false, to: hide)
        assert(hide.setPolicies == [.accessory] && hide.iconApplied == 0 && hide.activated == 1, "AppState: hiding the Dock icon switches to accessory without touching the icon")
    }

    // MARK: - Recordings directory

    static func testAppStateRecordingsDirectory() {
        let appState = AppState.shared
        let original = appState.recordingsDirectory
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBoyTests-\(UUID().uuidString)")

        appState.applyChosenRecordingsDirectory(nil)
        assert(appState.recordingsDirectory == original, "AppState: cancelled folder panel keeps the recordings directory")

        appState.applyChosenRecordingsDirectory(temp)
        var isDir: ObjCBool = false
        assert(appState.recordingsDirectory == temp, "AppState: chosen folder becomes the recordings directory")
        assert(FileManager.default.fileExists(atPath: temp.path, isDirectory: &isDir) && isDir.boolValue, "AppState: chosen recordings directory is created")

        appState.recordingsDirectory = original
        try? FileManager.default.removeItem(at: temp)
    }

    // MARK: - Start

    static func testAppStateStartRecordingDecisions() {
        let appState = AppState.shared
        resetSession(appState)
        let originalModel = appState.selectedModel

        appState.beginRecording(permissionGranted: false)
        assert(appState.statusMessage == "Microphone access denied" && !appState.isRecording && appState.activeSessionID == nil, "AppState: denied microphone permission does not start recording")

        appState.selectedModel = "../no-such-model.bin" // rejected by resolveModelPath, so no model resolves
        appState.beginRecording(permissionGranted: true)
        assert(appState.statusMessage == "No speech model found" && !appState.isRecording && appState.activeSessionID == nil, "AppState: missing model does not start recording")
        appState.selectedModel = originalModel

        appState.adoptResolvedModelName("/models/\(originalModel)")
        assert(appState.selectedModel == originalModel, "AppState: resolved model with the same name keeps the selection")
        appState.adoptResolvedModelName("/models/renamed-model")
        assert(appState.selectedModel == "renamed-model", "AppState: resolved model name replaces a legacy selection")
        appState.selectedModel = originalModel
        assert(UserDefaults.standard.string(forKey: "VoiceBoy_SelectedModel") == originalModel, "AppState: selected model setting restored")
    }

    // MARK: - Session callbacks

    static func testAppStateSessionCallbacks() {
        let appState = AppState.shared
        resetSession(appState)
        let id = fakeLiveSession(appState)
        assert(appState.isLiveSession(id), "AppState: active recording session is live")
        assert(!appState.isLiveSession(UUID()), "AppState: other session is not live")

        appState.handleVolumeChange(0.3, sessionID: UUID())
        appState.handleVolumeChange(0.3, sessionID: id)
        assert(appState.isRecording, "AppState: volume updates do not change the session")

        appState.statusMessage = "unchanged"
        appState.handleAudioConfigurationChange(nil, sessionID: UUID())
        assert(appState.statusMessage == "unchanged", "AppState: stale audio configuration change is ignored")
        appState.handleAudioConfigurationChange(nil, sessionID: id)
        assert(appState.statusMessage == "Audio device changed, recovered" && appState.isRecording, "AppState: recovered audio route keeps recording")
        appState.handleAudioConfigurationChange(AppStateTestError(), sessionID: id)
        assert(!appState.isRecording && appState.activeSessionID == nil, "AppState: lost audio device cancels the session")

        appState.isRecording = false
        assert(!appState.isLiveSession(id), "AppState: stopped session is not live")
        resetSession(appState)
    }

    // MARK: - Live cycle

    static func testAppStateLiveCycleGuards() {
        let appState = AppState.shared
        resetSession(appState)

        assert(appState.liveCycleSessionID() == nil, "AppState: no live cycle while not recording")
        appState.runLiveCycle()
        assert(!appState.isTranscribingChunk, "AppState: live tick while idle does nothing")

        let id = fakeLiveSession(appState)
        assert(appState.liveCycleSessionID() == id, "AppState: live cycle runs for the active session")
        appState.isTranscribingChunk = true
        assert(appState.liveCycleSessionID() == nil, "AppState: no live cycle while a chunk is in flight")
        appState.isTranscribingChunk = false

        // ASR4ALL: disabled stream
        appState.usingIncrementalAsr4allStream = true
        appState.asr4allLiveStreamDisabled = true
        appState.runLiveCycle()
        assert(!appState.isTranscribingChunk && !appState.asr4allStreamStartedForSession, "AppState: disabled ASR4ALL live stream does not step")

        // ASR4ALL: not enough new audio
        appState.asr4allLiveStreamDisabled = false
        appState.lastTranscribedSampleCount = Int.max / 2
        appState.runLiveCycle()
        assert(!appState.isTranscribingChunk && !appState.asr4allStreamStartedForSession, "AppState: ASR4ALL live stream waits for 0.5 s of new audio")

        // Whisper: not enough uncommitted audio
        appState.usingIncrementalAsr4allStream = false
        appState.committedSampleOffset = Int.max / 2
        appState.runLiveCycle()
        assert(!appState.isTranscribingChunk, "AppState: Whisper live window waits for 0.5 s of uncommitted audio")

        resetSession(appState)
    }

    static func testAppStateAsr4allLiveStep() {
        let appState = AppState.shared
        resetSession(appState)
        let id = fakeLiveSession(appState)

        appState.liveText = "before"
        appState.isTranscribingChunk = true
        appState.applyAsr4allLiveText("stale", sessionID: UUID())
        assert(appState.liveText == "before" && !appState.isTranscribingChunk, "AppState: stale ASR4ALL step only releases the in-flight flag")

        appState.isTranscribingChunk = true
        appState.applyAsr4allLiveText("hello stream", sessionID: id)
        assert(appState.liveText == "hello stream" && !appState.isTranscribingChunk && appState.lastTranscribedSampleCount >= 0, "AppState: ASR4ALL step updates the live text")

        appState.isTranscribingChunk = true
        appState.handleAsr4allLiveError(TranscriberError.transcriptionCancelled, fatal: false, sessionID: id)
        assert(!appState.isTranscribingChunk && !appState.asr4allLiveStreamDisabled, "AppState: cancelled ASR4ALL step is retried")
        appState.handleAsr4allLiveError(AppStateTestError(), fatal: true, sessionID: UUID())
        assert(!appState.asr4allLiveStreamDisabled, "AppState: fatal error of a stale ASR4ALL step is ignored")
        appState.handleAsr4allLiveError(AppStateTestError(), fatal: true, sessionID: id)
        assert(appState.asr4allLiveStreamDisabled && appState.statusMessage.hasPrefix("Live preview unavailable: "), "AppState: fatal ASR4ALL error disables the live stream")

        appState.asr4allLiveStreamDisabled = false
        appState.isTranscribingChunk = true
        appState.deliverAsr4allLiveStep(sessionID: id) { "delivered text" }
        spinMainQueue()
        assert(appState.liveText == "delivered text" && !appState.isTranscribingChunk, "AppState: ASR4ALL step result is delivered on main")

        appState.isTranscribingChunk = true
        appState.deliverAsr4allLiveStep(sessionID: id) { throw AppStateTestError() }
        spinMainQueue()
        assert(appState.asr4allLiveStreamDisabled && !appState.isTranscribingChunk, "AppState: ASR4ALL step error is delivered on main")

        resetSession(appState)
    }

    static func testAppStateWhisperLiveStep() {
        let appState = AppState.shared
        resetSession(appState)
        let id = fakeLiveSession(appState)

        appState.liveText = "before"
        appState.isTranscribingChunk = true
        appState.applyWhisperLiveResult("stale", totalCount: 1, sessionID: UUID())
        assert(appState.liveText == "before" && !appState.isTranscribingChunk, "AppState: stale Whisper chunk only releases the in-flight flag")

        appState.applyWhisperLiveResult("  active  ", totalCount: 4000, sessionID: id)
        assert(appState.liveText == "active" && appState.lastTranscribedSampleCount == 4000, "AppState: Whisper chunk without prefix is the live text")
        appState.committedPrefixText = "Committed"
        appState.applyWhisperLiveResult(" words ", totalCount: 5000, sessionID: id)
        assert(appState.liveText == "Committed words" && appState.lastTranscribedSampleCount == 5000, "AppState: Whisper chunk is appended to the committed prefix")

        appState.committedPrefixText = ""
        let second: [Float] = (0..<16000).map { Float(sin(Double($0) * 0.05) * 0.5) }
        var transcribedCount = 0
        appState.isTranscribingChunk = true
        appState.runWhisperLiveStep(samples: second, activeStart: 0, sessionID: id) { audio in
            transcribedCount = audio.samples.count
            return fakeResult("live window")
        }
        spinMainQueue()
        assert(transcribedCount > 0 && appState.liveText == "live window" && appState.lastTranscribedSampleCount == 16000 && !appState.isTranscribingChunk, "AppState: short Whisper window is transcribed and delivered")

        appState.isTranscribingChunk = true
        appState.runWhisperLiveStep(samples: second, activeStart: 0, sessionID: id) { _ in throw AppStateTestError() }
        spinMainQueue()
        assert(!appState.isTranscribingChunk && appState.liveText == "live window", "AppState: failed Whisper chunk releases the in-flight flag and keeps the text")

        resetSession(appState)
    }

    static func testAppStatePrefixStabilisation() {
        let appState = AppState.shared
        resetSession(appState)
        let id = fakeLiveSession(appState)
        let words: SliceTranscriber = { _ in fakeResult(" first part ") }

        let short = [Float](repeating: 0.2, count: 16000 * 5)
        assert(appState.commitStablePrefixIfNeeded(samples: short, activeStart: 0, sessionID: id, transcribe: words) == 0, "AppState: windows under 6 s commit no prefix")

        let noPause: [Float] = (0..<(16000 * 7)).map { Float(sin(Double($0) * 0.05) * 0.5) }
        assert(appState.commitStablePrefixIfNeeded(samples: noPause, activeStart: 0, sessionID: id, transcribe: words) == 0, "AppState: no pause in the search range commits no prefix")

        let paused = speechWithPause()
        assert(appState.commitStablePrefixIfNeeded(samples: paused, activeStart: 0, sessionID: id, transcribe: { _ in fakeResult(" ") }) == 0, "AppState: blank prefix text is not committed")

        let split = appState.commitStablePrefixIfNeeded(samples: paused, activeStart: 0, sessionID: id, transcribe: words)
        assert(split > 16000 * 3 && split < 16000 * 5, "AppState: prefix is split in the pause (\(split))")
        spinMainQueue()
        assert(appState.committedPrefixText == "first part" && appState.committedSampleOffset == split, "AppState: committed prefix and offset are published on main")

        appState.commitPrefix("second", splitPoint: split + 10, sessionID: UUID())
        assert(appState.committedPrefixText == "first part" && appState.committedSampleOffset == split, "AppState: stale prefix commit is ignored")
        appState.commitPrefix("second", splitPoint: split + 10, sessionID: id)
        assert(appState.committedPrefixText == "first part second" && appState.committedSampleOffset == split + 10, "AppState: later prefix commits are appended")

        // Full live step: the prefix is committed and only the remaining window is transcribed (Issue 9).
        appState.committedPrefixText = ""
        appState.committedSampleOffset = 0
        var windowLengths: [Int] = []
        appState.runWhisperLiveStep(samples: paused, activeStart: 0, sessionID: id) { audio in
            windowLengths.append(audio.samples.count)
            return fakeResult(windowLengths.count == 1 ? "prefix" : "tail")
        }
        spinMainQueue()
        assert(windowLengths.count == 2 && windowLengths[1] <= paused.count - split, "AppState: live step transcribes the prefix, then only the window after the split")
        assert(appState.liveText == "prefix tail", "AppState: live text joins committed prefix and window (\(appState.liveText))")

        resetSession(appState)
    }

    // MARK: - Stop

    static func testAppStateStopHandOff() {
        let appState = AppState.shared
        resetSession(appState)
        let originalFinalizing = appState.enableFinalizing
        let originalSave = appState.saveRecordingsToDisk
        let originalDir = appState.recordingsDirectory
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceBoyTests-\(UUID().uuidString)")
        appState.recordingsDirectory = temp

        // Persisting recordings (Issue 10)
        appState.saveRecordingsToDisk = false
        appState.persistRecordingIfEnabled([0.1, 0.2])
        assert(!FileManager.default.fileExists(atPath: temp.path), "AppState: recordings are not saved while the setting is off")
        appState.saveRecordingsToDisk = true
        appState.persistRecordingIfEnabled([])
        assert(!FileManager.default.fileExists(atPath: temp.path), "AppState: empty recordings are never saved")
        appState.persistRecordingIfEnabled([0.1, 0.2])
        let saved = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        assert(saved.contains(where: { $0.hasSuffix(".wav") }), "AppState: recording is saved when the setting is on")
        appState.saveRecordingsToDisk = false // never write into the user's recordings folder below
        appState.recordingsDirectory = originalDir
        try? FileManager.default.removeItem(at: temp)

        // Finalizing ON: always run the final pass
        var id = fakeLiveSession(appState)
        appState.enableFinalizing = true
        appState.liveText = "hello"
        assert(!appState.handOffLivePreviewOnStop(totalSamples: 100), "AppState: finalizing mode never pastes the live preview")
        assert(appState.statusMessage == "Processing final transcript..." && appState.activeSessionID == id, "AppState: finalizing mode shows the finalizing UI")

        // Finalizing OFF: ASR4ALL always needs finish()
        appState.enableFinalizing = false
        appState.usingIncrementalAsr4allStream = true
        appState.lastTranscribedSampleCount = 16000
        assert(!appState.handOffLivePreviewOnStop(totalSamples: 16000), "AppState: ASR4ALL stream is always finished")

        // Finalizing OFF: live preview covers all audio -> pasted directly
        appState.usingIncrementalAsr4allStream = false
        appState.liveText = "  pasted live  "
        assert(appState.handOffLivePreviewOnStop(totalSamples: 16000), "AppState: complete live preview is pasted directly")
        assert(appState.lastTranscript == "pasted live" && appState.activeSessionID == nil && appState.statusMessage == "Pasted live transcript", "AppState: pasted live preview ends the session")

        // finishStoppedSession: no audio
        id = fakeLiveSession(appState)
        appState.finishStoppedSession(samples: [], sessionID: id, finalizeGen: 0)
        assert(appState.activeSessionID == nil && appState.statusMessage == "No audio detected", "AppState: stop without audio ends the session")

        // finishStoppedSession: complete live preview
        id = fakeLiveSession(appState)
        appState.liveText = "second paste"
        appState.lastTranscribedSampleCount = 16000
        appState.finishStoppedSession(samples: [Float](repeating: 0, count: 16000), sessionID: id, finalizeGen: 0)
        assert(appState.activeSessionID == nil && appState.lastTranscript == "second paste", "AppState: stop with a complete live preview pastes it")
        spinMainQueue()

        // stopRecording: not recording is a no-op; a session is always halted
        appState.isRecording = false
        appState.stopRecording()
        assert(!appState.isRecording, "AppState: stopRecording while idle is a no-op")
        id = fakeLiveSession(appState)
        appState.isTranscribingChunk = true
        appState.stopRecording()
        assert(!appState.isRecording && !appState.isTranscribingChunk, "AppState: stopRecording halts capture and releases the in-flight flag")
        appState.cancelRecording() // drop any final pass started for leftover audio

        appState.enableFinalizing = originalFinalizing
        appState.saveRecordingsToDisk = originalSave
        resetSession(appState)
    }

    static func testAppStateFinalPassDelivery() {
        let appState = AppState.shared
        resetSession(appState)

        var id = fakeLiveSession(appState)
        appState.isRecording = false
        appState.lastTranscript = "previous"
        appState.deliverFinalTranscript("stale", result: fakeResult("stale"), sessionID: UUID())
        assert(appState.lastTranscript == "previous" && appState.activeSessionID == id, "AppState: stale final transcript is dropped")
        appState.deliverFinalTranscript("final words", result: fakeResult("final words"), sessionID: id)
        assert(appState.lastTranscript == "final words" && appState.activeSessionID == nil && appState.statusMessage.hasPrefix("Done • "), "AppState: final transcript is delivered and pasted")

        id = fakeLiveSession(appState)
        appState.deliverFinalTranscript("[Silence / No speech detected]", result: fakeResult(""), sessionID: id)
        assert(appState.activeSessionID == nil && appState.statusMessage == "No speech detected", "AppState: silent final transcript is not pasted")

        id = fakeLiveSession(appState)
        appState.handleFinalPassError(AppStateTestError(), sessionID: UUID())
        assert(appState.activeSessionID == id, "AppState: stale final pass error is ignored")
        appState.handleFinalPassError(TranscriberError.transcriptionCancelled, sessionID: id)
        assert(appState.activeSessionID == nil && appState.statusMessage == "Transcription cancelled", "AppState: cancelled final pass")
        id = fakeLiveSession(appState)
        appState.handleFinalPassError(AppStateTestError(), sessionID: id)
        assert(appState.statusMessage.hasPrefix("Transcription failed: "), "AppState: failed final pass")

        id = fakeLiveSession(appState)
        appState.reportMissingModelOnStop(sessionID: UUID())
        assert(appState.activeSessionID == id, "AppState: stale missing-model report is ignored")
        appState.reportMissingModelOnStop(sessionID: id)
        assert(appState.activeSessionID == nil && appState.statusMessage == "No speech model found", "AppState: missing model ends the session")

        id = fakeLiveSession(appState)
        appState.deliverFinalPass(sessionID: id) { (text: "computed text", result: fakeResult("computed text")) }
        spinMainQueue()
        assert(appState.lastTranscript == "computed text" && appState.activeSessionID == nil, "AppState: computed final pass is delivered on main")

        id = fakeLiveSession(appState)
        appState.deliverFinalPass(sessionID: id) { throw TranscriberError.transcriptionCancelled }
        spinMainQueue()
        assert(appState.activeSessionID == nil && appState.statusMessage == "Transcription cancelled", "AppState: final pass error is delivered on main")

        resetSession(appState)
    }

    static func testAppStateWhisperFinalTranscript() {
        let appState = AppState.shared
        resetSession(appState)
        let samples: [Float] = (0..<16000).map { Float(sin(Double($0) * 0.05) * 0.5) }

        var seen = 0
        let whole = try? appState.whisperFinalTranscript(samples: samples) { audio in
            seen = audio.samples.count
            return fakeResult("  whole  ")
        }
        assert(whole?.text == "whole" && seen > 0 && seen <= samples.count, "AppState: final pass without a committed prefix transcribes the whole recording")

        appState.committedPrefixText = "Committed"
        appState.committedSampleOffset = 12000
        let tail = try? appState.whisperFinalTranscript(samples: samples) { audio in
            seen = audio.samples.count
            return fakeResult("tail")
        }
        assert(tail?.text == "Committed tail" && seen <= 4000, "AppState: final pass transcribes only the uncommitted tail and prepends the prefix")

        let prefixOnly = try? appState.whisperFinalTranscript(samples: samples) { _ in fakeResult("  ") }
        assert(prefixOnly?.text == "Committed", "AppState: empty tail text keeps the committed prefix")

        var threw = false
        do {
            _ = try appState.whisperFinalTranscript(samples: samples) { _ in throw AppStateTestError() }
        } catch {
            threw = true
        }
        assert(threw, "AppState: final pass errors propagate")

        resetSession(appState)
    }

    // MARK: - toggleRecording

    static func testAppStateToggleRecording() {
        let appState = AppState.shared
        resetSession(appState)

        // Recording -> stop: the session is halted (no microphone involved: fakeLiveSession).
        fakeLiveSession(appState)
        appState.toggleRecording()
        assert(!appState.isRecording, "AppState: toggleRecording while recording stops")
        appState.cancelRecording()
        spinMainQueue()

        // Idle -> start: startRecording runs. Whatever the microphone permission and model state, the start path
        // replaces the status line ("Recording...", "Microphone access denied" or "No speech model found").
        resetSession(appState)
        appState.statusMessage = "toggle-sentinel"
        appState.toggleRecording()
        spinMainQueue()
        assert(appState.statusMessage != "toggle-sentinel", "AppState: toggleRecording while idle starts recording (\(appState.statusMessage))")
        appState.cancelRecording()
        spinMainQueue()
        resetSession(appState)
    }

    // MARK: - Whisper live step with a real model

    /// Runs the whisper live path end to end with the installed multilingual model: model resolution,
    /// AudioTranscriber's whisper inference and status handling, and delivery to the live session.
    /// Skipped (with a notice) when the model or jfk.wav is not on this machine.
    static func testAppStateWhisperLiveStepWithRealModel() {
        let modelName = "voice-input-multilingual-244.bin"
        let jfk = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/deps/whisper.cpp/samples/jfk.wav")
        guard ModelLocator.resolveExactModel(named: modelName) != nil,
              let audio = try? AudioLoader.loadAudio(from: jfk, trimSilence: false) else {
            print("⚠️ Skipping live Whisper tests (\(modelName) or jfk.wav not present locally)")
            return
        }
        let appState = AppState.shared
        let originalModel = appState.selectedModel
        defer {
            appState.selectedModel = originalModel
            resetSession(appState)
        }

        // A missing model releases the in-flight flag and transcribes nothing.
        resetSession(appState)
        var id = fakeLiveSession(appState)
        appState.selectedModel = "../no-such-model.bin"
        appState.isTranscribingChunk = true
        appState.liveText = "unchanged"
        appState.performWhisperLiveStep(samples: audio.samples, activeStart: 0, sessionID: id,
                                        sessionGen: AudioTranscriber.shared.currentGeneration, language: "en")
        spinMainQueue()
        assert(!appState.isTranscribingChunk && appState.liveText == "unchanged",
               "AppState: whisper live step without a model releases the flag and leaves the text")

        // The real model: the live text is the transcript of the recording.
        resetSession(appState)
        id = fakeLiveSession(appState)
        appState.selectedModel = modelName
        let gen = AudioTranscriber.shared.abortAndAdvanceGeneration()
        _ = AudioTranscriber.shared.resetAbort(ifMatchingGeneration: gen)
        appState.isTranscribingChunk = true
        appState.performWhisperLiveStep(samples: audio.samples, activeStart: 0, sessionID: id, sessionGen: gen, language: "en")
        spinMainQueue()
        let lower = appState.liveText.lowercased()
        assert(lower.contains("fellow america") && lower.contains("country"),
               "AppState: whisper live step transcribes jfk.wav: \(appState.liveText)")
        assert(!appState.isTranscribingChunk && appState.lastTranscribedSampleCount == audio.samples.count,
               "AppState: whisper live step records how much audio it covered")

        // A stale generation (the session moved on) is rejected without touching the live text.
        appState.liveText = "kept"
        appState.isTranscribingChunk = true
        appState.performWhisperLiveStep(samples: audio.samples, activeStart: 0, sessionID: id, sessionGen: gen &- 1, language: "en")
        spinMainQueue()
        assert(appState.liveText == "kept" && !appState.isTranscribingChunk,
               "AppState: whisper live step with a stale generation is dropped")

        // Aborting mid-inference: whisper stops and the call reports cancellation, not text.
        let long = Array(repeating: audio.samples, count: 3).flatMap { $0 }
        let longAudio = AudioData(samples: long, originalDurationSec: Double(long.count) / 16000,
                                  trimmedDurationSec: Double(long.count) / 16000)
        let abortGen = AudioTranscriber.shared.abortAndAdvanceGeneration()
        _ = AudioTranscriber.shared.resetAbort(ifMatchingGeneration: abortGen)
        let path = ModelLocator.resolveExactModel(named: modelName)!
        var outcome: Error?
        var finishedText: String?
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                finishedText = try AudioTranscriber.shared.transcribe(audioData: longAudio, modelPath: path, language: "en",
                                                                      expectedGeneration: abortGen).text
            } catch {
                outcome = error
            }
            done.signal()
        }
        // Inference of this 33 s clip takes ~45 s; 3 s in, whisper_full is certainly running (model already loaded above).
        Thread.sleep(forTimeInterval: 3)
        AudioTranscriber.shared.abortCurrentTranscription()
        _ = done.wait(timeout: .now() + 120)
        if case TranscriberError.transcriptionCancelled? = outcome as? TranscriberError {
            assert(true, "AppState: aborting whisper mid-inference reports cancellation")
        } else {
            assert(false, "AppState: aborting whisper mid-inference reports cancellation (got \(String(describing: outcome)), text \(finishedText ?? "nil"))")
        }
        AudioTranscriber.shared.resetAbort()
    }

    // MARK: - Device change during a real recording

    /// The whole chain: the engine reports a configuration change, the streamer restarts, AppState tells the user.
    static func testAppStateDeviceChangeWhileRecording() {
        let appState = AppState.shared
        resetSession(appState)
        appState.startRecording()
        spinMainQueue()
        guard appState.isRecording, appState.streamer.isRecording else {
            print("⚠️ Skipping device-change test (recording could not start: \(appState.statusMessage))")
            resetSession(appState)
            return
        }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: appState.streamer.audioEngine)
        let until = Date().addingTimeInterval(2)
        while appState.statusMessage != "Audio device changed, recovered" && Date() < until {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        assert(appState.statusMessage == "Audio device changed, recovered",
               "AppState: a device change mid-recording restarts capture and says so (\(appState.statusMessage))")
        assert(appState.isRecording && appState.streamer.isRecording, "AppState: recording continues after a device change")
        appState.cancelRecording()
        spinMainQueue()
        resetSession(appState)
    }
}
