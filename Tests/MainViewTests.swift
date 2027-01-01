import Foundation
import Cocoa
import AVFoundation
import SwiftUI

// CRAP-driven tests for: MinimalMainView.swift, MainViewPresentation.swift, StatusBarController.swift
extension VoiceBoyTests {
    static func runMainViewTests() {
        print("\n[MainView] CRAP coverage tests...")
        testMainViewGenericHelpers()
        testMainViewStyling()
        testMainViewHeaderHints()
        testMainViewModelRows()
        testMainViewFooterAndPicker()
        testStatusBarClickRouting()
        testStatusBarToolTip()
        testStatusBarIconLoading()
    }

    private typealias P = MainViewPresentation

    static func testMainViewGenericHelpers() {
        assert(P.gate(5, when: true) == 5, "gate passes the value through when the condition holds")
        assert(P.gate(5, when: false) == nil, "gate hides the value when the condition fails")
        assert(P.gate(Optional<Int>.none, when: true) == nil, "gate keeps nil as nil")

        var value: String? = nil
        P.keepFirst(&value) { "inner" }
        assert(value == "inner", "keepFirst adopts the next value when empty")
        var nextCalled = false
        P.keepFirst(&value) { nextCalled = true; return "outer" }
        assert(value == "inner" && !nextCalled, "keepFirst keeps the innermost value and does not evaluate the next one")
        var empty: String? = nil
        P.keepFirst(&empty) { nil }
        assert(empty == nil, "keepFirst stays nil when nothing is offered")

        assert(P.hoverTip(isHovered: true, text: "Tip") { 1 } == 1, "hoverTip builds the tip when hovered with text")
        assert(P.hoverTip(isHovered: false, text: "Tip") { 1 } == nil, "hoverTip is nil when not hovered")
        assert(P.hoverTip(isHovered: true, text: "") { 1 } == nil, "hoverTip is nil for empty text")
    }

    static func testMainViewStyling() {
        assert(P.foreground(highlighted: true) == MinimalMainView.textBright, "highlighted foreground is bright")
        assert(P.foreground(highlighted: false) == MinimalMainView.textGray, "plain foreground is gray")
        assert(P.background(active: true) == MinimalMainView.bgActive, "active background uses bgActive")
        assert(P.background(active: false) == Color.clear, "inactive background is clear")
        assert(P.weight(selected: true) == .semibold, "selected weight is semibold")
        assert(P.weight(selected: false) == .medium, "unselected weight is medium")
        assert(P.specsOpacity(selected: true) == 0.85, "selected specs opacity")
        assert(P.specsOpacity(selected: false) == 0.70, "unselected specs opacity")
        assert(P.either(false, true) && P.either(true, false) && !P.either(false, false), "either is a logical or")
        assert(P.toggleIcon(isOn: true, on: "a.fill", off: "a") == "a.fill", "toggle icon uses the active symbol when on")
        assert(P.toggleIcon(isOn: false, on: "a.fill", off: "a") == "a", "toggle icon uses the plain symbol when off")
    }

    static func testMainViewHeaderHints() {
        assert(P.appIconImage(bundle: .main, resourcesDir: "Resources") != nil, "app icon loads from the dev Resources folder")
        assert(P.appIconImage(bundle: .main, resourcesDir: "/nonexistent-voiceboy") == nil, "app icon is nil when nothing is found")

        assert(P.clipboardHint(isOn: true) == "Copy to clipboard: On — keeps transcript on clipboard", "clipboard hint on")
        assert(P.clipboardHint(isOn: false) == "Copy to clipboard: Off — restores prior clipboard", "clipboard hint off")
        assert(P.postProcessingHint(isOn: true) == "Post-processing: On — full finalizing pass for best accuracy", "post-processing hint on")
        assert(P.postProcessingHint(isOn: false) == "Post-processing: Off — fastest live paste", "post-processing hint off")
        assert(P.dockIconHint(isOn: true) == "Dock icon: Shown", "dock hint on")
        assert(P.dockIconHint(isOn: false) == "Dock icon: Hidden (Menu bar only)", "dock hint off")
        assert(P.saveAudioHint(isOn: true, path: "~/Rec") == "Save audio: On (~/Rec)", "save audio hint on")
        assert(P.saveAudioHint(isOn: false, path: "~/Rec") == "Save audio: Off", "save audio hint off")
        assert(P.languageHint(name: "Polish", applies: true) == "Language: Polish — click to change", "language hint for multilingual model")
        assert(P.languageHint(name: "Polish", applies: false)
               == "Language: Polish — used by multilingual models (current model is English-only)", "language hint for English-only model")

        assert(P.abbreviatedPath("/Users/x/Rec", home: "/Users/x") == "~/Rec", "home prefix is abbreviated to ~")
        assert(P.abbreviatedPath("/tmp/Rec", home: "/Users/x") == "/tmp/Rec", "paths outside home are unchanged")
        assert(P.compactSpecs("39M params (~75 MB)") == "39M · 75 MB", "specs are compacted")
    }

    static func testMainViewModelRows() {
        assert(P.isRowSelected(selectedModel: "a", filename: "a", isDownloaded: true), "downloaded selected model is selected")
        assert(!P.isRowSelected(selectedModel: "a", filename: "a", isDownloaded: false), "missing model is never selected")
        assert(!P.isRowSelected(selectedModel: "a", filename: "b", isDownloaded: true), "other model is not selected")
        assert(P.dividerOpacity(isSelected: true, isNextSelected: false) == 0, "divider hidden after a selected row")
        assert(P.dividerOpacity(isSelected: false, isNextSelected: true) == 0, "divider hidden before a selected row")
        assert(P.dividerOpacity(isSelected: false, isNextSelected: false) == 1, "divider shown between plain rows")

        let whisper = P.modelKind(engine: .whisper, filename: "ggml-base.bin", languageName: "Polish")
        assert(whisper.icon == "globe" && whisper.hint == "Multilingual · Polish", "whisper models are multilingual")
        let plus = P.modelKind(engine: .asr4all, filename: "model-plus", languageName: "Polish")
        assert(plus.icon == "person.2.fill" && plus.hint == "English streaming + speaker diarization", "-plus models diarize")
        let plain = P.modelKind(engine: .asr4all, filename: "model", languageName: "Polish")
        assert(plain.icon == "waveform" && plain.hint == "English streaming + punctuation", "other streaming models")

        func state(_ downloaded: Bool, _ downloading: Bool, _ selected: Bool) -> ModelRowState {
            ModelRowState(isDownloaded: downloaded, isDownloading: downloading, isSelected: selected, progress: 0.5)
        }
        assert(P.modelActionHint(state(true, false, true)) == "Active model · right-click to delete", "action hint for the active model")
        assert(P.modelActionHint(state(true, false, false)) == "Click to select · right-click to delete", "action hint for a downloaded model")
        assert(P.modelActionHint(state(false, true, false)) == "Downloading…", "action hint while downloading")
        assert(P.modelActionHint(state(false, false, false)) == "Click to download", "action hint for a missing model")

        assert(P.modelTapAction(isDownloaded: true, isDownloading: false) == .select, "tap selects a downloaded model")
        assert(P.modelTapAction(isDownloaded: false, isDownloading: true) == .none, "tap does nothing while downloading")
        assert(P.modelTapAction(isDownloaded: false, isDownloading: false) == .download, "tap downloads a missing model")

        var log: [String] = []
        P.performModelTap(state(true, false, false), select: { log.append("select") }, download: { log.append("download") })
        P.performModelTap(state(false, false, false), select: { log.append("select") }, download: { log.append("download") })
        P.performModelTap(state(false, true, false), select: { log.append("select") }, download: { log.append("download") })
        assert(log == ["select", "download"], "performModelTap runs exactly the matching action")

        assert(P.progressLabel(0.5) == "50%" && P.progressLabel(0.999) == "99%", "progress label truncates to whole percent")
    }

    static func testMainViewFooterAndPicker() {
        assert(P.visibleError(nil) == nil, "no footer error without a message")
        assert(P.visibleError("") == nil, "no footer error for an empty message")
        assert(P.visibleError("Boom") == "Boom", "footer shows a non-empty error")

        assert(P.languagePickerX(cellMidX: 200, width: 168, containerWidth: 460) == 116, "picker centred under the cell")
        assert(P.languagePickerX(cellMidX: 10, width: 168, containerWidth: 460) == 14, "picker clamped to the left edge")
        assert(P.languagePickerX(cellMidX: 450, width: 168, containerWidth: 460) == 278, "picker clamped to the right edge")

        let langs = AppState.supportedLanguages
        assert(P.isLastLanguage(langs.last!.code, in: langs), "last language is detected")
        assert(!P.isLastLanguage(langs.first!.code, in: langs), "first language is not last")
        assert(!P.isLastLanguage("en", in: []), "nothing is last in an empty list")
    }

    private static func mouseEvent(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
    }

    static func testStatusBarClickRouting() {
        typealias S = StatusBarController
        assert(S.clickAction(for: nil) == .showWindow, "no current event opens the window")
        assert(S.clickAction(for: mouseEvent(.leftMouseUp)) == .showWindow, "left click opens the window")
        assert(S.clickAction(for: mouseEvent(.rightMouseUp)) == .showMenu, "right click opens the menu")
        assert(S.clickAction(for: mouseEvent(.leftMouseUp, .control)) == .showMenu, "control-click opens the menu")
        assert(S.isContextClick(type: .rightMouseUp, modifiers: []), "right mouse up is a context click")
        assert(!S.isContextClick(type: .leftMouseUp, modifiers: [.command]), "command-left click is not a context click")

        let menu = StatusBarController.shared.buildContextMenu()
        assert(menu.items.map(\.title) == ["Open VoiceBoy", "", "Quit VoiceBoy"], "context menu lists open, separator, quit")
    }

    static func testStatusBarToolTip() {
        typealias S = StatusBarController
        assert(S.toolTip(model: "voice-input-multilingual-244.bin", languageCode: "pl")
               == "VoiceBoy\nModel: Multilingual-244\nLanguage: Polish", "multilingual model shows its name and the chosen language")
        assert(S.toolTip(model: "voice-input-multilingual-74.bin", languageCode: "en")
               == "VoiceBoy\nModel: Multilingual-74\nLanguage: English", "English chosen on a multilingual model")
        assert(S.toolTip(model: "asr4all-s", languageCode: "pl")
               == "VoiceBoy\nModel: ASR4ALL Small (English)\nLanguage: English", "English-only model ignores the language setting")
        assert(S.toolTip(model: "custom.bin", languageCode: "xx")
               == "VoiceBoy\nModel: custom.bin\nLanguage: English", "unknown model shows its filename; unknown language falls back to the first")
    }

    static func testStatusBarIconLoading() {
        typealias S = StatusBarController
        assert(S.iconName(isRecording: true) == "StatusBarIcon-Recording", "recording icon name")
        assert(S.iconName(isRecording: false) == "StatusBarIcon", "idle icon name")
        assert(S.fallbackSymbolName(isRecording: true) == "record.circle.fill", "recording fallback symbol")
        assert(S.fallbackSymbolName(isRecording: false) == "waveform", "idle fallback symbol")

        let idle = S.loadVoiceBoyIcon(isRecording: false, bundle: .main, resourcesDir: "Resources")
        assert(idle.size == NSSize(width: 18, height: 18) && idle.isTemplate, "idle icon from Resources is 18pt template")
        assert(idle.representations.count >= 2, "idle icon gets its @2x representation")
        let rec = S.loadVoiceBoyIcon(isRecording: true, bundle: .main, resourcesDir: "Resources")
        assert(rec.size == NSSize(width: 18, height: 18) && !rec.isTemplate, "recording icon is 18pt, not a template")

        let fallback = S.loadVoiceBoyIcon(isRecording: false, bundle: .main, resourcesDir: "/nonexistent-voiceboy")
        assert(fallback.isTemplate && fallback.isValid, "missing resources fall back to a template SF Symbol")
        assert(S.fallbackIcon(isRecording: true).isValid, "recording fallback symbol loads")

        // A folder with only the 1x file: loads it without an @2x representation.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-icon-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        if let png = try? Data(contentsOf: URL(fileURLWithPath: "Resources/StatusBarIcon.png")) {
            try? png.write(to: dir.appendingPathComponent("Solo.png"))
        }
        let solo = S.localIcon(named: "Solo", in: dir.path)
        assert(solo != nil && solo!.representations.count == 1, "1x-only icon loads without @2x")
        assert(S.localIcon(named: "Missing", in: dir.path) == nil, "missing icon file yields nil")
        assert(S.fileData(at: dir.appendingPathComponent("Missing.png").path) == nil, "fileData is nil for a missing file")

        let button = NSButton(frame: .zero)
        S.applyIcon(to: button, isRecording: true)
        assert(button.image != nil && button.contentTintColor == .systemRed, "recording icon is tinted red")
        S.applyIcon(to: button, isRecording: false)
        assert(button.image != nil && button.contentTintColor == nil, "idle icon has no tint")
    }
}
