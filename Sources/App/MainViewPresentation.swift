import SwiftUI
import AppKit

/// What a click on a model row does, given its download state.
enum ModelRowTapAction: Equatable {
    case select
    case download
    case none
}

/// Download / selection state of one row in the models card.
struct ModelRowState: Equatable {
    let isDownloaded: Bool
    let isDownloading: Bool
    let isSelected: Bool
    let progress: Double
}

/// Pure presentation decisions for `MinimalMainView` (labels, icons, colours, tooltip text, tap behaviour),
/// kept out of the SwiftUI view builders so they can be unit tested.
enum MainViewPresentation {

    // MARK: Generic helpers

    /// `value` while `condition` holds, otherwise nil.
    static func gate<T>(_ value: T?, when condition: Bool) -> T? {
        condition ? value : nil
    }

    /// Hover-preference reduction: keeps the first (innermost) non-nil value instead of letting outer containers overwrite it.
    static func keepFirst<T>(_ value: inout T?, _ nextValue: () -> T?) {
        value = value ?? nextValue()
    }

    /// The tooltip payload when the view is hovered and has a non-empty text, otherwise nil.
    static func hoverTip<T>(isHovered: Bool, text: String, make: () -> T) -> T? {
        guard isHovered && !text.isEmpty else { return nil }
        return make()
    }

    // MARK: Colours & fonts

    static func foreground(highlighted: Bool) -> Color {
        highlighted ? MinimalMainView.textBright : MinimalMainView.textGray
    }

    static func background(active: Bool) -> Color {
        active ? MinimalMainView.bgActive : Color.clear
    }

    static func weight(selected: Bool) -> Font.Weight {
        selected ? .semibold : .medium
    }

    static func specsOpacity(selected: Bool) -> Double {
        selected ? 0.85 : 0.70
    }

    static func either(_ a: Bool, _ b: Bool) -> Bool {
        a || b
    }

    static func toggleIcon(isOn: Bool, on: String, off: String) -> String {
        isOn ? on : off
    }

    // MARK: Header

    /// App icon shown in the header: bundled tile/master, else the dev `Resources/` copies.
    static func appIconImage(bundle: Bundle = .main, resourcesDir: String = "Resources") -> NSImage? {
        bundle.image(forResource: "AppIconTile")
            ?? bundle.image(forResource: "AppIconMaster")
            ?? NSImage(contentsOfFile: "\(resourcesDir)/AppIconTile.png")
            ?? NSImage(contentsOfFile: "\(resourcesDir)/AppIconMaster.png")
    }

    static func clipboardHint(isOn: Bool) -> String {
        isOn
            ? "Copy to clipboard: On — keeps transcript on clipboard"
            : "Copy to clipboard: Off — restores prior clipboard"
    }

    static func postProcessingHint(isOn: Bool) -> String {
        isOn
            ? "Post-processing: On — full finalizing pass for best accuracy"
            : "Post-processing: Off — fastest live paste"
    }

    static func dockIconHint(isOn: Bool) -> String {
        isOn ? "Dock icon: Shown" : "Dock icon: Hidden (Menu bar only)"
    }

    static func saveAudioHint(isOn: Bool, path: String) -> String {
        isOn ? "Save audio: On (\(path))" : "Save audio: Off"
    }

    static func languageHint(name: String, applies: Bool) -> String {
        applies
            ? "Language: \(name) — click to change"
            : "Language: \(name) — used by multilingual models (current model is English-only)"
    }

    static func abbreviatedPath(_ path: String, home: String = NSHomeDirectory()) -> String {
        guard path.hasPrefix(home) else { return path }
        return "~" + path.dropFirst(home.count)
    }

    static func compactSpecs(_ raw: String) -> String {
        raw.replacingOccurrences(of: " params (~", with: " · ")
           .replacingOccurrences(of: ")", with: "")
    }

    // MARK: Models card

    static func isRowSelected(selectedModel: String, filename: String, isDownloaded: Bool) -> Bool {
        selectedModel == filename && isDownloaded
    }

    static func dividerOpacity(isSelected: Bool, isNextSelected: Bool) -> Double {
        isSelected || isNextSelected ? 0 : 1
    }

    /// Icon and hint describing the model kind (multilingual, diarization, plain English streaming).
    static func modelKind(engine: ModelEngine, filename: String, languageName: String) -> (icon: String, hint: String) {
        if engine == .whisper {
            return ("globe", "Multilingual · \(languageName)")
        }
        if filename.hasSuffix("-plus") {
            return ("person.2.fill", "English streaming + speaker diarization")
        }
        return ("waveform", "English streaming + punctuation")
    }

    static func modelActionHint(_ state: ModelRowState) -> String {
        if state.isSelected { return "Active model · right-click to delete" }
        if state.isDownloaded { return "Click to select · right-click to delete" }
        return state.isDownloading ? "Downloading…" : "Click to download"
    }

    static func modelTapAction(isDownloaded: Bool, isDownloading: Bool) -> ModelRowTapAction {
        if isDownloaded { return .select }
        return isDownloading ? .none : .download
    }

    /// Runs the closure matching `modelTapAction` for this row state.
    static func performModelTap(_ state: ModelRowState, select: () -> Void, download: () -> Void) {
        switch modelTapAction(isDownloaded: state.isDownloaded, isDownloading: state.isDownloading) {
        case .select: select()
        case .download: download()
        default: break
        }
    }

    static func progressLabel(_ progress: Double) -> String {
        "\(Int(progress * 100))%"
    }

    // MARK: Footer

    /// The download error to show in the footer, or nil when there is none (or it is empty).
    static func visibleError(_ message: String?) -> String? {
        guard let message = message, !message.isEmpty else { return nil }
        return message
    }

    // MARK: Language picker

    /// Left edge of the dropdown: centred under the cell, kept 14 pt inside the window edges.
    static func languagePickerX(cellMidX: CGFloat, width: CGFloat, containerWidth: CGFloat) -> CGFloat {
        min(max(cellMidX - width / 2, 14), containerWidth - width - 14)
    }

    static func isLastLanguage(_ code: String, in languages: [TranscriptionLanguage]) -> Bool {
        code == languages.last?.code
    }
}
