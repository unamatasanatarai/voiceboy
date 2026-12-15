import Cocoa

/// The "Show Dock icon" setting: switches between a regular app and a menu-bar-only accessory.
enum DockIcon {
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
        if let appIcon = DockIcon.loadAppIcon() {
            NSApp.applicationIconImage = appIcon
        }
    }

    func activateAndShowMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        AppDelegate.shared?.window?.makeKeyAndOrderFront(nil)
    }
}
