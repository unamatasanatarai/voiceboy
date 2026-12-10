import Cocoa
import Carbon
import SwiftUI

// MARK: - Hotkey Validation (Rule: Must use modifier; Shift alone forbidden)
public enum HotkeyValidationError: LocalizedError {
    case noModifier
    case shiftOnly
    case noKey
    
    private static let messages: [HotkeyValidationError: String] = [
        .noModifier: "Must use a modifier key (⌘ Command, ⌃ Control, or ⌥ Option).",
        .shiftOnly: "Shift (⇧) alone is not allowed. Shift must be accompanied by another modifier key (⌘, ⌃, or ⌥).",
        .noKey: "Please press a key together with your modifier."
    ]
    
    public var errorDescription: String? {
        Self.messages[self]
    }
}

public struct HotkeyValidator {
    /// The modifier keys that take part in a hotkey.
    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    
    /// Modifier flag → Carbon modifier bit and display symbol, in display order (⌃⌥⌘⇧).
    static let modifierTable: [(flag: NSEvent.ModifierFlags, carbon: UInt32, symbol: String)] = [
        (.control, UInt32(controlKey), "⌃"),
        (.option, UInt32(optionKey), "⌥"),
        (.command, UInt32(cmdKey), "⌘"),
        (.shift, UInt32(shiftKey), "⇧")
    ]
    
    /// Display names for keys whose characters are not a good label.
    static let keyNames: [Int: String] = [
        kVK_ANSI_LeftBracket: "[",
        kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'",
        kVK_ANSI_Comma: ",",
        kVK_ANSI_Period: ".",
        kVK_ANSI_Slash: "/",
        kVK_ANSI_Equal: "=",
        kVK_ANSI_Minus: "-",
        kVK_ANSI_Grave: "`",
        kVK_Space: "Space",
        kVK_Return: "Return",
        kVK_Tab: "Tab",
        kVK_Escape: "Esc",
        kVK_Delete: "Delete",
        kVK_ForwardDelete: "FwdDel",
        kVK_LeftArrow: "←",
        kVK_RightArrow: "→",
        kVK_UpArrow: "↑",
        kVK_DownArrow: "↓",
        kVK_F1: "F1",
        kVK_F2: "F2",
        kVK_F3: "F3",
        kVK_F4: "F4",
        kVK_F5: "F5",
        kVK_F6: "F6",
        kVK_F7: "F7",
        kVK_F8: "F8",
        kVK_F9: "F9",
        kVK_F10: "F10",
        kVK_F11: "F11",
        kVK_F12: "F12"
    ]
    
    public static func validateAndBuild(event: NSEvent) -> Result<HotkeyCombination, HotkeyValidationError> {
        build(keyCode: event.keyCode, modifierFlags: event.modifierFlags, characters: event.charactersIgnoringModifiers)
    }
    
    static func build(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, characters: String?) -> Result<HotkeyCombination, HotkeyValidationError> {
        let flags = modifierFlags.intersection(relevantModifiers)
        if let error = modifierError(flags) {
            return .failure(error)
        }
        let keyChar = keycodeToString(keyCode: keyCode, characters: characters)
        guard !keyChar.isEmpty else {
            return .failure(.noKey)
        }
        let mods = carbonModifiers(flags)
        return .success(HotkeyCombination(
            keyCode: UInt32(keyCode),
            carbonModifiers: mods.carbon,
            characters: mods.display + formatKey(keyChar)
        ))
    }
    
    /// Rule: a modifier is required, and Shift must be accompanied by ⌘, ⌃ or ⌥.
    /// `flags` must already be limited to `relevantModifiers`.
    static func modifierError(_ flags: NSEvent.ModifierFlags) -> HotkeyValidationError? {
        if flags.isEmpty {
            return .noModifier
        }
        return flags == .shift ? .shiftOnly : nil
    }
    
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> (carbon: UInt32, display: String) {
        var carbon: UInt32 = 0
        var display = ""
        for entry in modifierTable where flags.contains(entry.flag) {
            carbon |= entry.carbon
            display += entry.symbol
        }
        return (carbon, display)
    }
    
    static func formatKey(_ keyChar: String) -> String {
        keyChar.count == 1 ? keyChar.uppercased() : keyChar
    }
    
    static func keycodeToString(keyCode: UInt16, characters: String?) -> String {
        keyNames[Int(keyCode)] ?? nonEmpty(characters) ?? "Key(\(keyCode))"
    }
    
    static func nonEmpty(_ text: String?) -> String? {
        text?.isEmpty == false ? text : nil
    }
}

// MARK: - KeyboardShortcuts API & Architecture (Matching sindresorhus/KeyboardShortcuts style)
public enum KeyboardShortcuts {
    public struct Name: RawRepresentable, Hashable, Equatable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public init(_ rawValue: String) { self.rawValue = rawValue }
    }
    
    public typealias Shortcut = HotkeyCombination
    
    public static func getShortcut(for name: Name) -> Shortcut? {
        let key = "KeyboardShortcut_\(name.rawValue)"
        if let data = UserDefaults.standard.data(forKey: key),
           let combo = try? JSONDecoder().decode(Shortcut.self, from: data) {
            return combo
        }
        return .default
    }
    
    public static func setShortcut(_ shortcut: Shortcut?, for name: Name) {
        let key = "KeyboardShortcut_\(name.rawValue)"
        if let shortcut = shortcut {
            store(shortcut, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
        NotificationCenter.default.post(name: .keyboardShortcutDidChange, object: name)
    }
    
    private static func store(_ shortcut: Shortcut, forKey key: String) {
        if let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
    
    public static func reset(name: Name) {
        setShortcut(.default, for: name)
    }
}

extension Notification.Name {
    static let keyboardShortcutDidChange = Notification.Name("KeyboardShortcuts.shortcutDidChange")
}

extension KeyboardShortcuts.Name {
    public static let toggleDictation = Self("toggleDictation")
}

// MARK: - KeyboardShortcuts.RecorderCocoa (Native NSSearchField subclass in style of KeyboardShortcuts)
extension KeyboardShortcuts {
    public final class RecorderCocoa: NSSearchField, NSSearchFieldDelegate {
        public var shortcutName: Name?
        public var onChange: ((Shortcut?) -> Void)?
        
        public var defaultShortcut: Shortcut = .default
        public private(set) var currentShortcut: Shortcut?
        public private(set) var isRecording = false
        
        private var localMonitor: Any?
        private var notificationObserver: NSObjectProtocol?
        
        public init(for name: Name, defaultShortcut: Shortcut = .default, onChange: ((Shortcut?) -> Void)? = nil) {
            self.shortcutName = name
            self.defaultShortcut = defaultShortcut
            self.onChange = onChange
            super.init(frame: NSRect(x: 0, y: 0, width: 72, height: 19))
            commonInit()
        }
        
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            commonInit()
        }
        
        deinit {
            stopRecording(restore: true)
            if let obs = notificationObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }
        
        private func commonInit() {
            delegate = self
            isEditable = false
            isSelectable = false
            alignment = .center
            font = .systemFont(ofSize: 11, weight: .medium)
            focusRingType = .none
            isBordered = false
            drawsBackground = false
            bezelStyle = .roundedBezel
            textColor = NSColor(white: 0.60, alpha: 1.0)
            
            stripSearchCellButtons()
            observeShortcutChanges()
            updateUI()
        }
        
        /// In the style of sindresorhus/KeyboardShortcuts: Remove search and cancel buttons
        private func stripSearchCellButtons() {
            if let searchCell = cell as? NSSearchFieldCell {
                searchCell.searchButtonCell = nil
                searchCell.cancelButtonCell = nil
                searchCell.isBordered = false
                searchCell.backgroundColor = .clear
            }
        }
        
        private func observeShortcutChanges() {
            guard let name = shortcutName else { return }
            currentShortcut = storedShortcut(for: name)
            notificationObserver = NotificationCenter.default.addObserver(
                forName: .keyboardShortcutDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notif in
                self?.shortcutDidChange(notif, watching: name)
            }
        }
        
        private func storedShortcut(for name: Name) -> Shortcut? {
            KeyboardShortcuts.getShortcut(for: name) ?? defaultShortcut
        }
        
        func shortcutDidChange(_ notification: Notification, watching name: Name) {
            guard notification.object as? Name == name else { return }
            currentShortcut = KeyboardShortcuts.getShortcut(for: name)
            updateUI()
        }
        
        override public var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: 18)
        }
        
        /// What the field shows: (stringValue, placeholderString).
        static func displayText(isRecording: Bool, current: Shortcut?, fallback: Shortcut) -> (text: String, placeholder: String) {
            isRecording ? ("", "Press shortcut…") : ((current ?? fallback).displayString, "")
        }
        
        private func updateUI() {
            textColor = NSColor(white: 0.60, alpha: 1.0)
            let display = Self.displayText(isRecording: isRecording, current: currentShortcut, fallback: defaultShortcut)
            stringValue = display.text
            placeholderString = display.placeholder
        }
        
        override public func mouseDown(with event: NSEvent) {
            if !isRecording {
                window?.makeFirstResponder(self)
                startRecording()
            }
        }
        
        override public func cancelOperation(_ sender: Any?) {
            if isRecording {
                stopRecording(restore: true)
            } else {
                resetToDefault()
            }
        }
        
        public func resetToDefault() {
            applyShortcut(defaultShortcut)
        }
        
        /// What a key event does while recording.
        enum RecordingAction: Equatable {
            case cancel
            case resetToDefault
            case apply(Shortcut)
            case reject
        }
        
        /// Bare (unmodified) keys with a special meaning while recording.
        static let bareKeyActions: [Int: RecordingAction] = [
            kVK_Escape: .cancel,                 // Escape cancels recording
            kVK_Delete: .resetToDefault,         // Delete or Backspace resets to default
            kVK_ForwardDelete: .resetToDefault
        ]
        
        /// nil means the event is not consumed (passed through).
        static func recordingAction(type: NSEvent.EventType, keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, characters: String?) -> RecordingAction? {
            guard type == .keyDown else { return nil }
            if let action = bareKeyAction(keyCode: keyCode, modifierFlags: modifierFlags) {
                return action
            }
            let result = HotkeyValidator.build(keyCode: keyCode, modifierFlags: modifierFlags, characters: characters)
            return (try? result.get()).map(RecordingAction.apply) ?? .reject
        }
        
        static func bareKeyAction(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> RecordingAction? {
            guard modifierFlags.intersection(HotkeyValidator.relevantModifiers).isEmpty else { return nil }
            return bareKeyActions[Int(keyCode)]
        }
        
        static func recordingAction(for event: NSEvent) -> RecordingAction? {
            guard event.type == .keyDown else { return nil }
            return recordingAction(type: event.type, keyCode: event.keyCode, modifierFlags: event.modifierFlags, characters: event.charactersIgnoringModifiers)
        }
        
        /// Plays the error sound for a rejected shortcut (replaceable in tests).
        var beep: () -> Void = { NSSound.beep() }
        
        public func startRecording() {
            guard !isRecording else { return }
            isRecording = true
            updateUI()
            
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                RecorderCocoa.route(event, to: self)
            }
        }
        
        /// A deallocated recorder lets the event through untouched.
        static func route(_ event: NSEvent, to recorder: RecorderCocoa?) -> NSEvent? {
            guard let recorder = recorder else { return event }
            return recorder.handleRecordingEvent(event)
        }
        
        /// Returns nil when the event was consumed by the recorder.
        func handleRecordingEvent(_ event: NSEvent) -> NSEvent? {
            guard isRecording, let action = Self.recordingAction(for: event) else { return event }
            perform(action)
            return nil
        }
        
        func perform(_ action: RecordingAction) {
            switch action {
            case .cancel:
                stopRecording(restore: true)
            case .resetToDefault:
                resetToDefault()
                stopRecording()
            case .apply(let combination):
                applyShortcut(combination)
                stopRecording()
            case .reject:
                beep()
            }
        }
        
        public func stopRecording(restore: Bool = false) {
            guard isRecording else { return }
            isRecording = false
            localMonitor.map { NSEvent.removeMonitor($0) }
            localMonitor = nil
            updateUI()
            window?.makeFirstResponder(nil)
        }
        
        private func applyShortcut(_ shortcut: Shortcut) {
            currentShortcut = shortcut
            if let name = shortcutName {
                KeyboardShortcuts.setShortcut(shortcut, for: name)
            }
            updateUI()
            onChange?(shortcut)
        }
    }
}

// MARK: - KeyboardShortcuts.Recorder (SwiftUI View in style of KeyboardShortcuts)
extension KeyboardShortcuts {
    public struct Recorder: View {
        private let title: String?
        private let name: Name
        private let onChange: ((Shortcut?) -> Void)?
        
        public init(_ title: String? = nil, name: Name, onChange: ((Shortcut?) -> Void)? = nil) {
            self.title = title
            self.name = name
            self.onChange = onChange
        }
        
        public init(for name: Name, onChange: ((Shortcut?) -> Void)? = nil) {
            self.init(nil, name: name, onChange: onChange)
        }
        
        public var body: some View {
            HStack(spacing: 8) {
                if let title = title {
                    Text(title)
                }
                RecorderRepresentable(name: name, onChange: onChange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
    
    public struct RecorderRepresentable: NSViewRepresentable {
        let name: Name
        let onChange: ((Shortcut?) -> Void)?
        
        public func makeNSView(context: Context) -> RecorderCocoa {
            RecorderCocoa(for: name, defaultShortcut: .default, onChange: onChange)
        }
        
        public func updateNSView(_ nsView: RecorderCocoa, context: Context) {
            nsView.shortcutName = name
            nsView.onChange = onChange
        }
    }
}
