import SwiftUI
import AppKit

// MARK: - Instant Minimalist Hover Popup

private struct HoverTipData: Equatable {
    let id: String
    let text: String
    let anchor: Anchor<CGRect>
    
    static func == (lhs: HoverTipData, rhs: HoverTipData) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text
    }
}

private struct HoverTipKey: PreferenceKey {
    static var defaultValue: HoverTipData? = nil
    static func reduce(value: inout HoverTipData?, nextValue: () -> HoverTipData?) {
        // Keep the innermost hovered child's tooltip instead of letting outer row containers overwrite it
        MainViewPresentation.keepFirst(&value, nextValue)
    }
}

private struct HoverPopupModifier: ViewModifier {
    let id: String
    let text: String
    @State private var isHovered = false
    
    func body(content: Content) -> some View {
        content
            .help(text)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.10)) {
                    isHovered = hovering
                }
            }
            .anchorPreference(key: HoverTipKey.self, value: .bounds) { anchor in
                MainViewPresentation.hoverTip(isHovered: isHovered, text: text) {
                    HoverTipData(id: id, text: text, anchor: anchor)
                }
            }
    }
}

/// Bounds of the language cell, so the custom language picker can drop down right below it.
private struct LanguageCellAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private extension View {
    func hoverPopup(_ text: String, id: String? = nil) -> some View {
        modifier(HoverPopupModifier(id: id ?? text, text: text))
    }
}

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
                    
                    modelsVerticalControl
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 10)
                
                Spacer(minLength: 0)
                
                Divider()
                    .background(MinimalMainView.dividerColor)
                    .padding(.horizontal, 14)
                
                footerBar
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
                    hoverTipOverlay(for: tip, in: geo)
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
        AudioTranscriber.knownModels.first(where: { $0.filename == appState.selectedModel })?.engine == .whisper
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
    
    // MARK: - Compact Models Card (all 8 models visible without scrolling)
    
    private var modelsVerticalControl: some View {
        let models = AudioTranscriber.knownModels
        return ScrollView(.vertical, showsIndicators: false) {
            VStack(spacing: 0) {
                ForEach(0..<models.count, id: \.self) { index in
                    let model = models[index]
                    let state = rowState(for: model)

                    modelRow(model: model, state: state)

                    if index < models.count - 1 {
                        modelDivider(isSelected: state.isSelected, next: models[index + 1])
                    }
                }
            }
        }
        .frame(height: 303)
        .background(MinimalMainView.bgInactive)
        .clipShape(RoundedRectangle(cornerRadius: 7))
    }

    private func rowState(for model: AudioTranscriber.ModelInfo) -> ModelRowState {
        let isDownloaded = downloadManager.isModelDownloaded(model.filename)
        return ModelRowState(
            isDownloaded: isDownloaded,
            isDownloading: downloadManager.isDownloading(model.filename),
            isSelected: MainViewPresentation.isRowSelected(
                selectedModel: appState.selectedModel,
                filename: model.filename,
                isDownloaded: isDownloaded
            ),
            progress: downloadManager.downloadProgress[model.filename] ?? 0.0
        )
    }

    private func modelDivider(isSelected: Bool, next nextModel: AudioTranscriber.ModelInfo) -> some View {
        let isNextSelected = rowState(for: nextModel).isSelected
        return Rectangle()
            .fill(MinimalMainView.dividerColor)
            .frame(height: 1)
            .opacity(MainViewPresentation.dividerOpacity(isSelected: isSelected, isNextSelected: isNextSelected))
    }

    private func modelRow(model: AudioTranscriber.ModelInfo, state: ModelRowState) -> some View {
        let kind = MainViewPresentation.modelKind(
            engine: model.engine,
            filename: model.filename,
            languageName: appState.currentLanguage.name
        )
        let actionHint = MainViewPresentation.modelActionHint(state)
        let isSelected = state.isSelected

        return Button(action: { handleModelTap(model, state: state) }) {
            HStack(spacing: 9) {
                Image(systemName: kind.icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(MainViewPresentation.foreground(highlighted: isSelected))
                    .frame(width: 15)

                Text(model.displayName)
                    .font(.system(size: 12, weight: MainViewPresentation.weight(selected: isSelected)))
                    .foregroundColor(MainViewPresentation.foreground(highlighted: isSelected))
                    .lineLimit(1)

                Text(compactSpecs(model.parameterCount))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(MinimalMainView.textGray.opacity(MainViewPresentation.specsOpacity(selected: isSelected)))
                    .lineLimit(1)

                Spacer(minLength: 4)

                modelTrailingIndicator(model: model, state: state)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 37)
            .background(MainViewPresentation.background(active: isSelected))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverPopup("\(kind.hint) · \(model.bestFor) (\(actionHint))", id: "model-\(model.filename)")
    }

    private func handleModelTap(_ model: AudioTranscriber.ModelInfo, state: ModelRowState) {
        MainViewPresentation.performModelTap(
            state,
            select: {
                withAnimation(.easeInOut(duration: 0.15)) {
                    appState.selectedModel = model.filename
                    appState.statusMessage = "Switched to \(model.displayName)"
                }
            },
            download: { downloadManager.startDownload(model: model) }
        )
    }

    @ViewBuilder
    private func modelTrailingIndicator(model: AudioTranscriber.ModelInfo, state: ModelRowState) -> some View {
        if state.isDownloaded {
            downloadedIndicator(isSelected: state.isSelected)
        } else {
            notDownloadedIndicator(model: model, state: state)
        }
    }

    @ViewBuilder
    private func downloadedIndicator(isSelected: Bool) -> some View {
        if isSelected {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundColor(MinimalMainView.textBright)
        } else {
            Circle()
                .stroke(MinimalMainView.textGray.opacity(0.40), lineWidth: 1)
                .frame(width: 9, height: 9)
        }
    }

    @ViewBuilder
    private func notDownloadedIndicator(model: AudioTranscriber.ModelInfo, state: ModelRowState) -> some View {
        if state.isDownloading {
            HStack(spacing: 6) {
                ProgressView()
                    .scaleEffect(0.45)
                    .frame(width: 12, height: 12)
                Text(MainViewPresentation.progressLabel(state.progress))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(MinimalMainView.textGray)
                Button(action: {
                    downloadManager.cancelDownload(filename: model.filename)
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundColor(MinimalMainView.textGray)
                }
                .buttonStyle(.plain)
                .hoverPopup("Cancel download", id: "cancel-\(model.filename)")
            }
        } else {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 13))
                .foregroundColor(MinimalMainView.textGray)
        }
    }

    // MARK: - Minimalist 1-Line Footer

    private var footerBar: some View {
        HStack(spacing: 8) {
            if let errorMsg = MainViewPresentation.visibleError(downloadManager.lastError) {
                downloadErrorView(errorMsg)
            } else {
                footerStatusView
            }

            Spacer(minLength: 6)

            Button(action: { downloadManager.openModelsDirectory() }) {
                HStack(spacing: 3) {
                    Text("Models")
                        .font(.system(size: 9.5, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundColor(MinimalMainView.textGray)
            }
            .buttonStyle(.plain)
            .hoverPopup("Open models folder: \(abbreviatedPath(downloadManager.modelsDirectory.path))", id: "models-folder")

            Link(destination: URL(string: "https://keyboard.futo.tech/voice-input-models")!) {
                HStack(spacing: 3) {
                    Text("FUTO")
                        .font(.system(size: 9.5, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundColor(MinimalMainView.textGray)
            }
            .hoverPopup("Speech models lifted from FUTO (keyboard.futo.tech)", id: "futo-link")
        }
        .frame(height: 18)
    }

    private func downloadErrorView(_ errorMsg: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5))
                .foregroundColor(MinimalMainView.textBright)
            Text(errorMsg)
                .font(.system(size: 10))
                .foregroundColor(MinimalMainView.textGray)
                .lineLimit(1)
            Button(action: { downloadManager.lastError = nil }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(MinimalMainView.textGray)
            }
            .buttonStyle(.plain)
            .hoverPopup("Dismiss error", id: "dismiss-dl-err")
        }
        .hoverPopup(errorMsg, id: "dl-err-msg")
    }

    /// Recordings-folder buttons (when saving audio) followed by the status message; laid out by the footer's HStack.
    @ViewBuilder
    private var footerStatusView: some View {
        if appState.saveRecordingsToDisk {
            HStack(spacing: 7) {
                Button(action: { appState.changeRecordingsDirectory() }) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                        .foregroundColor(MinimalMainView.textGray)
                }
                .buttonStyle(.plain)
                .hoverPopup("Recordings folder: \(abbreviatedPath(appState.recordingsDirectory.path)) — click to change", id: "rec-folder")

                Button(action: { appState.openRecordingsDirectory() }) {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 11))
                        .foregroundColor(MinimalMainView.textGray)
                }
                .buttonStyle(.plain)
                .hoverPopup("Open recordings folder in Finder", id: "rec-finder")
            }
        }

        Text(appState.statusMessage)
            .font(.system(size: 10))
            .foregroundColor(MinimalMainView.textGray)
            .lineLimit(1)
    }
    // MARK: - Helpers & Overlays
    
    @ViewBuilder
    private func hoverTipOverlay(for tip: HoverTipData, in geo: GeometryProxy) -> some View {
        let rect = geo[tip.anchor]
        let placeBelow = rect.minY < 56
        let anchorY = placeBelow ? rect.maxY + 20 : max(20, rect.minY - 22)
        let clampedX = min(max(rect.midX, 136), geo.size.width - 136)
        
        Text(tip.text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundColor(MinimalMainView.textBright)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: 260)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(MinimalMainView.bgActive)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(MinimalMainView.dividerColor, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 6, x: 0, y: 2)
            .position(x: clampedX, y: anchorY)
            .transition(.opacity)
    }
    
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
        AudioTranscriber.knownModels.first(where: { $0.filename == appState.selectedModel })?.displayName
            ?? appState.selectedModel
    }
    
    private func compactSpecs(_ raw: String) -> String {
        MainViewPresentation.compactSpecs(raw)
    }
    
    private func abbreviatedPath(_ path: String) -> String {
        MainViewPresentation.abbreviatedPath(path)
    }
}

// MARK: - Segmented Icon Toggle Cell

private struct SegmentedIconToggle: View {
    let systemName: String
    let activeSystemName: String
    @Binding var isOn: Bool
    let hoverText: String
    let id: String
    
    var body: some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.15)) {
                isOn.toggle()
            }
        }) {
            Image(systemName: MainViewPresentation.toggleIcon(isOn: isOn, on: activeSystemName, off: systemName))
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(MainViewPresentation.foreground(highlighted: isOn))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(MainViewPresentation.background(active: isOn))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .hoverPopup(hoverText, id: id)
    }
}

// MARK: - Language Picker Row

private struct LanguagePickerRow: View {
    let language: TranscriptionLanguage
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let highlighted = MainViewPresentation.either(isSelected, isHovered)
        return Button(action: action) {
            HStack(spacing: 10) {
                Text(language.shortLabel)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(MainViewPresentation.foreground(highlighted: isSelected))
                    .frame(width: 20, alignment: .leading)
                Text(language.name)
                    .font(.system(size: 12.5, weight: MainViewPresentation.weight(selected: isSelected)))
                    .foregroundColor(MainViewPresentation.foreground(highlighted: highlighted))
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(MinimalMainView.textBright)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(MainViewPresentation.background(active: highlighted))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered = $0 }
    }
}
