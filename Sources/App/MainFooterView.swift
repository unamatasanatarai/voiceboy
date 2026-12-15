import SwiftUI

/// The one-line footer: status or download error, recordings-folder buttons, models folder and FUTO links.
struct MainFooterView: View {
    @ObservedObject var appState = AppState.shared
    @ObservedObject var downloadManager = ModelDownloadManager.shared

    var body: some View {
        footerBar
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

    private func abbreviatedPath(_ path: String) -> String {
        MainViewPresentation.abbreviatedPath(path)
    }
}
