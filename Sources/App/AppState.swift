import Cocoa
import SwiftUI

/// A spoken language that multilingual (Whisper) models can be forced to transcribe.
/// To support another language, append an entry to `AppState.supportedLanguages`
/// (`code` must be a Whisper language code, e.g. "de", "uk").
public struct TranscriptionLanguage: Hashable {
    public let code: String
    public let name: String

    public var shortLabel: String { code.uppercased() }
}

public class AppState: ObservableObject {
    public static let shared = AppState()

    public static let supportedLanguages: [TranscriptionLanguage] = [
        TranscriptionLanguage(code: "en", name: "English"),
        TranscriptionLanguage(code: "pl", name: "Polish"),
    ]
    
    @Published public var isRecording: Bool = false
    @Published public var liveText: String = ""
    @Published public var lastTranscript: String = ""
    @Published public var selectedModel: String = "asr4all-s" {
        didSet {
            UserDefaults.standard.set(selectedModel, forKey: AppState.selectedModelDefaultsKey)
        }
    }
    
    private static let selectedModelDefaultsKey = "VoiceBoy_SelectedModel"
    private static let finalizingDefaultsKey = "VoiceBoy_EnableFinalizing"
    private static let recordingsDirDefaultsKey = "VoiceBoy_RecordingsDirectory"
    private static let showDockIconDefaultsKey = "VoiceBoy_ShowDockIcon"
    private static let copyToClipboardDefaultsKey = "VoiceBoy_CopyToClipboard"
    private static let saveRecordingsToDiskDefaultsKey = "VoiceBoy_SaveRecordingsToDisk"
    private static let languageDefaultsKey = "VoiceBoy_TranscriptionLanguage"

    /// Language forced on multilingual models (ASR4ALL models are English-only and ignore it).
    @Published public var transcriptionLanguage: String {
        didSet {
            UserDefaults.standard.set(transcriptionLanguage, forKey: AppState.languageDefaultsKey)
        }
    }

    public var currentLanguage: TranscriptionLanguage {
        AppState.supportedLanguages.first(where: { $0.code == transcriptionLanguage })
            ?? AppState.supportedLanguages[0]
    }
    
    // User-Defined Hotkey (Managed via KeyboardShortcuts, Default: Alt + [)
    @Published public var currentHotkey: HotkeyCombination {
        didSet {
            KeyboardShortcuts.setShortcut(currentHotkey, for: .toggleDictation)
            GlobalHotkeyManager.shared.register(combination: currentHotkey)
            updateStatusPrompt()
        }
    }
    
    // Custom Recordings Directory
    @Published public var recordingsDirectory: URL {
        didSet {
            UserDefaults.standard.set(recordingsDirectory.path, forKey: AppState.recordingsDirDefaultsKey)
        }
    }
    
    // Optional Finalizing step (skip to paste live transcript immediately with zero latency)
    @Published public var enableFinalizing: Bool {
        didSet {
            UserDefaults.standard.set(enableFinalizing, forKey: AppState.finalizingDefaultsKey)
        }
    }
    
    // Optional Save Recordings to Disk (Default: false for user privacy)
    @Published public var saveRecordingsToDisk: Bool {
        didSet {
            UserDefaults.standard.set(saveRecordingsToDisk, forKey: AppState.saveRecordingsToDiskDefaultsKey)
        }
    }
    
    // Optional Dock Icon (setting at bottom of window: uncheck to hide from Dock)
    @Published public var showDockIcon: Bool {
        didSet {
            UserDefaults.standard.set(showDockIcon, forKey: AppState.showDockIconDefaultsKey)
            AppState.applyDockIconSetting(showDockIcon, to: NSAppDockIconHost())
        }
    }
    
    // Optional Copy to Clipboard (whether to keep transcript on clipboard after dictation)
    @Published public var copyToClipboard: Bool {
        didSet {
            UserDefaults.standard.set(copyToClipboard, forKey: AppState.copyToClipboardDefaultsKey)
        }
    }
    
    @Published public var statusMessage: String = "Press ⌥[ to dictate"
    @Published public var showQuitToast: Bool = false

    let streamer = LiveAudioStreamer()  // internal: tests simulate device changes on it
    private var liveTimer: Timer?
    var isTranscribingChunk: Bool = false
    public internal(set) var activeSessionID: UUID?

    // Sliding Window & Tail Audio Tracking state (Issues 7 & 9)
    var committedPrefixText: String = ""
    var committedSampleOffset: Int = 0
    var lastTranscribedSampleCount: Int = 0
    var liveSessionGeneration: UInt64 = 0
    var usingIncrementalAsr4allStream: Bool = false
    var asr4allStreamStartedForSession: Bool = false
    var asr4allLiveStreamDisabled: Bool = false

    /// Transcribes one prepared slice of audio (injected so the live / final pipelines can be tested without a model).
    typealias SliceTranscriber = (AudioData) throws -> TranscriptionResult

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

    // MARK: - Settings restore helpers

    static func storedBool(_ key: String, default fallback: Bool, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) != nil ? defaults.bool(forKey: key) : fallback
    }

    static func initialLanguage(stored: String?) -> String {
        supportedLanguages.contains(where: { $0.code == stored }) ? stored! : supportedLanguages[0].code
    }

    static func defaultRecordingsDirectory() -> URL {
        let musicURL = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music")
        return musicURL.appendingPathComponent("VaultBoy-Recordings")
    }

    static func initialRecordingsDirectory(saved: String?, fallback: URL) -> URL {
        saved.map { URL(fileURLWithPath: $0) } ?? fallback
    }

    /// The stored model when it is still a known model, otherwise the default.
    static func initialModelName(stored: String?) -> String {
        let validStoredModel = stored.flatMap { name in
            ModelCatalog.knownModels.contains(where: { $0.filename == name }) ? name : nil
        }
        return validStoredModel ?? "asr4all-s"
    }

    /// The on-disk name a model resolves to, or the name itself when nothing resolves.
    static func resolvedModelName(_ name: String) -> String {
        ModelLocator.resolveModelPath(named: name).map { URL(fileURLWithPath: $0).lastPathComponent } ?? name
    }

    // MARK: - Dock icon

    static func activationPolicy(showDockIcon: Bool) -> NSApplication.ActivationPolicy {
        showDockIcon ? .regular : .accessory
    }

    static func loadAppIcon() -> NSImage? {
        Bundle.main.image(forResource: "AppIconMaster") ?? NSImage(contentsOfFile: "Resources/AppIconMaster.png") ?? Bundle.main.image(forResource: "AppIcon")
    }

    static func applyDockIconSetting(_ show: Bool, to host: DockIconHost) {
        let newPolicy = activationPolicy(showDockIcon: show)
        guard host.activationPolicy() != newPolicy else { return }
        host.setActivationPolicy(newPolicy)
        if show { host.applyAppIcon() }
        host.activateAndShowMainWindow()
    }

    private init() {
        self.currentHotkey = KeyboardShortcuts.getShortcut(for: .toggleDictation) ?? .default
        self.transcriptionLanguage = AppState.initialLanguage(stored: UserDefaults.standard.string(forKey: AppState.languageDefaultsKey))
        self.recordingsDirectory = AppState.initialRecordingsDirectory(
            saved: UserDefaults.standard.string(forKey: AppState.recordingsDirDefaultsKey),
            fallback: AppState.defaultRecordingsDirectory()
        )
        self.enableFinalizing = AppState.storedBool(AppState.finalizingDefaultsKey, default: false)
        self.showDockIcon = AppState.storedBool(AppState.showDockIconDefaultsKey, default: false)
        let initialModel = AppState.initialModelName(stored: UserDefaults.standard.string(forKey: AppState.selectedModelDefaultsKey))
        self.selectedModel = AppState.resolvedModelName(initialModel)
        self.copyToClipboard = AppState.storedBool(AppState.copyToClipboardDefaultsKey, default: true)
        self.saveRecordingsToDisk = AppState.storedBool(AppState.saveRecordingsToDiskDefaultsKey, default: false)

        GlobalHotkeyManager.shared.onHotkeyPressed = { [weak self] in
            self?.toggleRecording()
        }
        GlobalHotkeyManager.shared.onCancelPressed = { [weak self] in
            self?.cancelRecording()
        }
        GlobalHotkeyManager.shared.register(combination: currentHotkey)
        updateStatusPrompt()
    }

    public func changeRecordingsDirectory() {
        let panel = AppState.makeRecordingsDirectoryPanel(current: recordingsDirectory)
        applyChosenRecordingsDirectory(panel.runModal() == .OK ? panel.url : nil)
    }

    static func makeRecordingsDirectoryPanel(current: URL) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Folder"
        panel.directoryURL = current
        return panel
    }

    func applyChosenRecordingsDirectory(_ url: URL?) {
        guard let selectedURL = url else { return }
        self.recordingsDirectory = selectedURL
        try? FileManager.default.createDirectory(at: selectedURL, withIntermediateDirectories: true)
    }

    public func openRecordingsDirectory() {
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(recordingsDirectory)
    }

    public func updateStatusPrompt() {
        statusMessage = "Press \(currentHotkey.displayString) to dictate"
    }

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    // MARK: - Session helpers

    /// Whether `sessionID` is still the live, recording session (stale callbacks must drop their results).
    func isLiveSession(_ sessionID: UUID) -> Bool {
        activeSessionID == sessionID && isRecording
    }

    func showDictatingToast(text: String, audioLevel: Float) {
        ToastWindowController.shared.showToast(
            status: "Dictating (\(currentHotkey.displayString) finish • Esc cancel)",
            text: text,
            audioLevel: audioLevel
        )
    }

    /// Sets the status, shows an error toast and hides it again after 2.5 s.
    func showTransientError(status: String, toastStatus: String, text: String) {
        statusMessage = status
        ToastWindowController.shared.showToast(status: toastStatus, text: text, audioLevel: 0.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { ToastWindowController.shared.hideToast() }
    }

    // MARK: - Start

    public func startRecording() {
        LiveAudioStreamer.requestPermission { [weak self] granted in
            self?.beginRecording(permissionGranted: granted)
        }
    }

    func beginRecording(permissionGranted granted: Bool) {
        guard granted else {
            showTransientError(status: "Microphone access denied", toastStatus: "Microphone Access Denied", text: "Please enable microphone permission in System Settings.")
            return
        }
        guard let resolvedModel = ModelLocator.resolveModelPath(named: selectedModel) else {
            showTransientError(status: "No speech model found", toastStatus: "No speech model installed", text: "Open VoiceBoy settings to download a speech model.")
            return
        }
        adoptResolvedModelName(resolvedModel)
        startLiveSessionOrReportError(resolvedModel: resolvedModel)
    }

    func adoptResolvedModelName(_ resolvedModel: String) {
        let actualModelName = URL(fileURLWithPath: resolvedModel).lastPathComponent
        if selectedModel != actualModelName {
            selectedModel = actualModelName
        }
    }

    func startLiveSessionOrReportError(resolvedModel: String) {
        do {
            try startLiveSession(resolvedModel: resolvedModel)
        } catch {
            statusMessage = "Microphone error: \(error.localizedDescription)"
            isRecording = false
            activeSessionID = nil
        }
    }

    private func startLiveSession(resolvedModel: String) throws {
        let sessionID = UUID()
        activeSessionID = sessionID
        let sessionGen = AudioTranscriber.shared.abortAndAdvanceGeneration()
        _ = AudioTranscriber.shared.resetAbort(ifMatchingGeneration: sessionGen)
        liveSessionGeneration = sessionGen
        usingIncrementalAsr4allStream = ModelCatalog.isAsr4allBundle(at: resolvedModel)
        asr4allStreamStartedForSession = false
        asr4allLiveStreamDisabled = false
        liveText = ""
        statusMessage = "Recording..."
        isRecording = true

        // Monitor Escape key to allow instant dictation cancellation
        GlobalHotkeyManager.shared.startEscapeMonitoring()

        streamer.onVolumeChanged = { [weak self] level in
            DispatchQueue.main.async { self?.handleVolumeChange(level, sessionID: sessionID) }
        }
        streamer.onConfigurationChange = { [weak self] error in
            DispatchQueue.main.async { self?.handleAudioConfigurationChange(error, sessionID: sessionID) }
        }

        try streamer.start()

        committedPrefixText = ""
        committedSampleOffset = 0
        lastTranscribedSampleCount = 0

        // Show initial toast top-center
        showDictatingToast(text: "", audioLevel: 0.1)

        // Start incremental live transcription timer
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.runLiveCycle()
        }
    }

    func handleVolumeChange(_ level: Float, sessionID: UUID) {
        guard isLiveSession(sessionID) else { return }
        showDictatingToast(text: liveText, audioLevel: level)
    }

    func handleAudioConfigurationChange(_ error: Error?, sessionID: UUID) {
        guard isLiveSession(sessionID) else { return }
        if let err = error {
            statusMessage = "Audio device disconnected: \(err.localizedDescription)"
            cancelRecording()
        } else {
            statusMessage = "Audio device changed, recovered"
        }
    }

    // MARK: - Live cycle

    /// The session a live tick should work for, or nil when recording stopped or a chunk is still in flight.
    func liveCycleSessionID() -> UUID? {
        guard isRecording, !isTranscribingChunk else { return nil }
        return activeSessionID
    }

    func runLiveCycle() {
        guard let sessionID = liveCycleSessionID() else { return }
        if usingIncrementalAsr4allStream {
            runAsr4allLiveCycle(sessionID: sessionID)
        } else {
            runWhisperLiveCycle(sessionID: sessionID)
        }
    }

    func runAsr4allLiveCycle(sessionID: UUID) {
        let sessionGen = liveSessionGeneration
        guard !asr4allLiveStreamDisabled else { return }
        let totalCount = streamer.drainSamples(since: Int.max).totalCount
        guard AppState.hasEnoughNewAudio(totalCount - lastTranscribedSampleCount) else { return }

        let needsRestart = !asr4allStreamStartedForSession
        asr4allStreamStartedForSession = true
        isTranscribingChunk = true

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performAsr4allLiveStep(sessionID: sessionID, sessionGen: sessionGen, needsRestart: needsRestart)
        }
    }

    /// Background: advances the incremental ASR4ALL stream by the newly recorded audio.
    private func performAsr4allLiveStep(sessionID: UUID, sessionGen: UInt64, needsRestart: Bool) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
            return
        }
        deliverAsr4allLiveStep(sessionID: sessionID) {
            try AudioTranscriber.shared.stepAsr4allStream(
                modelPath: modelPath,
                tierName: "stream_c16r4",
                restartStream: needsRestart,
                expectedGeneration: sessionGen,
                sampleSliceProvider: { [weak self] fromOffset in
                    guard let self = self else { return [] }
                    return self.streamer.drainSamples(since: fromOffset).chunk
                }
            ).0
        }
    }

    /// Background: runs one live step and hands its text (or error) to the main thread.
    func deliverAsr4allLiveStep(sessionID: UUID, step: () throws -> String) {
        do {
            let fullText = try step()
            DispatchQueue.main.async { self.applyAsr4allLiveText(fullText, sessionID: sessionID) }
        } catch {
            let fatal = AppState.isFatalLiveStreamError(error)
            DispatchQueue.main.async { self.handleAsr4allLiveError(error, fatal: fatal, sessionID: sessionID) }
        }
    }

    func applyAsr4allLiveText(_ fullText: String, sessionID: UUID) {
        guard isLiveSession(sessionID) else {
            isTranscribingChunk = false
            return
        }
        liveText = fullText
        lastTranscribedSampleCount = streamer.drainSamples(since: Int.max).totalCount
        showDictatingToast(text: fullText, audioLevel: 0.2)
        isTranscribingChunk = false
    }

    func handleAsr4allLiveError(_ error: Error, fatal: Bool, sessionID: UUID) {
        isTranscribingChunk = false
        guard fatal, isLiveSession(sessionID) else { return }
        // Stop retrying (each retry re-runs model load + integrity hashing); stop() reports via finish.
        asr4allLiveStreamDisabled = true
        statusMessage = "Live preview unavailable: \(error.localizedDescription)"
    }

    func runWhisperLiveCycle(sessionID: UUID) {
        let sessionGen = liveSessionGeneration
        let samples = streamer.getSamplesSnapshot()
        // Track the active window start locally: the prefix commit updates committedSampleOffset
        // asynchronously on main, so reading it back later would re-transcribe (and duplicate)
        // the just-committed prefix.
        let activeStart = committedSampleOffset
        guard AppState.hasEnoughNewAudio(samples.count - activeStart) else { return }

        isTranscribingChunk = true
        let language = transcriptionLanguage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performWhisperLiveStep(samples: samples, activeStart: activeStart, sessionID: sessionID, sessionGen: sessionGen, language: language)
        }
    }

    /// Background: transcribes the active sliding window with the selected Whisper model.
    func performWhisperLiveStep(samples: [Float], activeStart: Int, sessionID: UUID, sessionGen: UInt64, language: String) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
            return
        }
        runWhisperLiveStep(samples: samples, activeStart: activeStart, sessionID: sessionID) { audio in
            try AudioTranscriber.shared.transcribe(
                audioData: audio,
                modelPath: modelPath,
                useDynamicContext: true,
                language: language,
                expectedGeneration: sessionGen
            )
        }
    }

    /// Background: commits a stable prefix if the window grew long, then transcribes the rest and posts it to main.
    func runWhisperLiveStep(samples: [Float], activeStart: Int, sessionID: UUID, transcribe: SliceTranscriber) {
        let windowStart = commitStablePrefixIfNeeded(samples: samples, activeStart: activeStart, sessionID: sessionID, transcribe: transcribe)
        let audio = AppState.trimmedAudio(Array(samples[windowStart..<samples.count]))
        do {
            let result = try transcribe(audio)
            DispatchQueue.main.async { self.applyWhisperLiveResult(result.text, totalCount: samples.count, sessionID: sessionID) }
        } catch {
            DispatchQueue.main.async { self.isTranscribingChunk = false }
        }
    }

    /// Issue 9: Sliding window & prefix stabilization.
    /// If active uncommitted audio exceeds ~6 seconds, find a natural pause and commit the prefix before it.
    /// Returns the start of the window still to transcribe (the split point once a prefix was committed).
    func commitStablePrefixIfNeeded(samples: [Float], activeStart: Int, sessionID: UUID, transcribe: SliceTranscriber) -> Int {
        let rate = AppState.sampleRate
        guard samples.count - activeStart >= rate * 6,
              let splitPoint = AudioLoader.findSilenceSplitPoint(samples: samples, sampleRate: rate, searchStart: activeStart + rate * 3, searchEnd: activeStart + rate * 5)
        else { return activeStart }
        guard let prefix = AppState.transcribePrefix(Array(samples[activeStart..<splitPoint]), with: transcribe) else { return activeStart }
        DispatchQueue.main.async { self.commitPrefix(prefix, splitPoint: splitPoint, sessionID: sessionID) }
        return splitPoint
    }

    func commitPrefix(_ prefix: String, splitPoint: Int, sessionID: UUID) {
        guard isLiveSession(sessionID) else { return }
        committedPrefixText = AppState.joinTranscript(prefix: committedPrefixText, active: prefix)
        committedSampleOffset = splitPoint
    }

    func applyWhisperLiveResult(_ text: String, totalCount: Int, sessionID: UUID) {
        guard isLiveSession(sessionID) else {
            isTranscribingChunk = false
            return
        }
        let activeText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = AppState.joinTranscript(prefix: committedPrefixText, active: activeText)
        liveText = fullText
        lastTranscribedSampleCount = totalCount
        showDictatingToast(text: fullText, audioLevel: 0.2)
        isTranscribingChunk = false
    }

    // MARK: - Cancel

    public func cancelRecording() {
        guard isRecording || activeSessionID != nil else { return }
        self.activeSessionID = nil
        self.liveSessionGeneration = AudioTranscriber.shared.abortAndAdvanceGeneration()
        AudioTranscriber.shared.cancelAsr4allStreamAsync()

        GlobalHotkeyManager.shared.stopEscapeMonitoring()
        liveTimer?.invalidate()
        liveTimer = nil
        streamer.stop()
        isRecording = false
        isTranscribingChunk = false
        liveText = ""
        committedPrefixText = ""
        committedSampleOffset = 0
        lastTranscribedSampleCount = 0
        usingIncrementalAsr4allStream = false
        asr4allStreamStartedForSession = false
        asr4allLiveStreamDisabled = false

        statusMessage = "Dictation cancelled (Esc)"
        ToastWindowController.shared.showToast(status: "Cancelled", text: "", audioLevel: 0.0)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            ToastWindowController.shared.hideToast()
        }
    }

    // MARK: - Stop & finalize

    public func stopRecording() {
        guard isRecording, let sessionID = self.activeSessionID else { return }
        let finalizeGen = haltLiveCapture()
        finishStoppedSession(samples: streamer.getSamplesSnapshot(), sessionID: sessionID, finalizeGen: finalizeGen)
    }

    /// Stops capture and the live timer and advances the generation token; returns the token for the final pass.
    private func haltLiveCapture() -> UInt64 {
        GlobalHotkeyManager.shared.stopEscapeMonitoring()
        liveTimer?.invalidate()
        liveTimer = nil
        streamer.stop()
        isRecording = false

        // Advance generation token so stale queued live chunks reject themselves cleanly inside queue.sync.
        // ASR4ALL streams must NOT abort an in-flight step: aborting discards the incremental stream and forces
        // finish() to re-feed the whole recording (O(N)); letting the step complete keeps finish() O(tail).
        // Whisper live chunks are independent batch passes, so aborting them frees the queue for the final pass.
        let finalizeGen = usingIncrementalAsr4allStream
            ? AudioTranscriber.shared.advanceGenerationWithoutAbort()
            : AudioTranscriber.shared.abortAndAdvanceGeneration()
        liveSessionGeneration = finalizeGen
        isTranscribingChunk = false
        return finalizeGen
    }

    func finishStoppedSession(samples: [Float], sessionID: UUID, finalizeGen: UInt64) {
        persistRecordingIfEnabled(samples)
        // Guard against zero recorded audio
        guard !samples.isEmpty else {
            finishWithoutAudio()
            return
        }
        guard !handOffLivePreviewOnStop(totalSamples: samples.count) else { return }
        startFinalPass(samples: samples, sessionID: sessionID, finalizeGen: finalizeGen)
    }

    /// Save recording in chosen recordings directory only if explicitly enabled (Issue 10)
    func persistRecordingIfEnabled(_ samples: [Float]) {
        if saveRecordingsToDisk && !samples.isEmpty {
            _ = streamer.saveWav(samples: samples, to: self.recordingsDirectory)
        }
    }

    private func finishWithoutAudio() {
        activeSessionID = nil
        AudioTranscriber.shared.cancelAsr4allStreamAsync()
        ToastWindowController.shared.hideToast()
        statusMessage = "No audio detected"
    }

    /// When Post-processing is OFF (!enableFinalizing): pastes the live transcript instantly if it already covers
    /// all recorded audio and returns true. Otherwise the words spoken after the last live cycle would be dropped,
    /// so the caller flushes the uncommitted tail (fast: at most a few seconds of audio) without the "Finalizing..." UI.
    /// When Post-processing is ON: shows the "Finalizing..." UI and returns false so a full final pass runs.
    func handOffLivePreviewOnStop(totalSamples: Int) -> Bool {
        let currentLive = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !enableFinalizing else {
            statusMessage = "Processing final transcript..."
            ToastWindowController.shared.showToast(status: "Finalizing...", text: liveText, audioLevel: 0.0)
            return false
        }
        guard AppState.shouldPasteLivePreviewOnStop(
            enableFinalizing: enableFinalizing,
            usingIncrementalAsr4allStream: usingIncrementalAsr4allStream,
            totalSamples: totalSamples,
            lastTranscribedSampleCount: lastTranscribedSampleCount,
            liveText: currentLive
        ) else { return false }
        activeSessionID = nil
        AudioTranscriber.shared.cancelAsr4allStreamAsync()
        lastTranscript = currentLive
        statusMessage = "Pasted live transcript"
        ToastWindowController.shared.hideToast {
            TextPaster.paste(text: currentLive, copyToClipboard: self.copyToClipboard)
        }
        return true
    }

    /// Runs the finalizing/flush pass asynchronously; expectedGeneration: finalizeGen safely resets abort inside queue.sync.
    private func startFinalPass(samples: [Float], sessionID: UUID, finalizeGen: UInt64) {
        let language = transcriptionLanguage
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.performFinalPass(samples: samples, sessionID: sessionID, finalizeGen: finalizeGen, language: language)
        }
    }

    /// Background: resolves the model and computes the final transcript.
    private func performFinalPass(samples: [Float], sessionID: UUID, finalizeGen: UInt64, language: String) {
        guard let modelPath = ModelLocator.resolveModelPath(named: selectedModel) else {
            DispatchQueue.main.async { self.reportMissingModelOnStop(sessionID: sessionID) }
            return
        }
        deliverFinalPass(sessionID: sessionID) {
            try self.finalTranscript(samples: samples, modelPath: modelPath, finalizeGen: finalizeGen, language: language)
        }
    }

    /// Background: runs the final pass and hands its transcript (or error) to the main thread.
    func deliverFinalPass(sessionID: UUID, compute: () throws -> (text: String, result: TranscriptionResult)) {
        do {
            let output = try compute()
            DispatchQueue.main.async { self.deliverFinalTranscript(output.text, result: output.result, sessionID: sessionID) }
        } catch {
            DispatchQueue.main.async { self.handleFinalPassError(error, sessionID: sessionID) }
        }
    }

    private func finalTranscript(samples: [Float], modelPath: String, finalizeGen: UInt64, language: String) throws -> (text: String, result: TranscriptionResult) {
        if ModelCatalog.isAsr4allBundle(at: modelPath) {
            return try finishAsr4allFinalPass(samples: samples, modelPath: modelPath, finalizeGen: finalizeGen)
        }
        return try whisperFinalTranscript(samples: samples) { audio in
            try AudioTranscriber.shared.transcribe(
                audioData: audio,
                modelPath: modelPath,
                useDynamicContext: true,
                language: language,
                expectedGeneration: finalizeGen
            )
        }
    }

    private func finishAsr4allFinalPass(samples: [Float], modelPath: String, finalizeGen: UInt64) throws -> (text: String, result: TranscriptionResult) {
        let dur = Double(samples.count) / Double(AppState.sampleRate)
        let result = try AudioTranscriber.shared.finishAsr4allStream(
            modelPath: modelPath,
            tierName: "stream_c16r4",
            originalDurationSec: dur,
            trimmedDurationSec: dur,
            expectedGeneration: finalizeGen,
            sampleSliceProvider: { fromOffset in AppState.sampleTail(samples, from: fromOffset) }
        )
        return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), result)
    }

    /// Whisper final pass: with a committed prefix only the remaining uncommitted tail audio is transcribed.
    func whisperFinalTranscript(samples: [Float], transcribe: SliceTranscriber) throws -> (text: String, result: TranscriptionResult) {
        let window = AppState.finalTranscriptionWindow(samples: samples, committedOffset: committedSampleOffset, committedPrefix: committedPrefixText)
        let result = try transcribe(AppState.trimmedAudio(window.samples))
        let activeText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (AppState.joinTranscript(prefix: window.prefix, active: activeText), result)
    }

    func reportMissingModelOnStop(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        showTransientError(status: "No speech model found", toastStatus: "No speech model found", text: "Download a model in settings to enable dictation.")
    }

    func deliverFinalTranscript(_ finalText: String, result: TranscriptionResult, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        lastTranscript = finalText

        if AppState.isPasteableTranscript(finalText) {
            statusMessage = "Done • \(result.humanReadableLatency) (\(result.humanReadableDuration))"
            // Close the toast BEFORE typing/pasting text into the active app
            ToastWindowController.shared.hideToast {
                TextPaster.paste(text: finalText, copyToClipboard: self.copyToClipboard)
            }
        } else {
            statusMessage = "No speech detected"
            ToastWindowController.shared.showToast(status: "No speech detected", text: "", audioLevel: 0.0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                ToastWindowController.shared.hideToast()
            }
        }
    }

    func handleFinalPassError(_ error: Error, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        ToastWindowController.shared.hideToast()
        statusMessage = AppState.finalPassErrorMessage(error)
    }
}

/// The application-wide effects of the "Show Dock icon" setting (NSApp in the app, a fake in tests).
protocol DockIconHost {
    func activationPolicy() -> NSApplication.ActivationPolicy
    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy)
    func applyAppIcon()
    func activateAndShowMainWindow()
}

struct NSAppDockIconHost: DockIconHost {
    func activationPolicy() -> NSApplication.ActivationPolicy { NSApp.activationPolicy() }

    func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        NSApp.setActivationPolicy(policy)
    }

    func applyAppIcon() {
        if let appIcon = AppState.loadAppIcon() {
            NSApp.applicationIconImage = appIcon
        }
    }

    func activateAndShowMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        AppDelegate.shared?.window?.makeKeyAndOrderFront(nil)
    }
}
