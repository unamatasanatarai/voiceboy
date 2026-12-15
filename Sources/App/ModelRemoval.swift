import Foundation

/// Deletes a downloaded model by moving it to the Trash, so a mistaken delete can be undone from Finder.
enum ModelRemoval {
    /// Moves a file or bundle directory out of the models folder (the Trash in the app; tests inject a plain delete).
    typealias Remover = (URL) throws -> Void

    static let moveToTrash: Remover = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// The selected model after `deleted` is gone: unchanged unless it was the one deleted, in which case
    /// whichever installed model `resolve` falls back to.
    static func selectionAfterDeleting(_ deleted: String, selected: String, resolve: (String) -> String) -> String {
        selected == deleted ? resolve(deleted) : selected
    }

    /// Removes `model` from `downloads`' models folder, refreshes the installed list and fixes up the selection.
    /// Refused while dictating: the running session may be reading the model.
    static func delete(
        _ model: ModelInfo,
        appState: AppState,
        downloads: ModelDownloadManager,
        remover: Remover = moveToTrash,
        resolve: (String) -> String = StoredSettings.resolvedModelName
    ) {
        guard !appState.isRecording else {
            appState.statusMessage = "Stop dictating before deleting a model"
            return
        }
        do {
            try remover(downloads.modelsDirectory.appendingPathComponent(model.filename))
        } catch {
            appState.statusMessage = "Could not delete \(model.displayName): \(error.localizedDescription)"
            return
        }
        downloads.refreshDownloadedModels()
        appState.selectedModel = selectionAfterDeleting(model.filename, selected: appState.selectedModel, resolve: resolve)
        appState.statusMessage = "Moved \(model.displayName) to the Trash"
    }
}
