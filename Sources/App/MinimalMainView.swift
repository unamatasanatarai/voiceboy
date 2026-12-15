import SwiftUI
import AppKit


// MARK: - Main Minimalist Window

public struct MinimalMainView: View {
    @ObservedObject var appState = AppState.shared
    @ObservedObject var downloadManager = ModelDownloadManager.shared
    
    // Strict Monochrome Minimalist Palette:
    public static let textBright = Color.white
    public static let textGray   = Color(white: 0.60)
    
    public static let bgGeneral    = Color(white: 0.13)
    public static let bgActive     = Color(white: 0.26)
    public static let bgInactive   = Color(white: 0.17)
    public static let dividerColor = Color(white: 0.22)

    @State private var showLanguagePicker = false

    public init() {}
    
    public var body: some View {
        ZStack {
            VStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    headerControlRow
                    
                    Divider()
                        .background(MinimalMainView.dividerColor)
                    
                    ModelListView()
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
                
                Spacer(minLength: 0)
                
                Divider()
                    .background(MinimalMainView.dividerColor)
                    .padding(.horizontal, 14)
                
                MainFooterView()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
            }
            
            if appState.showQuitToast {
                quitToastView
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                    .zIndex(100)
            }
        }
        .frame(width: 460, height: 470)
        .background(MinimalMainView.bgGeneral)
        .overlayPreferenceValue(HoverTipKey.self) { tip in
            GeometryReader { geo in
                if let tip = MainViewPresentation.gate(tip, when: !showLanguagePicker) {
                    HoverTipOverlay(tip: tip, geo: geo)
                }
            }
            .allowsHitTesting(false)
        }
        .overlayPreferenceValue(LanguageCellAnchorKey.self) { anchor in
            GeometryReader { geo in
                if let anchor = MainViewPresentation.gate(anchor, when: showLanguagePicker) {
                    languagePickerOverlay(below: geo[anchor], in: geo)
                }
            }
        }
        // Outermost, so content and tooltip overlay share one coordinate space under the hidden title bar.
        .ignoresSafeArea()
    }
    
    // MARK: - Header: App Icon + Compact Shortcut / Icon Toggle Card
    
    private var headerControlRow: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon = MainViewPresentation.appIconImage() {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 78, height: 78)
                    .cornerRadius(17)
                    .hoverPopup("VoiceBoy — \(activeModelDisplayName)", id: "header-logo")
            }
            
            VStack(spacing: 0) {
                // Row 1: Full-width shortcut recorder (or Recording indicator when active)
                shortcutRecorderCell
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                
                Rectangle()
                    .fill(MinimalMainView.dividerColor)
                    .frame(height: 1)
                
                // Row 2: Pure icon segmented toggles
                HStack(spacing: 0) {
                    SegmentedIconToggle(
                        systemName: "doc.on.clipboard",
                        activeSystemName: "doc.on.clipboard.fill",
                        isOn: $appState.copyToClipboard,
                        hoverText: MainViewPresentation.clipboardHint(isOn: appState.copyToClipboard),
                        id: "toggle-clipboard"
                    )
                    
                    iconBarDivider
                    
                    SegmentedIconToggle(
                        systemName: "wand.and.stars",
                        activeSystemName: "wand.and.stars",
                        isOn: $appState.enableFinalizing,
                        hoverText: MainViewPresentation.postProcessingHint(isOn: appState.enableFinalizing),
                        id: "toggle-postprocess"
                    )
                    
                    iconBarDivider
                    
                    SegmentedIconToggle(
                        systemName: "dock.rectangle",
                        activeSystemName: "dock.rectangle",
                        isOn: $appState.showDockIcon,
                        hoverText: MainViewPresentation.dockIconHint(isOn: appState.showDockIcon),
                        id: "toggle-dock"
                    )
                    
                    iconBarDivider
                    
                    languageCell
                    
                    iconBarDivider
                    
                    SegmentedIconToggle(
                        systemName: "waveform.circle",
                        activeSystemName: "waveform.circle.fill",
                        isOn: $appState.saveRecordingsToDisk,
                        hoverText: MainViewPresentation.saveAudioHint(
                            isOn: appState.saveRecordingsToDisk,
                            path: abbreviatedPath(appState.recordingsDirectory.path)
                        ),
                        id: "toggle-saveaudio"
                    )
                }
                .frame(height: 39)
            }
            .background(MinimalMainView.bgInactive)
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
    }
    
    private var selectedModelIsMultilingual: Bool {
        ModelCatalog.knownModels.first(where: { $0.filename == appState.selectedModel })?.engine == .whisper
    }
    
    private var languageCell: some View {
        let lang = appState.currentLanguage
        let applies = selectedModelIsMultilingual
        return Button(action: {
            withAnimation(.easeOut(duration: 0.12)) { showLanguagePicker.toggle() }
        }) {
            Text(lang.shortLabel)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundColor(MainViewPresentation.foreground(highlighted: MainViewPresentation.either(applies, showLanguagePicker)))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MainViewPresentation.background(active: showLanguagePicker))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .anchorPreference(key: LanguageCellAnchorKey.self, value: .bounds) { $0 }
        .hoverPopup(MainViewPresentation.languageHint(name: lang.name, applies: applies), id: "toggle-language")
    }
    
    // MARK: - Custom Language Picker

    private static let languagePickerWidth: CGFloat = 168

    /// Dropdown panel styled like the rest of the window; a full-window catcher closes it on outside click.
    private func languagePickerOverlay(below cell: CGRect, in geo: GeometryProxy) -> some View {
        let width = MinimalMainView.languagePickerWidth
        let x = MainViewPresentation.languagePickerX(cellMidX: cell.midX, width: width, containerWidth: geo.size.width)
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(0.001)
                .contentShape(Rectangle())
                .onTapGesture { closeLanguagePicker() }

            VStack(spacing: 0) {
                ForEach(AppState.supportedLanguages, id: \.code) { lang in
                    LanguagePickerRow(
                        language: lang,
                        isSelected: lang.code == appState.transcriptionLanguage,
                        action: { select(lang) }
                    )
                    if !MainViewPresentation.isLastLanguage(lang.code, in: AppState.supportedLanguages) {
                        Rectangle()
                            .fill(MinimalMainView.dividerColor)
                            .frame(height: 1)
                    }
                }
            }
            .frame(width: width)
            .background(MinimalMainView.bgInactive)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(MinimalMainView.dividerColor, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.5), radius: 10, x: 0, y: 4)
            .offset(x: x, y: cell.maxY + 6)
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        .onExitCommand { closeLanguagePicker() }
    }

    private func select(_ lang: TranscriptionLanguage) {
        appState.transcriptionLanguage = lang.code
        appState.statusMessage = "Language: \(lang.name)"
        closeLanguagePicker()
    }

    private func closeLanguagePicker() {
        withAnimation(.easeOut(duration: 0.12)) { showLanguagePicker = false }
    }

    private var iconBarDivider: some View {
        Rectangle()
            .fill(MinimalMainView.dividerColor)
            .frame(width: 1)
    }
    
    @ViewBuilder
    private var shortcutRecorderCell: some View {
        if appState.isRecording {
            Button(action: { appState.stopRecording() }) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(MinimalMainView.textBright)
                        .frame(width: 6, height: 6)
                    Text("Recording…")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(MinimalMainView.textBright)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MinimalMainView.bgActive)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverPopup("Click or press \(appState.currentHotkey.displayString) to finish • Esc to cancel", id: "hotkey-rec")
        } else {
            KeyboardShortcuts.Recorder(for: .toggleDictation) { newShortcut in
                if let shortcut = newShortcut {
                    appState.currentHotkey = shortcut
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .hoverPopup("Dictation shortcut — click to rebind", id: "hotkey-cell")
        }
    }
    
    // MARK: - Helpers & Overlays
    
    private var quitToastView: some View {
        Text("Press ⌘Q again to quit")
            .font(.system(size: 14, weight: .medium))
            .foregroundColor(MinimalMainView.textBright)
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .background(MinimalMainView.bgActive)
            .clipShape(Capsule())
            .shadow(color: Color.black.opacity(0.45), radius: 10, x: 0, y: 4)
    }
    
    private var activeModelDisplayName: String {
        ModelCatalog.knownModels.first(where: { $0.filename == appState.selectedModel })?.displayName
            ?? appState.selectedModel
    }
    
    private func abbreviatedPath(_ path: String) -> String {
        MainViewPresentation.abbreviatedPath(path)
    }
}
