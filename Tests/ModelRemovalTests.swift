import Foundation

// Tests for: ModelRemoval.swift (deleting a downloaded model from the models list)

private struct RemovalFailure: Error {}

extension VoiceBoyTests {
    static func testModelRemoval() {
        print("\n[ModelRemoval] Deleting downloaded models")
        testModelRemovalSelection()
        testModelRemovalDeletesAndRefreshes()
        testModelRemovalRefusals()
    }

    static func testModelRemovalSelection() {
        let resolve: (String) -> String = { _ in "fallback.bin" }
        assert(ModelRemoval.selectionAfterDeleting("a.bin", selected: "a.bin", resolve: resolve) == "fallback.bin", "Deleting the selected model selects the fallback")
        assert(ModelRemoval.selectionAfterDeleting("a.bin", selected: "b.bin", resolve: resolve) == "b.bin", "Deleting another model keeps the selection")

        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-no-such-model-\(UUID().uuidString)")
        assert((try? ModelRemoval.moveToTrash(missing)) == nil, "Moving a missing model to the Trash fails instead of pretending")
    }

    /// Runs `body` with AppState's selection and status restored afterwards (selection is persisted in UserDefaults).
    private static func withSavedAppState(_ body: (AppState) -> Void) {
        let appState = AppState.shared
        let savedModel = appState.selectedModel
        let savedStatus = appState.statusMessage
        defer {
            appState.selectedModel = savedModel
            appState.statusMessage = savedStatus
            appState.isRecording = false
        }
        body(appState)
    }

    /// A harness with one installed single-file model.
    private static func removalHarness() -> (DownloadsTestHarness, ModelInfo) {
        let data = Data("model".utf8)
        let model = downloadsSingleModel(filename: "removable.bin", url: "https://huggingface.co/x/removable.bin", data: data)
        let h = DownloadsTestHarness(catalog: [model])
        try? FileManager.default.createDirectory(at: h.modelsDir, withIntermediateDirectories: true)
        try? data.write(to: h.modelsDir.appendingPathComponent(model.filename))
        h.manager.refreshDownloadedModels()
        return (h, model)
    }

    static func testModelRemovalDeletesAndRefreshes() {
        withSavedAppState { appState in
            let (h, model) = removalHarness()
            defer { h.cleanup() }
            let file = h.modelsDir.appendingPathComponent(model.filename)
            assert(h.manager.isModelDownloaded(model.filename), "Removal fixture: model starts installed")

            appState.selectedModel = "other.bin"
            var removed: [URL] = []
            ModelRemoval.delete(model, appState: appState, downloads: h.manager, remover: { url in
                removed.append(url)
                try FileManager.default.removeItem(at: url)
            }, resolve: { _ in "fallback.bin" })
            assert(removed == [file], "Delete removes exactly the model's path in the models folder")
            assert(!FileManager.default.fileExists(atPath: file.path), "Deleted model file is gone")
            assert(!h.manager.isModelDownloaded(model.filename), "Deleted model is no longer listed as downloaded")
            assert(appState.selectedModel == "other.bin", "Deleting an unselected model keeps the selection")
            assert(appState.statusMessage == "Moved Test to the Trash", "Delete reports the model it moved: \(appState.statusMessage)")

            let (h2, model2) = removalHarness()
            defer { h2.cleanup() }
            appState.selectedModel = model2.filename
            ModelRemoval.delete(model2, appState: appState, downloads: h2.manager, remover: { try FileManager.default.removeItem(at: $0) }, resolve: { _ in "fallback.bin" })
            assert(appState.selectedModel == "fallback.bin", "Deleting the selected model switches to the fallback")
        }
    }

    static func testModelRemovalRefusals() {
        withSavedAppState { appState in
            let (h, model) = removalHarness()
            defer { h.cleanup() }
            appState.selectedModel = model.filename
            var calls = 0

            appState.isRecording = true
            ModelRemoval.delete(model, appState: appState, downloads: h.manager, remover: { _ in calls += 1 }, resolve: { _ in "fallback.bin" })
            assert(calls == 0, "No model is deleted while dictating")
            assert(appState.statusMessage == "Stop dictating before deleting a model", "Delete while dictating explains why it was refused")
            appState.isRecording = false

            ModelRemoval.delete(model, appState: appState, downloads: h.manager, remover: { _ in throw RemovalFailure() }, resolve: { _ in "fallback.bin" })
            assert(appState.statusMessage.hasPrefix("Could not delete Test: "), "A failed delete is reported: \(appState.statusMessage)")
            assert(h.manager.isModelDownloaded(model.filename), "A failed delete leaves the model listed")
            assert(appState.selectedModel == model.filename, "A failed delete keeps the selection")
        }
    }
}
