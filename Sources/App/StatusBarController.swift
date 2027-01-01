import Cocoa
import SwiftUI
import Combine

public class StatusBarController: NSObject, NSMenuDelegate {
    public static let shared = StatusBarController()
    
    private var statusItem: NSStatusItem?
    private var cancellables = Set<AnyCancellable>()
    
    /// What a click on the status bar button does.
    enum ClickAction: Equatable {
        case showWindow
        case showMenu
    }
    
    public func setup() {
        guard statusItem == nil else { return }
        install(NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength))
    }
    
    private func install(_ item: NSStatusItem) {
        statusItem = item
        guard let button = item.button else { return }
        
        updateIcon(isRecording: AppState.shared.isRecording)
        
        button.target = self
        button.action = #selector(statusBarButtonClicked(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        
        // Listen to recording state changes to update the status bar icon
        AppState.shared.$isRecording
            .receive(on: DispatchQueue.main)
            .sink { [weak self] recording in
                self?.updateIcon(isRecording: recording)
            }
            .store(in: &cancellables)
        
        // Keep the hover tooltip in step with the selected model and language
        AppState.shared.$selectedModel
            .combineLatest(AppState.shared.$transcriptionLanguage)
            .receive(on: DispatchQueue.main)
            .sink { [weak button] model, language in
                button?.toolTip = Self.toolTip(model: model, languageCode: language)
            }
            .store(in: &cancellables)
    }
    
    /// Hover text: app name, the selected model, and the language it transcribes.
    /// English-only models ignore the language setting, so they always show English.
    static func toolTip(model: String, languageCode: String) -> String {
        let modelName = ModelCatalog.knownModels.first(where: { $0.filename == model })?.displayName ?? model
        let language = ModelCatalog.isEnglishOnlyModel(model)
            ? "English"
            : (AppState.supportedLanguages.first(where: { $0.code == languageCode }) ?? AppState.supportedLanguages[0]).name
        return "VoiceBoy\nModel: \(modelName)\nLanguage: \(language)"
    }
    
    /// Right-click (or control-click) opens the context menu; anything else, or no event at all, opens the window.
    static func clickAction(for event: NSEvent?) -> ClickAction {
        guard let event = event else { return .showWindow }
        return isContextClick(type: event.type, modifiers: event.modifierFlags) ? .showMenu : .showWindow
    }
    
    static func isContextClick(type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags) -> Bool {
        type == .rightMouseUp || modifiers.contains(.control)
    }
    
    @objc private func statusBarButtonClicked(_ sender: NSStatusBarButton) {
        if Self.clickAction(for: NSApp.currentEvent) == .showMenu {
            showContextMenu()
        } else {
            // Left-click: toggle/open main window
            AppDelegate.shared?.showMainWindow()
        }
    }
    
    private func showContextMenu() {
        // Right-click: display contextual menu
        let menu = buildContextMenu()
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        // Reset menu so future left clicks trigger button.action directly
        DispatchQueue.main.async { [weak self] in
            self?.statusItem?.menu = nil
        }
    }
    
    public func updateIcon(isRecording: Bool) {
        guard let button = statusItem?.button else { return }
        Self.applyIcon(to: button, isRecording: isRecording)
    }
    
    static func applyIcon(to button: NSButton, isRecording: Bool) {
        button.image = loadVoiceBoyIcon(isRecording: isRecording)
        button.contentTintColor = isRecording ? .systemRed : nil
    }
    
    static func iconName(isRecording: Bool) -> String {
        isRecording ? "StatusBarIcon-Recording" : "StatusBarIcon"
    }
    
    static func fallbackSymbolName(isRecording: Bool) -> String {
        isRecording ? "record.circle.fill" : "waveform"
    }
    
    /// Status bar icon: bundled resource, else the dev `Resources/` folder, else an SF Symbol.
    static func loadVoiceBoyIcon(isRecording: Bool, bundle: Bundle = .main, resourcesDir: String = "Resources") -> NSImage {
        let name = iconName(isRecording: isRecording)
        let image = (bundledIcon(named: name, in: bundle) ?? localIcon(named: name, in: resourcesDir))
            .map(sizedForStatusBar)
            ?? fallbackIcon(isRecording: isRecording)
        image.isTemplate = !isRecording
        return image
    }
    
    /// 1. Bundle Resources (automatically pairs 1x and @2x representations).
    static func bundledIcon(named name: String, in bundle: Bundle) -> NSImage? {
        bundle.image(forResource: NSImage.Name(name)) ?? NSImage(named: NSImage.Name(name))
    }
    
    /// 2. Local Resources/ folder (for CLI / dev), adding the @2x representation when present.
    static func localIcon(named name: String, in directory: String) -> NSImage? {
        guard let img = fileData(at: "\(directory)/\(name).png").flatMap({ NSImage(data: $0) }) else { return nil }
        if let rep2x = fileData(at: "\(directory)/\(name)@2x.png").flatMap({ NSBitmapImageRep(data: $0) }) {
            rep2x.size = NSSize(width: 18, height: 18)
            img.addRepresentation(rep2x)
        }
        return img
    }
    
    /// 3. System symbol.
    static func fallbackIcon(isRecording: Bool) -> NSImage {
        NSImage(systemSymbolName: fallbackSymbolName(isRecording: isRecording), accessibilityDescription: "VoiceBoy") ?? NSImage()
    }
    
    static func sizedForStatusBar(_ image: NSImage) -> NSImage {
        image.size = NSSize(width: 18, height: 18)
        return image
    }
    
    static func fileData(at path: String) -> Data? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }
    
    public func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        
        // Open / Show window
        let showItem = NSMenuItem(title: "Open VoiceBoy", action: #selector(openMainWindow), keyEquivalent: "o")
        showItem.target = self
        menu.addItem(showItem)
        
        menu.addItem(NSMenuItem.separator())
        
        // Quit item
        let quitItem = NSMenuItem(title: "Quit VoiceBoy", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        
        return menu
    }
    
    @objc private func openMainWindow() {
        AppDelegate.shared?.showMainWindow()
    }
    
    @objc private func quitApp() {
        if let delegate = AppDelegate.shared {
            delegate.directQuit()
        } else {
            NSApp.terminate(nil)
        }
    }
}
