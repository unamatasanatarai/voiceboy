import Cocoa
import Carbon

public struct HotkeyCombination: Equatable, Codable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32
    public var characters: String
    
    // Default: Alt + [ (⌥[)
    public static let `default` = HotkeyCombination(
        keyCode: UInt32(kVK_ANSI_LeftBracket), // 33
        carbonModifiers: UInt32(optionKey),
        characters: "⌥["
    )
    
    public init(keyCode: UInt32, carbonModifiers: UInt32, characters: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.characters = characters
    }
    
    public var displayString: String {
        return characters
    }
}

public final class GlobalHotkeyManager {
    public static let shared = GlobalHotkeyManager()
    
    public var onHotkeyPressed: (() -> Void)?
    public var onCancelPressed: (() -> Void)?
    
    private var hotKeyRef: EventHotKeyRef?
    private var escHotKeyRef: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var localEscMonitor: Any?
    private var globalEscMonitor: Any?
    
    public private(set) var currentCombination: HotkeyCombination = .default
    
    private init() {}
    
    public func register(combination: HotkeyCombination = .default) {
        unregister()
        currentCombination = combination
        
        var hotKeyID = EventHotKeyID()
        hotKeyID.signature = OSType(0x54524258) // 'TRBX'
        hotKeyID.id = 1
        
        var eventType = EventTypeSpec()
        eventType.eventClass = OSType(kEventClassKeyboard)
        eventType.eventKind = OSType(kEventHotKeyPressed)
        
        let handler: EventHandlerUPP = { _, event, _ -> OSStatus in
            GlobalHotkeyManager.handleCarbonEvent(event)
        }
        
        InstallEventHandler(GetApplicationEventTarget(), handler, 1, &eventType, nil, &eventHandler)
        RegisterEventHotKey(combination.keyCode, combination.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }
    
    public func startEscapeMonitoring() {
        stopEscapeMonitoring()
        
        // 1. Carbon Global Hotkey for Escape (ID: 2)
        var escID = EventHotKeyID()
        escID.signature = OSType(0x54524258) // 'TRBX'
        escID.id = 2
        RegisterEventHotKey(UInt32(kVK_Escape), 0, escID, GetApplicationEventTarget(), 0, &escHotKeyRef)
        
        // 2. Local monitor if VoiceBoy is the frontmost application
        localEscMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard GlobalHotkeyManager.isBareEscape(event) else { return event }
            self?.onCancelPressed?()
            return nil
        }
        
        // 3. Global monitor as an additional fallback
        globalEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard GlobalHotkeyManager.isBareEscape(event) else { return }
            DispatchQueue.main.async {
                self?.onCancelPressed?()
            }
        }
    }
    
    // MARK: - Event decoding
    
    /// Hotkey ID → the callback it fires (1: dictation hotkey, 2: Escape/cancel).
    static let callbacks: [UInt32: KeyPath<GlobalHotkeyManager, (() -> Void)?>] = [
        1: \.onHotkeyPressed,
        2: \.onCancelPressed
    ]
    
    static func callback(forHotKeyID id: UInt32?) -> KeyPath<GlobalHotkeyManager, (() -> Void)?>? {
        id.flatMap { callbacks[$0] }
    }
    
    static func handleCarbonEvent(_ event: EventRef?) -> OSStatus {
        guard let event = event else { return noErr }
        dispatch(callback(forHotKeyID: hotKeyID(from: event)))
        return noErr
    }
    
    static func hotKeyID(from event: EventRef) -> UInt32? {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        return status == noErr ? hotKeyID.id : nil
    }
    
    static func dispatch(_ callback: KeyPath<GlobalHotkeyManager, (() -> Void)?>?) {
        guard let callback = callback else { return }
        DispatchQueue.main.async {
            GlobalHotkeyManager.shared[keyPath: callback]?()
        }
    }
    
    static func isBareEscape(_ event: NSEvent) -> Bool {
        isBareEscape(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
    }
    
    static func isBareEscape(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        keyCode == UInt16(kVK_Escape) && modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }
    
    public func stopEscapeMonitoring() {
        _ = escHotKeyRef.map { UnregisterEventHotKey($0) }
        escHotKeyRef = nil
        localEscMonitor.map { NSEvent.removeMonitor($0) }
        localEscMonitor = nil
        globalEscMonitor.map { NSEvent.removeMonitor($0) }
        globalEscMonitor = nil
    }
    
    public func unregister() {
        stopEscapeMonitoring()
        _ = hotKeyRef.map { UnregisterEventHotKey($0) }
        hotKeyRef = nil
        _ = eventHandler.map { RemoveEventHandler($0) }
        eventHandler = nil
    }
}
