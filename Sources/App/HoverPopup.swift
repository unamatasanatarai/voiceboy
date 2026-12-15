import SwiftUI

// MARK: - Instant Minimalist Hover Popup

struct HoverTipData: Equatable {
    let id: String
    let text: String
    let anchor: Anchor<CGRect>
    
    static func == (lhs: HoverTipData, rhs: HoverTipData) -> Bool {
        lhs.id == rhs.id && lhs.text == rhs.text
    }
}

struct HoverTipKey: PreferenceKey {
    static var defaultValue: HoverTipData? = nil
    static func reduce(value: inout HoverTipData?, nextValue: () -> HoverTipData?) {
        // Keep the innermost hovered child's tooltip instead of letting outer row containers overwrite it
        MainViewPresentation.keepFirst(&value, nextValue)
    }
}

struct HoverPopupModifier: ViewModifier {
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
struct LanguageCellAnchorKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

extension View {
    func hoverPopup(_ text: String, id: String? = nil) -> some View {
        modifier(HoverPopupModifier(id: id ?? text, text: text))
    }
}

/// The tooltip bubble drawn above (or below, near the top edge) the hovered control.
struct HoverTipOverlay: View {
    let tip: HoverTipData
    let geo: GeometryProxy

    var body: some View {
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
}
