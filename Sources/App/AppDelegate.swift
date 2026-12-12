import Cocoa
import SwiftUI

public class AppDelegate: NSObject, NSApplicationDelegate {
    public static var shared: AppDelegate?

    var window: NSWindow?
    private var lastQuitAttemptTime: Date?
    private let quitIntervalThreshold: TimeInterval = 2.0
    private var keyMonitor: Any?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        let win = Self.makeMainWindow(rootView: MinimalMainView())
        win.makeKeyAndOrderFront(nil)

        self.window = win

        // Activation policy: regular shows dock icon, accessory hides dock icon
        applyActivationPolicy(Self.activationPolicy(showDockIcon: AppState.shared.showDockIcon))

        // Initialize Status Bar controller
        StatusBarController.shared.setup()

        // Set up standard Main Menu (Edit menu for cut/copy/paste responder chain)
        setupMainMenu()

        // Intercept Cmd+Q for "double cmd+q to quit"
        setupDoubleCmdQInterceptor()

        // Immediately request Microphone and Accessibility permissions on launch
        checkAndRequestPermissions()
    }

    /// Builds the chromeless, fixed-size main window, centered but not yet shown.
    static func makeMainWindow<Content: View>(rootView: Content) -> NSWindow {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 470),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.minSize = NSSize(width: 460, height: 470)
        win.maxSize = NSSize(width: 460, height: 470)
        win.level = .normal
        win.title = "VoiceBoy"
        // Chromeless popup: keep .titled so the window can become key (shortcut recorder needs keystrokes)
        // and keeps rounded corners/shadow, but hide the title, traffic lights and title bar background.
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        // The UI is always dark; in system Light mode the window rim would otherwise be drawn
        // as a bright line along the top edge.
        win.appearance = NSAppearance(named: .darkAqua)
        win.isMovableByWindowBackground = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(button)?.isHidden = true
        }
        win.isReleasedWhenClosed = false
        win.hidesOnDeactivate = false
        // Host SwiftUI inside a plain container with autoresizing instead of making it the window's
        // content (view controller). Otherwise its size constraints ("view + hidden title bar
        // safe area") grow the window by ~32pt and leave an empty strip at the bottom.
        let frame = NSRect(x: 0, y: 0, width: 460, height: 470)
        let container = NSView(frame: frame)
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = frame
        hostingView.autoresizingMask = [.width, .height]
        container.addSubview(hostingView)
        win.contentView = container
        // Size the *frame*, not the content rect: with a hidden title bar, setContentSize would add
        // the title bar height (~32pt) on top and leave an empty strip at the bottom.
        win.setFrame(NSRect(x: 0, y: 0, width: 460, height: 470), display: false)
        win.center()
        return win
    }

    static func activationPolicy(showDockIcon: Bool) -> NSApplication.ActivationPolicy {
        return showDockIcon ? .regular : .accessory
    }

    static func loadAppIcon() -> NSImage? {
        return Bundle.main.image(forResource: "AppIconMaster") ?? NSImage(contentsOfFile: "Resources/AppIconMaster.png") ?? Bundle.main.image(forResource: "AppIcon")
    }

    private func applyActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        NSApp.setActivationPolicy(policy)
        applyAppIcon()
        if policy == .regular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func applyAppIcon() {
        if let appIcon = Self.loadAppIcon() {
            NSApp.applicationIconImage = appIcon
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About VoiceBoy", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Quit VoiceBoy", action: #selector(directQuit), keyEquivalent: "q")
        quitItem.target = self
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit Menu (Enables standard responder chain for Cut, Copy, Paste, Select All)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: #selector(UndoManager.undo), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: #selector(UndoManager.redo), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSStandardKeyBindingResponding.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu (Enables standard responder chain for Cmd+W / Close Window)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        let closeItem = NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(closeItem)
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    public func showMainWindow() {
        guard let win = self.window else { return }
        Self.bringToFront(win)
    }

    static func bringToFront(_ win: NSWindow) {
        if win.isMiniaturized {
            win.deminiaturize(nil)
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    private func setupDoubleCmdQInterceptor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            return self.handleKeyDown(event)
        }
    }

    /// Returns the event to pass on, or nil when it was consumed: Cmd+Q (prevents default immediate
    /// termination) or Escape hiding the main window.
    func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if hideMainWindowOnEscape(event) { return nil }
        guard Self.isQuitShortcut(modifiers: event.modifierFlags, characters: event.charactersIgnoringModifiers) else { return event }
        if self.handleQuitRequest() {
            self.directQuit()
        }
        return nil
    }

    /// Bare Escape on the visible main window hides it, unless Escape is already claimed:
    /// by the shortcut recorder (cancels recording) or by dictation (cancels dictation).
    @discardableResult
    func hideMainWindowOnEscape(_ event: NSEvent) -> Bool {
        hideMainWindow(onEscape: GlobalHotkeyManager.isBareEscape(event), from: event.window)
    }

    /// Hides the main window when `isEscape` was pressed in it (`eventWindow`) and nothing else claims Escape.
    @discardableResult
    func hideMainWindow(onEscape isEscape: Bool, from eventWindow: NSWindow?) -> Bool {
        guard isEscape, let win = window, eventWindow === win else { return false }
        guard Self.shouldHideOnEscape(windowVisible: win.isVisible,
                                      dictating: AppState.shared.isRecording,
                                      recordingShortcut: Self.isRecordingShortcut(in: win)) else { return false }
        win.orderOut(nil)
        return true
    }

    /// True when the window's first responder is a shortcut recorder that is currently recording.
    static func isRecordingShortcut(in win: NSWindow) -> Bool {
        (win.firstResponder as? KeyboardShortcuts.RecorderCocoa)?.isRecording ?? false
    }

    static func shouldHideOnEscape(windowVisible: Bool, dictating: Bool, recordingShortcut: Bool) -> Bool {
        windowVisible && !dictating && !recordingShortcut
    }

    /// Exactly Command (no Control/Option/Shift) + Q.
    static func isQuitShortcut(modifiers: NSEvent.ModifierFlags, characters: String?) -> Bool {
        guard modifiers.intersection([.command, .control, .option, .shift]) == [.command] else { return false }
        return characters?.lowercased() == "q"
    }

    @objc public func directQuit() {
        NSApp.terminate(nil)
    }

    /// True when a previous Cmd+Q happened at most `threshold` seconds before `now`.
    static func isWithinQuitWindow(lastAttempt: Date?, now: Date, threshold: TimeInterval) -> Bool {
        guard let last = lastAttempt else { return false }
        return now.timeIntervalSince(last) <= threshold
    }

    /// True when a pending Cmd+Q attempt is at least `threshold` seconds old.
    static func hasQuitAttemptExpired(lastAttempt: Date?, now: Date, threshold: TimeInterval) -> Bool {
        guard let last = lastAttempt else { return false }
        return now.timeIntervalSince(last) >= threshold
    }

    @discardableResult
    public func handleQuitRequest() -> Bool {
        let now = Date()
        if Self.isWithinQuitWindow(lastAttempt: lastQuitAttemptTime, now: now, threshold: quitIntervalThreshold) {
            lastQuitAttemptTime = nil
            AppState.shared.showQuitToast = false
            return true
        }

        lastQuitAttemptTime = now
        showMainWindow()

        withAnimation(.easeInOut(duration: 0.15)) {
            AppState.shared.showQuitToast = true
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + quitIntervalThreshold) { [weak self] in
            self?.expireQuitAttemptIfStale(now: Date())
        }
        return false
    }

    /// Hides the "press Cmd+Q again" toast once the double-press window has passed.
    func expireQuitAttemptIfStale(now: Date) {
        guard Self.hasQuitAttemptExpired(lastAttempt: lastQuitAttemptTime, now: now, threshold: quitIntervalThreshold) else { return }
        lastQuitAttemptTime = nil
        withAnimation(.easeInOut(duration: 0.15)) {
            AppState.shared.showQuitToast = false
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return .terminateNow
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // App continues running in status bar (and dock if enabled) when window is closed
        return false
    }

    private func checkAndRequestPermissions() {
        // 1. Microphone Permission
        LiveAudioStreamer.requestPermission { granted in
            if !granted {
                print("Warning: Microphone access was not granted.")
            }
        }

        // 2. Accessibility Permission (Required for typing text into active input boxes)
        let checkOptPrompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as NSString
        let options = [checkOptPrompt: true] as CFDictionary
        let isTrusted = AXIsProcessTrustedWithOptions(options)
        if !isTrusted {
            print("Note: Prompting user for Accessibility permissions to enable auto-typing.")
        }
    }

    deinit {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
        }
    }
}
