import SwiftUI

// MARK: - Segmented Icon Toggle Cell

struct SegmentedIconToggle: View {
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

struct LanguagePickerRow: View {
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
