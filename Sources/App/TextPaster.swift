import Cocoa
import ApplicationServices
import Carbon

public final class TextPaster {
    private static var lastPasteTimestamp: TimeInterval = 0
    private static var lastPastedText: String = ""
    private static let lock = NSLock()

    public static func resetDebounceForTesting() {
        lock.lock()
        lastPasteTimestamp = 0
        lastPastedText = ""
        lock.unlock()
    }

    public enum SecureInputReason {
        /// The focused element is an AXSecureTextField.
        case passwordField
        /// Some process holds macOS Secure Event Input; the target cannot be inspected and may be a password field.
        case globalSecureEventInput
    }

    /// Pasteboard used for dictated text. Tests swap in a private, uniquely named pasteboard
    /// so they never overwrite the user's clipboard.
    public static var pasteboard: NSPasteboard = .general

    /// When false, no synthetic keystrokes (⌘V, modifier releases) are posted. Tests turn this off:
    /// otherwise every test paste lands in whatever app is frontmost (e.g. the terminal running them).
    public static var postsKeystrokes = true

    /// Test hook to force a secure-input verdict; nil uses live system state.
    public static var secureInputOverrideForTesting: SecureInputReason?

    /// Returns why pasting should be blocked, preferring the precise AX verdict over the system-wide flag.
    public static func secureInputBlockReason() -> SecureInputReason? {
        return secureInputOverrideForTesting ?? secureInputDecision(
            focusedSubrole: focusedElementSubrole(),
            secureEventInputEnabled: IsSecureEventInputEnabled()
        )
    }

    /// Pure decision: a focused AXSecureTextField wins over the system-wide Secure Event Input flag.
    static func secureInputDecision(focusedSubrole: String?, secureEventInputEnabled: Bool) -> SecureInputReason? {
        if focusedSubrole == "AXSecureTextField" {
            return .passwordField
        }
        return secureEventInputEnabled ? .globalSecureEventInput : nil
    }

    /// AX subrole of the system-wide focused UI element; nil without Accessibility permission or on any AX error.
    static func focusedElementSubrole() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        return subrole(of: focusedUIElement())
    }

    static func focusedUIElement() -> AXUIElement? {
        return copyAXAttribute(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute).map { $0 as! AXUIElement }
    }

    static func subrole(of element: AXUIElement?) -> String? {
        guard let element = element else { return nil }
        return copyAXAttribute(element, kAXSubroleAttribute) as? String
    }

    static func copyAXAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return status == .success ? value : nil
    }

    /// Checks if macOS Secure Event Input is active or the frontmost focused UI element is a password field.
    public static func isTargetSecureInput() -> Bool {
        return secureInputBlockReason() != nil
    }

    /// Pasteboard contents captured before dictation overwrites them: per item, every (type, data) pair.
    typealias SavedPasteboardItems = [[(NSPasteboard.PasteboardType, Data)]]

    /// What a pending clipboard restore needs: the board, the snapshot to put back and the changeCount
    /// right after dictation wrote to it (any other value means someone else copied in the meantime).
    struct ClipboardRestore {
        let pasteboard: NSPasteboard
        let savedItems: SavedPasteboardItems
        let expectedChangeCount: Int
    }

    public static func paste(text: String, copyToClipboard: Bool = AppState.shared.copyToClipboard) {
        // Issue 19: Canonical Unicode NFC normalization ensures combining marks, accented Latin, and emoji sequences render consistently
        let trimmed = normalizedPasteText(text)
        guard let axTrusted = pastePermission(for: trimmed, copyToClipboard: copyToClipboard) else { return }
        let restore = stageClipboard(trimmed, copyToClipboard: copyToClipboard)
        guard axTrusted else { return }
        // If the user disabled "copy to clipboard", the previous clipboard contents come back after the paste.
        schedulePaste(restoring: copyToClipboard ? nil : restore)
    }

    static func normalizedPasteText(_ text: String) -> String {
        return text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    /// Runs the pre-paste checks in order: empty text, secure input, Accessibility, debounce.
    /// Returns nil when the paste must stop, otherwise whether Accessibility is trusted (⌘V can be posted).
    static func pastePermission(for trimmed: String, copyToClipboard: Bool) -> Bool? {
        guard !trimmed.isEmpty, !blockForSecureInput(trimmed, copyToClipboard: copyToClipboard) else { return nil }
        let axTrusted = AXIsProcessTrusted()
        guard accessibilityAllowsPaste(axTrusted: axTrusted, copyToClipboard: copyToClipboard),
              shouldPasteAfterDebounce(trimmed, now: Date().timeIntervalSince1970) else { return nil }
        return axTrusted
    }

    /// Security check (Scenario 10): block injection into password / secure-entry fields. Returns true when blocked.
    /// Never types into a secure target, but doesn't silently lose the dictation either: if the user opted into
    /// clipboard copies, the text is left there so they can paste it themselves.
    static func blockForSecureInput(_ text: String, copyToClipboard: Bool) -> Bool {
        guard let reason = secureInputBlockReason() else { return false }
        if copyToClipboard {
            writeString(text, to: TextPaster.pasteboard)
        }
        showBlockedNotice(secureInputBlockDetail(reason: reason, copiedToClipboard: copyToClipboard))
        return true
    }

    static func secureInputBlockDetail(reason: SecureInputReason, copiedToClipboard: Bool) -> String {
        let what = reason == .passwordField ? "Password field detected" : "Secure input is active (another app)"
        return copiedToClipboard ? "\(what) — text copied to clipboard" : what
    }

    private static func showBlockedNotice(_ detail: String) {
        DispatchQueue.main.async {
            AppState.shared.statusMessage = "Dictation blocked: \(detail)"
            ToastWindowController.shared.showToast(status: "Blocked", text: detail, audioLevel: 0.0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                ToastWindowController.shared.hideToast()
            }
        }
    }

    /// Without Accessibility permission, asks for it; the paste may still continue as a clipboard-only copy.
    static func accessibilityAllowsPaste(axTrusted: Bool, copyToClipboard: Bool) -> Bool {
        guard !axTrusted else { return true }
        let checkOptPrompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString
        AXIsProcessTrustedWithOptions([checkOptPrompt: true] as CFDictionary)
        guard copyToClipboard else {
            reportAccessibilityRequired()
            return false
        }
        return true
    }

    private static func reportAccessibilityRequired() {
        DispatchQueue.main.async {
            AppState.shared.statusMessage = "Accessibility permission required to auto-paste"
        }
    }

    /// Debounce protection: prevents duplicate paste calls within a 300ms window. Records the paste when allowed.
    static func shouldPasteAfterDebounce(_ text: String, now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isDuplicatePaste(text, now: now, lastText: lastPastedText, lastTimestamp: lastPasteTimestamp) else {
            return false
        }
        lastPasteTimestamp = now
        lastPastedText = text
        return true
    }

    static func isDuplicatePaste(_ text: String, now: TimeInterval, lastText: String, lastTimestamp: TimeInterval) -> Bool {
        return text == lastText && (now - lastTimestamp) < 0.3
    }

    /// Puts the dictated text on the pasteboard, first backing up its previous contents with full fidelity
    /// when copyToClipboard is false (so they can be restored after the paste).
    static func stageClipboard(_ text: String, copyToClipboard: Bool) -> ClipboardRestore {
        let pasteboard = TextPaster.pasteboard
        let savedItems = copyToClipboard ? [] : snapshotItems(pasteboard.pasteboardItems ?? [])
        writeString(text, to: pasteboard)
        return ClipboardRestore(pasteboard: pasteboard, savedItems: savedItems, expectedChangeCount: pasteboard.changeCount)
    }

    static func snapshotItems(_ items: [NSPasteboardItem]) -> SavedPasteboardItems {
        return items
            .map { item in item.types.compactMap { type in item.data(forType: type).map { (type, $0) } } }
            .filter { !$0.isEmpty }
    }

    static func writeString(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Performs the synthetic paste with adequate delay for modifier release, then (if requested) restores the
    /// previous clipboard once the paste has completed.
    private static func schedulePaste(restoring restore: ClipboardRestore?) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            simulatePaste()
            guard let restore = restore else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                restoreClipboard(restore)
            }
        }
    }

    /// Restores the backed-up clipboard, but ONLY if the user or another app has not copied new content in the
    /// interim (Scenario 11). Returns whether the clipboard was restored.
    @discardableResult
    static func restoreClipboard(_ restore: ClipboardRestore) -> Bool {
        let pasteboard = restore.pasteboard
        guard pasteboard.changeCount == restore.expectedChangeCount else {
            return false // User or external clipboard manager modified clipboard; do not overwrite
        }
        pasteboard.clearContents()
        for itemData in restore.savedItems {
            pasteboard.writeObjects([makePasteboardItem(itemData)])
        }
        return true
    }

    static func makePasteboardItem(_ itemData: [(NSPasteboard.PasteboardType, Data)]) -> NSPasteboardItem {
        let newItem = NSPasteboardItem()
        for (type, data) in itemData {
            newItem.setData(data, forType: type)
        }
        return newItem
    }

    // MARK: - Modifier Key Management (Issue 12)
    /// Virtual key codes for all macOS modifier keys (Left/Right Option, Shift, Control, Command)
    public static let allModifierKeyCodes: [CGKeyCode] = [
        58, 61, // Option (Left, Right)
        56, 60, // Shift (Left, Right)
        59, 62, // Control (Left, Right)
        55, 54  // Command (Left, Right)
    ]

    /// One synthetic keystroke: virtual key code, direction and the exact modifier flags to stamp on it.
    public struct Keystroke: Equatable {
        public let keyCode: CGKeyCode
        public let keyDown: Bool
        public let flags: CGEventFlags
    }

    /// Key-up for every modifier key, so hotkey modifiers still held (e.g. ⇧⌥K or ⌃⌥Space)
    /// cannot corrupt the following ⌘V into ⇧⌘V or ⌃⌘V.
    public static var modifierReleaseKeystrokes: [Keystroke] {
        allModifierKeyCodes.map { Keystroke(keyCode: $0, keyDown: false, flags: []) }
    }

    /// The full paste sequence: release modifiers, then ⌘ down, V down, V up (all with .maskCommand), ⌘ up.
    public static var pasteKeystrokes: [Keystroke] {
        modifierReleaseKeystrokes + [
            Keystroke(keyCode: 55, keyDown: true, flags: .maskCommand),
            Keystroke(keyCode: 9, keyDown: true, flags: .maskCommand),
            Keystroke(keyCode: 9, keyDown: false, flags: .maskCommand),
            Keystroke(keyCode: 55, keyDown: false, flags: []),
        ]
    }

    /// Turns keystrokes into CGEvents. Building is separate from posting so tests can check the events.
    public static func makeEvents(_ keystrokes: [Keystroke], source: CGEventSource?) -> [CGEvent] {
        keystrokes.compactMap { stroke in
            let event = CGEvent(keyboardEventSource: source, virtualKey: stroke.keyCode, keyDown: stroke.keyDown)
            event?.flags = stroke.flags
            return event
        }
    }

    private static func post(_ keystrokes: [Keystroke], source: CGEventSource?) {
        let events = makeEvents(keystrokes, source: source)
        guard postsKeystrokes else { return }
        events.forEach { $0.post(tap: .cghidEventTap) }
    }

    public static func releaseAllModifiers(source: CGEventSource?) {
        post(modifierReleaseKeystrokes, source: source)
    }

    public static func simulatePaste() {
        post(pasteKeystrokes, source: CGEventSource(stateID: .combinedSessionState))
    }
}
