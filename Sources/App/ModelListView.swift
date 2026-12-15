import SwiftUI

/// The models card: one row per known model; tap to select or download, right-click a downloaded one to delete it.
struct ModelListView: View {
    @ObservedObject var appState = AppState.shared
    @ObservedObject var downloadManager = ModelDownloadManager.shared

    var body: some View {
        modelsVerticalControl
    }

    // MARK: - Compact Models Card (all 8 models visible without scrolling)
    
    private var modelsVerticalControl: some View {
        let models = ModelCatalog.knownModels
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

    private func rowState(for model: ModelInfo) -> ModelRowState {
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

    private func modelDivider(isSelected: Bool, next nextModel: ModelInfo) -> some View {
        let isNextSelected = rowState(for: nextModel).isSelected
        return Rectangle()
            .fill(MinimalMainView.dividerColor)
            .frame(height: 1)
            .opacity(MainViewPresentation.dividerOpacity(isSelected: isSelected, isNextSelected: isNextSelected))
    }

    private func modelRow(model: ModelInfo, state: ModelRowState) -> some View {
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
        .contextMenu {
            if state.isDownloaded {
                Button("Move to Trash") {
                    ModelRemoval.delete(model, appState: appState, downloads: downloadManager)
                }
            }
        }
        .hoverPopup("\(kind.hint) · \(model.bestFor) (\(actionHint))", id: "model-\(model.filename)")
    }

    private func handleModelTap(_ model: ModelInfo, state: ModelRowState) {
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
    private func modelTrailingIndicator(model: ModelInfo, state: ModelRowState) -> some View {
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
    private func notDownloadedIndicator(model: ModelInfo, state: ModelRowState) -> some View {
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

    private func compactSpecs(_ raw: String) -> String {
        MainViewPresentation.compactSpecs(raw)
    }
}
