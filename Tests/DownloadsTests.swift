import Foundation
import Cocoa
import AVFoundation

/// Download task double: records resume/cancel, never touches the network.
final class FakeModelDownloadTask: ModelDownloadTaskHandle {
    let taskIdentifier: Int
    var resumed = false
    var cancelled = false

    init(taskIdentifier: Int) {
        self.taskIdentifier = taskIdentifier
    }

    func resume() { resumed = true }
    func cancel() { cancelled = true }
}

/// Mutable models-directory location shared with a manager's provider closure.
final class DownloadsTestDirectoryBox {
    var url: URL
    init(_ url: URL) { self.url = url }
}

/// A manager wired to a temp models directory, synchronous main-queue dispatch and fake tasks.
final class DownloadsTestHarness {
    let root: URL
    let modelsBox: DownloadsTestDirectoryBox
    let manager: ModelDownloadManager
    var tasks: [FakeModelDownloadTask] = []
    private var nextTaskID = 7000

    init(catalog: [AudioTranscriber.ModelInfo]) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-downloads-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let box = DownloadsTestDirectoryBox(root.appendingPathComponent("models", isDirectory: true))
        modelsBox = box
        manager = ModelDownloadManager(modelsDirectoryProvider: { box.url }, modelCatalog: catalog)
        manager.dispatchMain = { work in work() }
        manager.taskFactory = { [unowned self] _ in
            self.nextTaskID += 1
            let task = FakeModelDownloadTask(taskIdentifier: self.nextTaskID)
            self.tasks.append(task)
            return task
        }
        // Make sure a completed install never rewrites the persisted model selection.
        manager.downloadedModels.insert(AppState.shared.selectedModel)
    }

    var modelsDir: URL { modelsBox.url }

    /// Writes `data` to a fresh file standing in for URLSession's temporary download location.
    func downloadedFile(_ data: Data) -> URL {
        let url = root.appendingPathComponent("dl-\(UUID().uuidString).tmp")
        try? data.write(to: url)
        return url
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

extension VoiceBoyTests {
    static func runDownloadsTests() {
        print("\n[Downloads] CRAP coverage tests...")
        testDownloadsPureHelpers()
        testDownloadsFileHelpers()
        testDownloadsSingleFileFlow()
        testDownloadsSingleFileFailures()
        testDownloadsRedirectProgressAndCompletion()
        testDownloadsBundleFlow()
        testDownloadsBundleFailures()
        testSingleInstanceLock()
        testAppDelegateDecisions()
    }

    // MARK: - Fixtures

    static func downloadsSHA(_ data: Data) -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-sha-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try? data.write(to: url)
        return (try? ModelDownloadManager.computeSHA256(of: url)) ?? ""
    }

    static func downloadsSingleModel(filename: String, url: String, data: Data) -> AudioTranscriber.ModelInfo {
        return AudioTranscriber.ModelInfo(
            filename: filename,
            displayName: "Test",
            category: "English",
            parameterCount: "1",
            bestFor: "tests",
            recommendation: "",
            downloadURL: url,
            expectedSizeBytes: Int64(data.count),
            sha256: downloadsSHA(data)
        )
    }

    static let downloadsBundleMeta = Data("{\"meta\":true}".utf8)
    static let downloadsBundleWeights = Data(repeating: 7, count: 300)

    static func downloadsBundleModel(filename: String = "asr4all-test", firstURL: String = "https://huggingface.co/futo-org/t/metadata.json", secondPath: String = "asr4all.onnx.data") -> AudioTranscriber.ModelInfo {
        let files = [
            AudioTranscriber.BundleFile(relativePath: "metadata.json", downloadURL: firstURL, expectedSizeBytes: Int64(downloadsBundleMeta.count), sha256: downloadsSHA(downloadsBundleMeta)),
            AudioTranscriber.BundleFile(relativePath: secondPath, downloadURL: "https://huggingface.co/futo-org/t/w.data", expectedSizeBytes: Int64(downloadsBundleWeights.count), sha256: downloadsSHA(downloadsBundleWeights)),
        ]
        return AudioTranscriber.ModelInfo(
            filename: filename,
            displayName: "Bundle",
            category: "English",
            parameterCount: "1",
            bestFor: "tests",
            recommendation: "",
            downloadURL: "",
            expectedSizeBytes: Int64(downloadsBundleMeta.count + downloadsBundleWeights.count),
            sha256: "",
            engine: .asr4all,
            bundleFiles: files
        )
    }

    static func httpResponse(_ status: Int) -> HTTPURLResponse? {
        return HTTPURLResponse(url: URL(string: "https://huggingface.co/x")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)
    }

    // MARK: - Pure helpers

    static func testDownloadsPureHelpers() {
        let single = downloadsSingleModel(filename: "s.bin", url: "https://huggingface.co/s.bin", data: Data([1]))
        let bundle = downloadsBundleModel()
        let emptyBundle = AudioTranscriber.ModelInfo(filename: "e", displayName: "", category: "", parameterCount: "", bestFor: "", recommendation: "", downloadURL: "", expectedSizeBytes: 0, sha256: "", engine: .asr4all, bundleFiles: [])
        assert(!ModelDownloadManager.usesBundleDownload(single), "Whisper model uses single-file download")
        assert(ModelDownloadManager.usesBundleDownload(bundle), "ASR4ALL model with files uses bundle download")
        assert(!ModelDownloadManager.usesBundleDownload(emptyBundle), "ASR4ALL model without bundle files falls back to single download")

        assert(ModelDownloadManager.allBundleURLsAllowed(bundle), "Trusted HTTPS bundle URLs are allowed")
        assert(ModelDownloadManager.allBundleURLsAllowed(emptyBundle), "Empty bundle has no rejected URLs")
        assert(!ModelDownloadManager.allBundleURLsAllowed(downloadsBundleModel(firstURL: "http://huggingface.co/m.json")), "HTTP bundle URL is rejected")
        assert(!ModelDownloadManager.allBundleURLsAllowed(downloadsBundleModel(firstURL: "https://evil.example.com/m.json")), "Untrusted bundle host is rejected")
        if URL(string: "") == nil {
            assert(!ModelDownloadManager.allBundleURLsAllowed(downloadsBundleModel(firstURL: "")), "Unparseable bundle URL is rejected")
        }

        assert(ModelDownloadManager.bundleProgress(completedBytes: 0, totalBytesWritten: 0, totalExpectedBytes: 100) == 0.01, "Bundle progress is clamped to >= 0.01")
        assert(ModelDownloadManager.bundleProgress(completedBytes: 90, totalBytesWritten: 50, totalExpectedBytes: 100) == 0.99, "Bundle progress is clamped to <= 0.99")
        assert(ModelDownloadManager.bundleProgress(completedBytes: 20, totalBytesWritten: 30, totalExpectedBytes: 100) == 0.5, "Bundle progress adds completed files and current bytes")

        assert(ModelDownloadManager.singleFileProgress(totalBytesWritten: 10, totalBytesExpectedToWrite: 0) == nil, "Unknown length gives no progress update")
        assert(ModelDownloadManager.singleFileProgress(totalBytesWritten: 25, totalBytesExpectedToWrite: 100) == 0.25, "Known length gives written/expected")

        let err = NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"])
        assert(ModelDownloadManager.completionErrorMessage(err, wasUserCancelled: true) == nil, "User-cancelled download reports no error")
        assert(ModelDownloadManager.completionErrorMessage(err, wasUserCancelled: false) == "Download failed: boom", "Transport error is reported")

        assert(ModelDownloadManager.failedHTTPStatus(nil) == nil, "Missing response is not an HTTP failure")
        assert(ModelDownloadManager.failedHTTPStatus(URLResponse(url: URL(string: "https://huggingface.co")!, mimeType: nil, expectedContentLength: 0, textEncodingName: nil)) == nil, "Non-HTTP response is not an HTTP failure")
        assert(ModelDownloadManager.failedHTTPStatus(httpResponse(200)) == nil, "HTTP 200 is success")
        assert(ModelDownloadManager.failedHTTPStatus(httpResponse(299)) == nil, "HTTP 299 is success")
        assert(ModelDownloadManager.failedHTTPStatus(httpResponse(199)) == 199, "HTTP 199 is failure")
        assert(ModelDownloadManager.failedHTTPStatus(httpResponse(300)) == 300, "HTTP 300 is failure")
        assert(ModelDownloadManager.failedHTTPStatus(httpResponse(404)) == 404, "HTTP 404 is failure")
    }

    // MARK: - File helpers

    static func testDownloadsFileHelpers() {
        let h = DownloadsTestHarness(catalog: [])
        defer { h.cleanup() }
        let data = Data("payload".utf8)
        let file = h.downloadedFile(data)

        assert(ModelDownloadManager.integrityError(at: file, expectedSize: Int64(data.count), expectedSHA256: downloadsSHA(data), fallback: "fb") == nil, "Matching size and hash pass integrity")
        let sizeErr = ModelDownloadManager.integrityError(at: file, expectedSize: 1, expectedSHA256: downloadsSHA(data), fallback: "fb")
        assert(sizeErr?.contains("size mismatch") == true, "Size mismatch is reported: \(sizeErr ?? "nil")")
        let hashErr = ModelDownloadManager.integrityError(at: file, expectedSize: Int64(data.count), expectedSHA256: String(repeating: "0", count: 64), fallback: "fb")
        assert(hashErr?.contains("SHA-256") == true, "Hash mismatch is reported")

        let staging = try? ModelDownloadManager.prepareStagingDirectory(modelsDir: h.modelsDir, filename: "m")
        assert(staging?.lastPathComponent == ".tmp-m", "Staging directory is .tmp-<filename>")
        try? Data([1]).write(to: h.modelsDir.appendingPathComponent(".tmp-m/old"))
        let again = try? ModelDownloadManager.prepareStagingDirectory(modelsDir: h.modelsDir, filename: "m")
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: again?.path ?? "")) ?? ["?"]
        assert(again != nil && leftovers.isEmpty, "Re-preparing staging directory empties it")

        let blocker = h.root.appendingPathComponent("blocker")
        try? Data([1]).write(to: blocker)
        let failed = try? ModelDownloadManager.prepareStagingDirectory(modelsDir: blocker.appendingPathComponent("models"), filename: "m")
        assert(failed == nil, "Staging preparation fails under a regular file")

        let target = h.root.appendingPathComponent("deep/dir/file.bin")
        do {
            try ModelDownloadManager.stageBundleFile(from: file, to: target)
            assert(FileManager.default.fileExists(atPath: target.path) && !FileManager.default.fileExists(atPath: file.path), "Bundle file is moved into a created subdirectory")
        } catch {
            assert(false, "stageBundleFile threw \(error)")
        }
        let replacement = h.downloadedFile(Data("new".utf8))
        try? ModelDownloadManager.replaceItem(at: target, with: replacement)
        assert((try? Data(contentsOf: target)) == Data("new".utf8), "replaceItem overwrites an existing destination")

        let installSource = h.downloadedFile(Data("model".utf8))
        try? ModelDownloadManager.installFile(from: installSource, modelsDir: h.root.appendingPathComponent("fresh"), filename: "x.bin")
        assert(FileManager.default.fileExists(atPath: h.root.appendingPathComponent("fresh/x.bin").path), "installFile creates the models directory and moves the model")

        let whisper = downloadsSingleModel(filename: "w.bin", url: "https://huggingface.co/w.bin", data: Data([1]))
        let bundle = downloadsBundleModel(filename: "asr4all-x")
        assert(ModelDownloadManager.installedModelFilenames(in: h.modelsDir, models: [whisper, bundle]).isEmpty, "No models installed in an empty directory")
        try? Data([1]).write(to: h.modelsDir.appendingPathComponent("w.bin"))
        try? FileManager.default.createDirectory(at: h.modelsDir.appendingPathComponent("asr4all-x"), withIntermediateDirectories: true)
        assert(ModelDownloadManager.installedModelFilenames(in: h.modelsDir, models: [whisper, bundle]) == ["w.bin"], "Installed single file is found; incomplete bundle is not")
        h.manager.refreshDownloadedModels()
        assert(h.manager.downloadedModels == [], "refreshDownloadedModels uses the injected catalog and directory")
    }

    // MARK: - Single-file downloads

    static func testDownloadsSingleFileFlow() {
        let data = Data("whisper-model-bytes".utf8)
        let known = downloadsSingleModel(filename: "known.bin", url: "https://huggingface.co/known.bin", data: data)
        let h = DownloadsTestHarness(catalog: [known])
        defer { h.cleanup() }
        let m = h.manager

        m.startDownload(model: known)
        assert(m.isDownloading("known.bin") && m.downloadProgress["known.bin"] == 0.01, "Trusted download starts at 1%")
        assert(h.tasks.count == 1 && h.tasks[0].resumed, "Download task is created and resumed")
        m.startDownload(model: known)
        assert(h.tasks.count == 1, "Duplicate start of an active download is ignored")

        let tid = h.tasks[0].taskIdentifier
        m.handleProgress(taskIdentifier: tid, totalBytesWritten: 5, totalBytesExpectedToWrite: 0)
        assert(m.downloadProgress["known.bin"] == 0.01, "Unknown content length leaves progress unchanged")
        m.handleProgress(taskIdentifier: tid, totalBytesWritten: 50, totalBytesExpectedToWrite: 100)
        assert(m.downloadProgress["known.bin"] == 0.5, "Progress follows bytes written")
        m.handleProgress(taskIdentifier: 1, totalBytesWritten: 50, totalBytesExpectedToWrite: 100)

        m.handleFinishedDownload(taskIdentifier: 1, response: httpResponse(200), location: h.downloadedFile(data))
        assert(m.isDownloading("known.bin"), "Finish for an unknown task is ignored")

        m.handleFinishedDownload(taskIdentifier: tid, response: httpResponse(200), location: h.downloadedFile(data))
        assert(FileManager.default.fileExists(atPath: h.modelsDir.appendingPathComponent("known.bin").path), "Verified model is moved into the models directory")
        assert(m.isModelDownloaded("known.bin") && !m.isDownloading("known.bin") && m.lastError == nil, "Verified model is marked downloaded")
        m.handleCompletion(taskIdentifier: tid, error: nil)

        // Re-download over an existing file; a model missing from the catalog is installed without metadata checks.
        let uncatalogued = downloadsSingleModel(filename: "other.bin", url: "https://huggingface.co/other.bin", data: Data([1]))
        m.startDownload(model: uncatalogued)
        let tid2 = h.tasks[1].taskIdentifier
        m.handleFinishedDownload(taskIdentifier: tid2, response: nil, location: h.downloadedFile(Data("anything".utf8)))
        assert(m.isModelDownloaded("other.bin"), "Model without catalog metadata is installed")

        m.startDownload(model: uncatalogued)
        let tid3 = h.tasks[2].taskIdentifier
        m.handleCompletion(taskIdentifier: tid3, error: nil)
        m.handleFinishedDownload(taskIdentifier: tid3, response: nil, location: h.downloadedFile(data))
        assert(m.isDownloading("other.bin"), "Completion without error forgets the task mapping")
        m.cancelDownload(filename: "other.bin")
    }

    static func testDownloadsSingleFileFailures() {
        let data = Data("whisper-model-bytes".utf8)
        let known = downloadsSingleModel(filename: "known.bin", url: "https://huggingface.co/known.bin", data: data)
        let h = DownloadsTestHarness(catalog: [known])
        defer { h.cleanup() }
        let m = h.manager

        m.startDownload(model: downloadsSingleModel(filename: "http.bin", url: "http://huggingface.co/x.bin", data: data))
        assert(m.lastError == ModelDownloadManager.untrustedURLMessage && !m.isDownloading("http.bin"), "HTTP download URL is rejected")
        m.lastError = nil
        if URL(string: "") == nil {
            m.startDownload(model: downloadsSingleModel(filename: "bad.bin", url: "", data: data))
            assert(m.lastError == nil && !m.isDownloading("bad.bin") && h.tasks.isEmpty, "Unparseable URL is ignored silently")
        }

        // HTTP error status
        m.startDownload(model: known)
        var location = h.downloadedFile(data)
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(404), location: location)
        assert(m.lastError == "Download failed for known.bin: server returned HTTP 404", "HTTP error status is reported")
        assert(!FileManager.default.fileExists(atPath: location.path) && !m.isDownloading("known.bin"), "HTTP error discards the file and the download")

        // Integrity failure
        m.startDownload(model: known)
        location = h.downloadedFile(Data("tampered".utf8))
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: location)
        assert(m.lastError?.contains("Integrity check failed") == true, "Tampered download fails integrity check")
        assert(!FileManager.default.fileExists(atPath: location.path) && !m.isModelDownloaded("known.bin"), "Tampered download is deleted and not installed")

        // Save failure (file vanished; model not in catalog so no verification)
        let other = downloadsSingleModel(filename: "other.bin", url: "https://huggingface.co/o.bin", data: data)
        m.startDownload(model: other)
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: nil, location: h.root.appendingPathComponent("missing"))
        assert(m.lastError?.hasPrefix("Failed to save model:") == true, "Move failure is reported")

        // Transport error vs. user cancel
        m.startDownload(model: other)
        let failing = h.tasks.last!
        m.handleCompletion(taskIdentifier: failing.taskIdentifier, error: NSError(domain: "t", code: 2, userInfo: [NSLocalizedDescriptionKey: "offline"]))
        assert(m.lastError == "Download failed: offline" && !m.isDownloading("other.bin"), "Transport error ends the download")

        m.lastError = nil
        m.startDownload(model: other)
        let cancelled = h.tasks.last!
        m.cancelDownload(filename: "other.bin")
        assert(cancelled.cancelled && !m.isDownloading("other.bin") && m.downloadProgress["other.bin"] == nil, "Cancel stops the task and clears state")
        m.handleCompletion(taskIdentifier: cancelled.taskIdentifier, error: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled))
        assert(m.lastError == nil, "Completion of a cancelled task reports nothing")
        m.cancelDownload(filename: "never-started.bin")
        assert(m.activeDownloads.isEmpty, "Cancelling an unknown download is harmless")
    }

    static func testDownloadsRedirectProgressAndCompletion() {
        let known = downloadsSingleModel(filename: "r.bin", url: "https://huggingface.co/r.bin", data: Data([1]))
        let h = DownloadsTestHarness(catalog: [])
        defer { h.cleanup() }
        let m = h.manager

        let good = URLRequest(url: URL(string: "https://cas-bridge.xethub.hf.co/blob")!)
        assert(m.handleRedirect(taskIdentifier: 1, request: good) == good, "Trusted redirect is followed")

        m.startDownload(model: known)
        let tid = h.tasks[0].taskIdentifier
        let evil = URLRequest(url: URL(string: "https://evil.example.com/r.bin")!)
        assert(m.handleRedirect(taskIdentifier: tid, request: evil) == nil, "Untrusted redirect is blocked")
        assert(m.lastError == "Download rejected: untrusted redirect target (https://evil.example.com/r.bin)" && !m.isDownloading("r.bin"), "Blocked redirect aborts the download")

        m.lastError = nil
        var noURL = URLRequest(url: URL(string: "https://huggingface.co")!)
        noURL.url = nil
        assert(m.handleRedirect(taskIdentifier: 99, request: noURL) == nil, "Redirect without URL is blocked")
        assert(m.lastError == nil, "Blocked redirect of an unknown task changes nothing")

        m.startDownload(model: known)
        _ = m.handleRedirect(taskIdentifier: h.tasks[1].taskIdentifier, request: noURL)
        assert(m.lastError == "Download rejected: untrusted redirect target ((nil))", "Missing redirect URL is reported as (nil)")

        m.handleCompletion(taskIdentifier: 12345, error: NSError(domain: "t", code: 1))
        assert(m.lastError == "Download rejected: untrusted redirect target ((nil))", "Completion of an unknown task is ignored")

        // Delegate entry points forward to the handlers (tasks are never resumed: no network).
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let realTask = session.downloadTask(with: URL(string: "https://huggingface.co/never-started")!)
        m.urlSession(session, downloadTask: realTask, didWriteData: 1, totalBytesWritten: 1, totalBytesExpectedToWrite: 2)
        m.urlSession(session, downloadTask: realTask, didFinishDownloadingTo: h.root.appendingPathComponent("none"))
        m.urlSession(session, task: realTask, didCompleteWithError: nil)
        var forwarded: URLRequest?? = .none
        m.urlSession(session, task: realTask, willPerformHTTPRedirection: httpResponse(302)!, newRequest: good) { forwarded = .some($0) }
        assert(forwarded == .some(good), "Redirect delegate forwards the decision")
        realTask.cancel()
    }

    // MARK: - Bundle downloads

    static func testDownloadsBundleFlow() {
        let bundle = downloadsBundleModel(secondPath: "sub/asr4all.onnx.data")
        let h = DownloadsTestHarness(catalog: [])
        defer { h.cleanup() }
        let m = h.manager
        let staging = h.modelsDir.appendingPathComponent(".tmp-asr4all-test")

        m.startDownload(model: bundle)
        assert(m.isDownloading("asr4all-test") && m.lastError == nil, "Bundle download starts")
        assert(FileManager.default.fileExists(atPath: staging.path), "Staging directory is created")
        assert(h.tasks.count == 1 && h.tasks[0].resumed, "First bundle file download is started")

        m.handleProgress(taskIdentifier: h.tasks[0].taskIdentifier, totalBytesWritten: 0, totalBytesExpectedToWrite: -1)
        assert(m.downloadProgress["asr4all-test"] == 0.01, "Bundle progress is clamped and ignores unknown lengths")

        m.handleFinishedDownload(taskIdentifier: h.tasks[0].taskIdentifier, response: httpResponse(200), location: h.downloadedFile(downloadsBundleMeta))
        assert(FileManager.default.fileExists(atPath: staging.appendingPathComponent("metadata.json").path), "First bundle file is staged")
        assert(h.tasks.count == 2 && h.tasks[1].resumed, "Second bundle file download is started")
        let expectedProgress = Double(downloadsBundleMeta.count) / Double(downloadsBundleMeta.count + downloadsBundleWeights.count)
        assert(abs((m.downloadProgress["asr4all-test"] ?? 0) - expectedProgress) < 1e-9, "Progress reflects completed files")

        // An earlier failed install left a directory behind: it gets replaced.
        try? FileManager.default.createDirectory(at: h.modelsDir.appendingPathComponent("asr4all-test/stale"), withIntermediateDirectories: true)
        m.handleFinishedDownload(taskIdentifier: h.tasks[1].taskIdentifier, response: httpResponse(200), location: h.downloadedFile(downloadsBundleWeights))
        let installed = h.modelsDir.appendingPathComponent("asr4all-test")
        assert(FileManager.default.fileExists(atPath: installed.appendingPathComponent("sub/asr4all.onnx.data").path), "Bundle is moved into place")
        assert(!FileManager.default.fileExists(atPath: installed.appendingPathComponent("stale").path), "Previous bundle directory is replaced")
        assert(!FileManager.default.fileExists(atPath: staging.path), "Staging directory is gone after install")
        assert(m.isModelDownloaded("asr4all-test") && !m.isDownloading("asr4all-test") && m.downloadProgress["asr4all-test"] == nil, "Bundle is marked downloaded")

        // Cancelling an in-flight bundle removes staging and cancels the task.
        m.startDownload(model: bundle)
        let task = h.tasks.last!
        m.cancelDownload(filename: "asr4all-test")
        assert(task.cancelled && !FileManager.default.fileExists(atPath: staging.path) && !m.isDownloading("asr4all-test"), "Bundle cancel cleans up")
    }

    static func testDownloadsBundleFailures() {
        let h = DownloadsTestHarness(catalog: [])
        defer { h.cleanup() }
        let m = h.manager
        let staging = h.modelsDir.appendingPathComponent(".tmp-asr4all-test")

        m.startDownload(model: downloadsBundleModel(firstURL: "https://evil.example.com/meta.json"))
        assert(m.lastError == ModelDownloadManager.untrustedURLMessage && h.tasks.isEmpty, "Untrusted bundle file URL rejects the whole bundle")

        // Staging directory cannot be created.
        let realModels = h.modelsBox.url
        let blocker = h.root.appendingPathComponent("blocker")
        try? Data([1]).write(to: blocker)
        h.modelsBox.url = blocker.appendingPathComponent("models")
        m.startDownload(model: downloadsBundleModel())
        assert(m.lastError?.hasPrefix("Failed to prepare download folder:") == true && !m.isDownloading("asr4all-test"), "Staging failure is reported")
        h.modelsBox.url = realModels

        // Integrity failure on a bundle file.
        m.startDownload(model: downloadsBundleModel())
        let badLocation = h.downloadedFile(Data("bad".utf8))
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: badLocation)
        assert(m.lastError?.contains("Integrity check failed") == true, "Bundle file integrity failure is reported")
        assert(!FileManager.default.fileExists(atPath: staging.path) && !FileManager.default.fileExists(atPath: badLocation.path), "Integrity failure removes staging and the file")

        // HTTP failure on a bundle file.
        m.startDownload(model: downloadsBundleModel())
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(500), location: h.downloadedFile(downloadsBundleMeta))
        assert(m.lastError?.hasSuffix("HTTP 500") == true && !FileManager.default.fileExists(atPath: staging.path), "Bundle HTTP failure cleans up")

        // Staging move failure: a regular file blocks the target's parent directory.
        m.startDownload(model: downloadsBundleModel(secondPath: "metadata.json/inner.data"))
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: h.downloadedFile(downloadsBundleMeta))
        let weightsLocation = h.downloadedFile(downloadsBundleWeights)
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: weightsLocation)
        assert(m.lastError?.hasPrefix("Failed to stage model file metadata.json/inner.data:") == true, "Staging failure of a bundle file is reported")
        assert(!FileManager.default.fileExists(atPath: weightsLocation.path) && !m.isDownloading("asr4all-test"), "Staging failure discards file and download")

        // Final move fails: the models directory disappears before the last file finishes.
        m.startDownload(model: downloadsBundleModel())
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: h.downloadedFile(downloadsBundleMeta))
        h.modelsBox.url = h.root.appendingPathComponent("gone/models")
        m.handleFinishedDownload(taskIdentifier: h.tasks.last!.taskIdentifier, response: httpResponse(200), location: h.downloadedFile(downloadsBundleWeights))
        assert(m.lastError?.hasPrefix("Failed to save model bundle:") == true, "Bundle install failure is reported")
        assert(!FileManager.default.fileExists(atPath: staging.path) && !m.isDownloading("asr4all-test") && !m.isModelDownloaded("asr4all-test"), "Bundle install failure cleans up")
        h.modelsBox.url = realModels
    }

    // MARK: - Single instance lock

    static func testSingleInstanceLock() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("voiceboy-lock-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let lockPath = dir.appendingPathComponent("instance.lock").path
        let bogusBundle = "org.futo.voiceboy.tests.\(UUID().uuidString)"
        let testNotification = Notification.Name("org.futo.voiceboy.tests.reopen.\(UUID().uuidString)")

        assert(SingleInstanceManager.parsePID("123\n") == 123, "PID with newline parses")
        assert(SingleInstanceManager.parsePID("  42 ") == 42, "PID with spaces parses")
        assert(SingleInstanceManager.parsePID("abc") == nil, "Garbage PID is rejected")
        assert(SingleInstanceManager.runningApplication(pid: nil) == nil, "No PID means no running app")
        assert(SingleInstanceManager.runningApplication(pid: pid_t(Int32.max)) == nil, "Non-existent PID has no running app")
        assert(SingleInstanceManager.otherRunningInstance(bundleID: bogusBundle, currentPID: getpid()) == nil, "Unknown bundle ID has no other instance")

        assert(SingleInstanceManager.attemptLock(at: dir.appendingPathComponent("missing/dir/lock").path, currentPID: getpid()) == .unavailable, "Unopenable lock file is reported as unavailable")
        let unavailableManager = SingleInstanceManager(notificationName: testNotification)
        assert(unavailableManager.acquireSingleInstanceLock(lockFilePath: dir.appendingPathComponent("missing/dir/lock").path, bundleID: bogusBundle), "Launch proceeds when the lock file cannot be opened")

        let first = SingleInstanceManager(notificationName: testNotification)
        assert(first.acquireSingleInstanceLock(lockFilePath: lockPath, bundleID: bogusBundle), "First instance acquires the lock")
        assert((try? String(contentsOfFile: lockPath, encoding: .utf8)) == "\(getpid())\n", "Lock file holds the owner PID")

        // Point the lock file at a PID that is not running, so nothing gets activated.
        if let handle = FileHandle(forWritingAtPath: lockPath) {
            handle.truncateFile(atOffset: 0)
            handle.write(Data("\(Int32.max)\n".utf8))
            handle.closeFile()
        }
        assert(SingleInstanceManager.attemptLock(at: lockPath, currentPID: getpid()) == .heldBy(pid: pid_t(Int32.max)), "Held lock reports the holder PID")
        let second = SingleInstanceManager(notificationName: testNotification)
        assert(!second.acquireSingleInstanceLock(lockFilePath: lockPath, bundleID: bogusBundle), "Second instance is refused while the lock is held")

        if let handle = FileHandle(forWritingAtPath: lockPath) {
            handle.truncateFile(atOffset: 0)
            handle.closeFile()
        }
        assert(SingleInstanceManager.attemptLock(at: lockPath, currentPID: getpid()) == .heldBy(pid: nil), "Held lock with empty file has unknown holder")

        // A lock taken by our own descriptor can be re-taken after it is closed.
        let otherPath = dir.appendingPathComponent("other.lock").path
        if case .acquired(let fd) = SingleInstanceManager.attemptLock(at: otherPath, currentPID: 77) {
            assert((try? String(contentsOfFile: otherPath, encoding: .utf8)) == "77\n", "Acquired lock writes the PID")
            close(fd)
            let retaken = SingleInstanceManager.attemptLock(at: otherPath, currentPID: 78)
            if case .acquired(let fd2) = retaken { close(fd2) }
            assert(retaken != .unavailable && retaken != .heldBy(pid: 77), "Released lock can be re-acquired")
        } else {
            assert(false, "Fresh lock file is acquired")
        }
    }

    // MARK: - AppDelegate decisions

    static func testAppDelegateDecisions() {
        assert(AppDelegate.activationPolicy(showDockIcon: true) == .regular, "Dock icon on means regular policy")
        assert(AppDelegate.activationPolicy(showDockIcon: false) == .accessory, "Dock icon off means accessory policy")
        _ = AppDelegate.loadAppIcon()

        assert(AppDelegate.isQuitShortcut(modifiers: [.command], characters: "q"), "Cmd+Q is the quit shortcut")
        assert(AppDelegate.isQuitShortcut(modifiers: [.command], characters: "Q"), "Cmd+Q matches case-insensitively")
        assert(AppDelegate.isQuitShortcut(modifiers: [.command, .capsLock], characters: "q"), "Caps Lock does not matter")
        assert(!AppDelegate.isQuitShortcut(modifiers: [.command, .shift], characters: "q"), "Cmd+Shift+Q is not the quit shortcut")
        assert(!AppDelegate.isQuitShortcut(modifiers: [.command, .option], characters: "q"), "Cmd+Option+Q is not the quit shortcut")
        assert(!AppDelegate.isQuitShortcut(modifiers: [], characters: "q"), "Plain Q is not the quit shortcut")
        assert(!AppDelegate.isQuitShortcut(modifiers: [.command], characters: "w"), "Cmd+W is not the quit shortcut")
        assert(!AppDelegate.isQuitShortcut(modifiers: [.command], characters: nil), "Event without characters is not the quit shortcut")

        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        assert(!AppDelegate.isWithinQuitWindow(lastAttempt: nil, now: t0, threshold: 2), "No previous attempt means not within window")
        assert(AppDelegate.isWithinQuitWindow(lastAttempt: t0, now: t0.addingTimeInterval(1), threshold: 2), "Second press after 1s quits")
        assert(AppDelegate.isWithinQuitWindow(lastAttempt: t0, now: t0.addingTimeInterval(2), threshold: 2), "Second press exactly at threshold quits")
        assert(!AppDelegate.isWithinQuitWindow(lastAttempt: t0, now: t0.addingTimeInterval(2.5), threshold: 2), "Second press after threshold does not quit")
        assert(!AppDelegate.hasQuitAttemptExpired(lastAttempt: nil, now: t0, threshold: 2), "Nothing to expire without an attempt")
        assert(!AppDelegate.hasQuitAttemptExpired(lastAttempt: t0, now: t0.addingTimeInterval(1), threshold: 2), "Fresh attempt has not expired")
        assert(AppDelegate.hasQuitAttemptExpired(lastAttempt: t0, now: t0.addingTimeInterval(2), threshold: 2), "Attempt expires at the threshold")

        assert(AppDelegate.shouldHideOnEscape(windowVisible: true, dictating: false, recordingShortcut: false), "Escape hides the visible window")
        assert(!AppDelegate.shouldHideOnEscape(windowVisible: false, dictating: false, recordingShortcut: false), "Escape ignores a hidden window")
        assert(!AppDelegate.shouldHideOnEscape(windowVisible: true, dictating: true, recordingShortcut: false), "Escape during dictation cancels instead of hiding")
        assert(!AppDelegate.shouldHideOnEscape(windowVisible: true, dictating: false, recordingShortcut: true), "Escape while recording a shortcut cancels instead of hiding")

        // A delegate that never launched: no window is shown, NSApp is never terminated.
        let delegate = AppDelegate()
        delegate.showMainWindow()
        let plainKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
        if let plainKey = plainKey {
            assert(delegate.handleKeyDown(plainKey) === plainKey, "Non-quit keys pass through")
        }
        let cmdQ = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)
        if let cmdQ = cmdQ {
            assert(delegate.handleKeyDown(cmdQ) == nil, "First Cmd+Q is consumed without quitting")
            assert(AppState.shared.showQuitToast, "First Cmd+Q shows the quit toast")
            delegate.expireQuitAttemptIfStale(now: Date())
            assert(AppState.shared.showQuitToast, "Toast stays while the double-press window is open")
            delegate.expireQuitAttemptIfStale(now: Date().addingTimeInterval(5))
            assert(!AppState.shared.showQuitToast, "Toast hides once the window has passed")
        }
        // Escape hides only the delegate's own visible window, and only for Escape.
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        win.isReleasedWhenClosed = false
        assert(!AppDelegate.isRecordingShortcut(in: win), "A plain window is not recording a shortcut")
        assert(!delegate.hideMainWindow(onEscape: true, from: win), "No main window: Escape does nothing")
        delegate.window = win
        assert(!delegate.hideMainWindow(onEscape: false, from: win), "Other keys never hide the window")
        assert(!delegate.hideMainWindow(onEscape: true, from: nil), "Escape from another window is ignored")
        assert(!delegate.hideMainWindow(onEscape: true, from: win), "Escape ignores a hidden main window")
        win.orderFront(nil)
        assert(delegate.hideMainWindow(onEscape: true, from: win), "Escape hides the visible main window")
        assert(!win.isVisible, "The main window was ordered out")
        delegate.window = nil

        assert(!delegate.handleQuitRequest(), "First quit request asks for confirmation")
        assert(delegate.handleQuitRequest(), "Second quit request within the window confirms")
        assert(!AppState.shared.showQuitToast, "Confirmed quit hides the toast")
    }
}
