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
            DockIcon.applyDockIconSetting(showDockIcon, to: NSAppDockIconHost())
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

    private init() {
        self.currentHotkey = KeyboardShortcuts.getShortcut(for: .toggleDictation) ?? .default
        self.transcriptionLanguage = StoredSettings.initialLanguage(stored: UserDefaults.standard.string(forKey: AppState.languageDefaultsKey))
        self.recordingsDirectory = StoredSettings.initialRecordingsDirectory(
            saved: UserDefaults.standard.string(forKey: AppState.recordingsDirDefaultsKey),
            fallback: StoredSettings.defaultRecordingsDirectory()
        )
        self.enableFinalizing = StoredSettings.storedBool(AppState.finalizingDefaultsKey, default: false)
        self.showDockIcon = StoredSettings.storedBool(AppState.showDockIconDefaultsKey, default: false)
        let initialModel = StoredSettings.initialModelName(stored: UserDefaults.standard.string(forKey: AppState.selectedModelDefaultsKey))
        self.selectedModel = StoredSettings.resolvedModelName(initialModel)
        self.copyToClipboard = StoredSettings.storedBool(AppState.copyToClipboardDefaultsKey, default: true)
        self.saveRecordingsToDisk = StoredSettings.storedBool(AppState.saveRecordingsToDiskDefaultsKey, default: false)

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
}
