import Foundation
import Cocoa
import Carbon
import AVFoundation

// CRAP-driven tests for: KeyboardShortcuts.swift, GlobalHotkeyManager.swift
extension VoiceBoyTests {
    static func runHotkeyTests() {
        print("\n[Hotkey] CRAP coverage tests...")
        testHotkeyValidationErrors()
        testHotkeyModifierRules()
        testHotkeyKeyNames()
        testHotkeyBuild()
        testHotkeyValidateEvent()
        testRecordingActions()
        testShortcutStorage()
        testRecorderCocoa()
        testGlobalHotkeyDecoding()
    }

    private static func hotkeyKeyEvent(_ keyCode: Int, _ flags: NSEvent.ModifierFlags, _ chars: String) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(keyCode))
    }

    private static func testHotkeyValidationErrors() {
        assert(HotkeyValidationError.noModifier.errorDescription?.hasPrefix("Must use a modifier key") == true,
               "[Hotkey] noModifier has its message")
        assert(HotkeyValidationError.shiftOnly.errorDescription?.hasPrefix("Shift (⇧) alone is not allowed") == true,
               "[Hotkey] shiftOnly has its message")
        assert(HotkeyValidationError.noKey.errorDescription == "Please press a key together with your modifier.",
               "[Hotkey] noKey has its message")
    }

    private static func testHotkeyModifierRules() {
        assert(HotkeyValidator.modifierError([]) == .noModifier, "[Hotkey] no modifier is rejected")
        assert(HotkeyValidator.modifierError(.shift) == .shiftOnly, "[Hotkey] Shift alone is rejected")
        assert(HotkeyValidator.modifierError([.shift, .option]) == nil, "[Hotkey] Shift with Option is accepted")
        assert(HotkeyValidator.modifierError(.command) == nil, "[Hotkey] Command alone is accepted")

        let all = HotkeyValidator.carbonModifiers([.command, .control, .option, .shift])
        assert(all.display == "⌃⌥⌘⇧", "[Hotkey] modifier symbols are in ⌃⌥⌘⇧ order (got \(all.display))")
        assert(all.carbon == UInt32(controlKey | optionKey | cmdKey | shiftKey), "[Hotkey] all Carbon modifier bits set")
        let opt = HotkeyValidator.carbonModifiers(.option)
        assert(opt.carbon == UInt32(optionKey) && opt.display == "⌥", "[Hotkey] Option alone maps to optionKey / ⌥")
        let none = HotkeyValidator.carbonModifiers([])
        assert(none.carbon == 0 && none.display.isEmpty, "[Hotkey] no modifiers map to nothing")
    }

    private static func testHotkeyKeyNames() {
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_ANSI_LeftBracket), characters: "x") == "[",
               "[Hotkey] table names win over characters")
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_ANSI_Backslash), characters: nil) == "\\",
               "[Hotkey] backslash is named")
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_F12), characters: nil) == "F12", "[Hotkey] F12 is named")
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_Space), characters: " ") == "Space", "[Hotkey] Space is named")
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_ANSI_A), characters: "a") == "a",
               "[Hotkey] other keys use their characters")
        assert(HotkeyValidator.keycodeToString(keyCode: UInt16(kVK_ANSI_A), characters: "") == "Key(0)",
               "[Hotkey] empty characters fall back to Key(code)")
        assert(HotkeyValidator.keycodeToString(keyCode: 200, characters: nil) == "Key(200)",
               "[Hotkey] missing characters fall back to Key(code)")
        assert(HotkeyValidator.keyNames.count == 33, "[Hotkey] all 33 named keys are in the table")
        assert(HotkeyValidator.nonEmpty("a") == "a" && HotkeyValidator.nonEmpty("") == nil && HotkeyValidator.nonEmpty(nil) == nil,
               "[Hotkey] nonEmpty keeps only non-empty text")
        assert(HotkeyValidator.formatKey("a") == "A" && HotkeyValidator.formatKey("Space") == "Space",
               "[Hotkey] single characters are uppercased, names kept")
    }

    private static func testHotkeyBuild() {
        let ok = HotkeyValidator.build(keyCode: UInt16(kVK_ANSI_LeftBracket), modifierFlags: [.option, .capsLock], characters: "[")
        assert((try? ok.get()) == .default, "[Hotkey] ⌥[ builds the default combination (caps lock ignored)")
        let cmdShiftA = try? HotkeyValidator.build(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [.command, .shift], characters: "a").get()
        assert(cmdShiftA?.characters == "⌘⇧A" && cmdShiftA?.keyCode == UInt32(kVK_ANSI_A)
               && cmdShiftA?.carbonModifiers == UInt32(cmdKey | shiftKey), "[Hotkey] ⌘⇧A builds with uppercased key")
        let none = HotkeyValidator.build(keyCode: UInt16(kVK_ANSI_A), modifierFlags: [], characters: "a")
        assert(isFailure(none, .noModifier), "[Hotkey] build without modifier fails with noModifier")
        let shift = HotkeyValidator.build(keyCode: UInt16(kVK_ANSI_A), modifierFlags: .shift, characters: "a")
        assert(isFailure(shift, .shiftOnly), "[Hotkey] build with only Shift fails with shiftOnly")
    }

    private static func isFailure(_ result: Result<HotkeyCombination, HotkeyValidationError>, _ expected: HotkeyValidationError) -> Bool {
        if case .failure(let error) = result { return error == expected }
        return false
    }

    private static func testHotkeyValidateEvent() {
        guard let event = hotkeyKeyEvent(kVK_ANSI_K, [.control], "k") else {
            assert(false, "[Hotkey] could not construct an NSEvent")
            return
        }
        let combo = try? HotkeyValidator.validateAndBuild(event: event).get()
        assert(combo?.characters == "⌃K", "[Hotkey] validateAndBuild reads the event (got \(combo?.characters ?? "nil"))")
    }

    private static func testRecordingActions() {
        typealias R = KeyboardShortcuts.RecorderCocoa
        assert(R.recordingAction(type: .flagsChanged, keyCode: 0, modifierFlags: .command, characters: nil) == nil,
               "[Hotkey] non-keyDown events pass through")
        assert(R.recordingAction(type: .keyDown, keyCode: UInt16(kVK_Escape), modifierFlags: [], characters: nil) == .cancel,
               "[Hotkey] bare Escape cancels recording")
        assert(R.recordingAction(type: .keyDown, keyCode: UInt16(kVK_Delete), modifierFlags: [], characters: nil) == .resetToDefault,
               "[Hotkey] bare Delete resets to default")
        assert(R.recordingAction(type: .keyDown, keyCode: UInt16(kVK_ForwardDelete), modifierFlags: .capsLock, characters: nil) == .resetToDefault,
               "[Hotkey] bare Forward Delete resets to default")
        let cmdEsc = R.recordingAction(type: .keyDown, keyCode: UInt16(kVK_Escape), modifierFlags: .command, characters: nil)
        assert(cmdEsc == .apply(HotkeyCombination(keyCode: UInt32(kVK_Escape), carbonModifiers: UInt32(cmdKey), characters: "⌘Esc")),
               "[Hotkey] ⌘Escape is recorded as a shortcut")
        assert(R.recordingAction(type: .keyDown, keyCode: UInt16(kVK_ANSI_A), modifierFlags: [], characters: "a") == .reject,
               "[Hotkey] unmodified letter is rejected")
        assert(R.bareKeyAction(keyCode: UInt16(kVK_ANSI_A), modifierFlags: []) == nil, "[Hotkey] plain letter has no bare-key action")
        assert(R.bareKeyAction(keyCode: UInt16(kVK_Escape), modifierFlags: .option) == nil, "[Hotkey] modified Escape has no bare-key action")
        if let event = hotkeyKeyEvent(kVK_Escape, [], "\u{1b}") {
            assert(R.recordingAction(for: event) == .cancel, "[Hotkey] recordingAction(for:) reads the NSEvent")
        }
        let flags = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0,
                                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 56)
        if let flags = flags {
            assert(R.recordingAction(for: flags) == nil, "[Hotkey] flagsChanged NSEvent passes through")
        }
        let shown = R.displayText(isRecording: true, current: .default, fallback: .default)
        assert(shown.text.isEmpty && shown.placeholder == "Press shortcut…", "[Hotkey] recording shows the prompt")
        let custom = HotkeyCombination(keyCode: 0, carbonModifiers: UInt32(cmdKey), characters: "⌘A")
        assert(R.displayText(isRecording: false, current: custom, fallback: .default) == ("⌘A", ""), "[Hotkey] current shortcut is shown")
        assert(R.displayText(isRecording: false, current: nil, fallback: .default) == ("⌥[", ""), "[Hotkey] default shown when none set")
    }

    private static func testShortcutStorage() {
        let name = KeyboardShortcuts.Name("voiceboyTest-\(UUID().uuidString)")
        let custom = HotkeyCombination(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: UInt32(cmdKey), characters: "⌘B")
        var notified = 0
        let obs = NotificationCenter.default.addObserver(forName: .keyboardShortcutDidChange, object: nil, queue: nil) { note in
            if note.object as? KeyboardShortcuts.Name == name { notified += 1 }
        }
        KeyboardShortcuts.setShortcut(custom, for: name)
        assert(KeyboardShortcuts.getShortcut(for: name) == custom, "[Hotkey] stored shortcut is read back")
        KeyboardShortcuts.setShortcut(nil, for: name)
        assert(KeyboardShortcuts.getShortcut(for: name) == .default, "[Hotkey] removed shortcut falls back to default")
        assert(UserDefaults.standard.data(forKey: "KeyboardShortcut_\(name.rawValue)") == nil, "[Hotkey] removal clears the defaults key")
        assert(notified == 2, "[Hotkey] each change posts a notification (got \(notified))")
        NotificationCenter.default.removeObserver(obs)
    }

    private static func testRecorderCocoa() {
        let name = KeyboardShortcuts.Name("voiceboyTestRecorder-\(UUID().uuidString)")
        defer { UserDefaults.standard.removeObject(forKey: "KeyboardShortcut_\(name.rawValue)") }
        var changes: [HotkeyCombination?] = []
        let recorder = KeyboardShortcuts.RecorderCocoa(for: name, defaultShortcut: .default) { changes.append($0) }
        var beeps = 0
        recorder.beep = { beeps += 1 }
        assert(recorder.stringValue == "⌥[" && !recorder.isRecording, "[Hotkey] recorder starts showing the default")
        assert((recorder.cell as? NSSearchFieldCell)?.cancelButtonCell == nil, "[Hotkey] recorder strips the cancel button")
        assert(recorder.intrinsicContentSize.height == 18, "[Hotkey] recorder is 18pt tall")

        // Not recording: events pass through untouched
        let event = hotkeyKeyEvent(kVK_ANSI_A, [.command], "a")
        if let event = event {
            assert(recorder.handleRecordingEvent(event) === event, "[Hotkey] idle recorder passes events through")
            assert(KeyboardShortcuts.RecorderCocoa.route(event, to: nil) === event, "[Hotkey] events pass through a released recorder")
        }

        recorder.startRecording()
        recorder.startRecording() // second call is a no-op
        assert(recorder.isRecording && recorder.placeholderString == "Press shortcut…", "[Hotkey] recording shows the prompt")
        if let event = event {
            assert(KeyboardShortcuts.RecorderCocoa.route(event, to: recorder) == nil, "[Hotkey] recording consumes a valid shortcut")
        }
        let cmdA = HotkeyCombination(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(cmdKey), characters: "⌘A")
        assert(!recorder.isRecording && recorder.currentShortcut == cmdA && recorder.stringValue == "⌘A",
               "[Hotkey] recorded shortcut is applied and shown")
        assert(KeyboardShortcuts.getShortcut(for: name) == cmdA, "[Hotkey] recorded shortcut is persisted")

        recorder.startRecording()
        recorder.perform(.reject)
        assert(beeps == 1 && recorder.isRecording, "[Hotkey] rejected key beeps and keeps recording")
        recorder.perform(.cancel)
        assert(!recorder.isRecording && recorder.currentShortcut == cmdA, "[Hotkey] cancel stops recording without changing")

        recorder.startRecording()
        recorder.perform(.resetToDefault)
        assert(!recorder.isRecording && recorder.currentShortcut == .default, "[Hotkey] Delete resets to default")

        recorder.startRecording()
        recorder.cancelOperation(nil)
        assert(!recorder.isRecording, "[Hotkey] cancelOperation stops recording")
        KeyboardShortcuts.setShortcut(cmdA, for: name)
        recorder.shortcutDidChange(Notification(name: .keyboardShortcutDidChange, object: name), watching: name)
        assert(recorder.currentShortcut == cmdA, "[Hotkey] recorder follows changes to its shortcut")
        let other = KeyboardShortcuts.Name("other")
        recorder.shortcutDidChange(Notification(name: .keyboardShortcutDidChange, object: other), watching: name)
        assert(recorder.currentShortcut == cmdA, "[Hotkey] recorder ignores other shortcuts")
        recorder.cancelOperation(nil)
        assert(recorder.currentShortcut == .default, "[Hotkey] cancelOperation when idle resets to default")
        assert(changes.count == 3, "[Hotkey] onChange fires for record, reset and cancel-reset (got \(changes.count))")
        recorder.stopRecording() // no-op when idle
    }

    private static func testGlobalHotkeyDecoding() {
        typealias G = GlobalHotkeyManager
        assert(G.callback(forHotKeyID: 1) == \GlobalHotkeyManager.onHotkeyPressed, "[Hotkey] ID 1 fires the dictation hotkey")
        assert(G.callback(forHotKeyID: 2) == \GlobalHotkeyManager.onCancelPressed, "[Hotkey] ID 2 fires cancel")
        assert(G.callback(forHotKeyID: 3) == nil && G.callback(forHotKeyID: nil) == nil, "[Hotkey] other IDs fire nothing")
        assert(G.handleCarbonEvent(nil) == noErr, "[Hotkey] nil Carbon event is ignored")
        G.dispatch(nil)

        var ref: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &ref)
        if let ref = ref {
            assert(G.hotKeyID(from: ref) == nil, "[Hotkey] event without a hotkey ID decodes to nil")
            var id = EventHotKeyID(signature: OSType(0x54524258), id: 7)
            SetEventParameter(ref, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              MemoryLayout<EventHotKeyID>.size, &id)
            assert(G.hotKeyID(from: ref) == 7, "[Hotkey] hotkey ID is decoded from the Carbon event")
            assert(G.handleCarbonEvent(ref) == noErr, "[Hotkey] unknown hotkey ID is handled without error")
            ReleaseEvent(ref)
        } else {
            assert(false, "[Hotkey] could not create a Carbon event")
        }

        assert(G.isBareEscape(keyCode: UInt16(kVK_Escape), modifierFlags: .capsLock), "[Hotkey] Escape (caps lock ignored) is bare")
        assert(!G.isBareEscape(keyCode: UInt16(kVK_Escape), modifierFlags: .command), "[Hotkey] ⌘Escape is not bare")
        assert(!G.isBareEscape(keyCode: UInt16(kVK_ANSI_A), modifierFlags: []), "[Hotkey] other keys are not Escape")
        if let esc = hotkeyKeyEvent(kVK_Escape, [], "\u{1b}") {
            assert(G.isBareEscape(esc), "[Hotkey] isBareEscape reads the NSEvent")
        }
    }
}
