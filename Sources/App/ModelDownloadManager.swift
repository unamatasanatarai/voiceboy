import Cocoa
import SwiftUI
import Combine

/// The subset of `URLSessionDownloadTask` the download manager uses (lets tests drive it without network).
protocol ModelDownloadTaskHandle: AnyObject {
    var taskIdentifier: Int { get }
    func resume()
    func cancel()
}

extension URLSessionDownloadTask: ModelDownloadTaskHandle {}

public class ModelDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    public static let shared = ModelDownloadManager()

    @Published public var downloadProgress: [String: Double] = [:]
    @Published public var activeDownloads: Set<String> = []
    @Published public var downloadedModels: Set<String> = []
    @Published public var lastError: String? = nil

    private struct BundleDownloadState {
        let model: AudioTranscriber.ModelInfo
        let stagingDir: URL
        var nextFileIndex: Int
        let totalExpectedBytes: Int64
        var completedBytes: Int64
        var activeTask: ModelDownloadTaskHandle?
    }

    static let untrustedURLMessage = "Download rejected: URL must use HTTPS and point to a trusted model repository."

    private var activeTasks: [String: ModelDownloadTaskHandle] = [:]
    private var activeBundleDownloads: [String: BundleDownloadState] = [:]
    private var taskToFilename: [Int: String] = [:]
    private var cancelledTaskIdentifiers: Set<Int> = []
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    /// Where models are installed (injectable so tests never touch the user's models directory).
    let modelsDirectoryProvider: () -> URL
    /// Catalog used to look up integrity metadata of single-file models.
    var modelCatalog: [AudioTranscriber.ModelInfo] = AudioTranscriber.knownModels
    /// Creates (but does not start) a download task for a URL.
    lazy var taskFactory: (URL) -> ModelDownloadTaskHandle = { [unowned self] url in
        self.session.downloadTask(with: url)
    }
    /// Schedules UI-state updates on the main queue.
    var dispatchMain: (@escaping () -> Void) -> Void = { work in
        DispatchQueue.main.async(execute: work)
    }

    public override convenience init() {
        self.init(modelsDirectoryProvider: { AudioTranscriber.xdgModelsDirectory })
    }

    init(modelsDirectoryProvider: @escaping () -> URL, modelCatalog: [AudioTranscriber.ModelInfo] = AudioTranscriber.knownModels) {
        self.modelsDirectoryProvider = modelsDirectoryProvider
        self.modelCatalog = modelCatalog
        super.init()
        refreshDownloadedModels()
    }

    var modelsDirectory: URL {
        return modelsDirectoryProvider()
    }

    /// Reveals the models download directory in Finder, creating it first if needed.
    public func openModelsDirectory() {
        let dir = modelsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    public func refreshDownloadedModels() {
        self.downloadedModels = Self.installedModelFilenames(in: modelsDirectory, models: modelCatalog)
    }

    static func installedModelFilenames(in dir: URL, models: [AudioTranscriber.ModelInfo]) -> Set<String> {
        var found = Set<String>()
        for model in models where AudioTranscriber.isModelInstalled(model, at: dir.appendingPathComponent(model.filename).path) {
            found.insert(model.filename)
        }
        return found
    }

    public func isModelDownloaded(_ filename: String) -> Bool {
        return downloadedModels.contains(filename)
    }

    public func isDownloading(_ filename: String) -> Bool {
        return activeDownloads.contains(filename)
    }

    // Issue 21: Allowed trusted model download hostnames and HTTPS validation
    public static let allowedDownloadHosts: Set<String> = [
        "keyboard.futo.org",
        "futo.org",
        "huggingface.co"
    ]

    // CDN hostnames used by trusted model repositories on 302 redirects (e.g. HuggingFace LFS/Xet CAS).
    public static let allowedRedirectHosts: Set<String> = [
        "keyboard.futo.org",
        "futo.org",
        "huggingface.co",
        "hf.co",
        "xethub.hf.co"
    ]

    private static func _matchesHTTPSHost(_ url: URL, allowedHosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        return allowedHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    }

    public static func isURLAllowedForDownload(_ url: URL) -> Bool {
        return _matchesHTTPSHost(url, allowedHosts: allowedDownloadHosts)
    }

    public static func isRedirectURLAllowed(_ url: URL) -> Bool {
        return _matchesHTTPSHost(url, allowedHosts: allowedRedirectHosts)
    }

    static func usesBundleDownload(_ model: AudioTranscriber.ModelInfo) -> Bool {
        return model.engine == .asr4all && !model.bundleFiles.isEmpty
    }

    /// True when every bundle file URL parses and passes the HTTPS host allow-list.
    static func allBundleURLsAllowed(_ model: AudioTranscriber.ModelInfo) -> Bool {
        for file in model.bundleFiles {
            guard let url = URL(string: file.downloadURL), isURLAllowedForDownload(url) else { return false }
        }
        return true
    }

    // MARK: - Starting downloads

    public func startDownload(model: AudioTranscriber.ModelInfo) {
        guard !activeDownloads.contains(model.filename) else { return }

        if Self.usesBundleDownload(model) {
            startBundleDownload(model: model)
            return
        }

        guard let url = _allowedSingleDownloadURL(model.downloadURL) else { return }

        _beginTracking(model.filename)
        let task = taskFactory(url)
        activeTasks[model.filename] = task
        taskToFilename[task.taskIdentifier] = model.filename
        task.resume()
    }

    /// Unparseable URL: silently ignored. Parsed but untrusted URL: rejected with an error.
    private func _allowedSingleDownloadURL(_ string: String) -> URL? {
        guard let url = URL(string: string) else { return nil }
        guard Self.isURLAllowedForDownload(url) else {
            self.lastError = Self.untrustedURLMessage
            return nil
        }
        return url
    }

    private func _beginTracking(_ filename: String) {
        lastError = nil
        activeDownloads.insert(filename)
        downloadProgress[filename] = 0.01
    }

    private func startBundleDownload(model: AudioTranscriber.ModelInfo) {
        guard Self.allBundleURLsAllowed(model) else {
            self.lastError = Self.untrustedURLMessage
            return
        }
        guard let stagingDir = _prepareStagingDirectory(for: model.filename) else { return }

        _beginTracking(model.filename)
        activeBundleDownloads[model.filename] = BundleDownloadState(
            model: model,
            stagingDir: stagingDir,
            nextFileIndex: 0,
            totalExpectedBytes: max(1, model.expectedSizeBytes),
            completedBytes: 0,
            activeTask: nil
        )
        startNextBundleFileDownload(for: model.filename)
    }

    private func _prepareStagingDirectory(for filename: String) -> URL? {
        do {
            return try Self.prepareStagingDirectory(modelsDir: modelsDirectory, filename: filename)
        } catch {
            self.lastError = "Failed to prepare download folder: \(error.localizedDescription)"
            return nil
        }
    }

    /// Creates `modelsDir` and a fresh, empty `.tmp-<filename>` staging directory inside it.
    static func prepareStagingDirectory(modelsDir: URL, filename: String) throws -> URL {
        let stagingDir = modelsDir.appendingPathComponent(".tmp-\(filename)", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try removeItemIfExists(at: stagingDir)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        return stagingDir
    }

    static func removeItemIfExists(at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Moves `source` to `destination`, replacing whatever was there.
    static func replaceItem(at destination: URL, with source: URL) throws {
        try removeItemIfExists(at: destination)
        try FileManager.default.moveItem(at: source, to: destination)
    }

    /// Moves a verified bundle file into place inside the staging directory.
    static func stageBundleFile(from location: URL, to targetFile: URL) throws {
        try FileManager.default.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try replaceItem(at: targetFile, with: location)
    }

    /// Moves a verified single-file model into `modelsDir/filename`.
    static func installFile(from location: URL, modelsDir: URL, filename: String) throws {
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        try replaceItem(at: modelsDir.appendingPathComponent(filename), with: location)
    }

    private func startNextBundleFileDownload(for filename: String) {
        guard var state = activeBundleDownloads[filename] else { return }

        if state.nextFileIndex >= state.model.bundleFiles.count {
            _finalizeBundle(filename: filename, stagingDir: state.stagingDir)
            return
        }

        let fileSpec = state.model.bundleFiles[state.nextFileIndex]
        guard let url = URL(string: fileSpec.downloadURL) else {
            _cleanupDownloadState(filename: filename, errorMessage: "Invalid download URL for \(fileSpec.relativePath)")
            return
        }

        let task = taskFactory(url)
        state.activeTask = task
        activeBundleDownloads[filename] = state
        taskToFilename[task.taskIdentifier] = filename
        task.resume()
    }

    private func _finalizeBundle(filename: String, stagingDir: URL) {
        let destinationURL = modelsDirectory.appendingPathComponent(filename, isDirectory: true)
        do {
            try Self.replaceItem(at: destinationURL, with: stagingDir)
            dispatchMain {
                self._completeInstall(filename: filename, taskIdentifier: nil)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            dispatchMain {
                self._cleanupDownloadState(filename: filename, errorMessage: "Failed to save model bundle: \(error.localizedDescription)")
            }
        }
    }

    private func _completeInstall(filename: String, taskIdentifier: Int?) {
        _cleanupDownloadState(filename: filename, taskIdentifier: taskIdentifier)
        downloadedModels.insert(filename)
        _selectIfCurrentModelMissing(filename)
    }

    /// If the currently selected model is not downloaded, activate the freshly installed one.
    private func _selectIfCurrentModelMissing(_ filename: String) {
        if !isModelDownloaded(AppState.shared.selectedModel) {
            AppState.shared.selectedModel = filename
        }
    }

    // MARK: - Cancellation and cleanup

    public func cancelDownload(filename: String) {
        _cancelTask(activeTasks.removeValue(forKey: filename))
        if let bundleState = activeBundleDownloads.removeValue(forKey: filename) {
            _cancelTask(bundleState.activeTask)
            try? FileManager.default.removeItem(at: bundleState.stagingDir)
        }
        activeDownloads.remove(filename)
        downloadProgress.removeValue(forKey: filename)
    }

    private func _cancelTask(_ task: ModelDownloadTaskHandle?) {
        guard let task = task else { return }
        cancelledTaskIdentifiers.insert(task.taskIdentifier)
        taskToFilename.removeValue(forKey: task.taskIdentifier)
        task.cancel()
    }

    private func _cleanupDownloadState(filename: String, taskIdentifier: Int? = nil, errorMessage: String? = nil) {
        if let bundleState = activeBundleDownloads.removeValue(forKey: filename) {
            try? FileManager.default.removeItem(at: bundleState.stagingDir)
        }
        if let tid = taskIdentifier {
            taskToFilename.removeValue(forKey: tid)
        }
        activeTasks.removeValue(forKey: filename)
        activeDownloads.remove(filename)
        downloadProgress.removeValue(forKey: filename)
        if let errorMessage = errorMessage {
            self.lastError = errorMessage
        }
    }

    // MARK: - URLSessionDownloadDelegate
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(handleRedirect(taskIdentifier: task.taskIdentifier, request: request))
    }

    /// Returns the request to follow, or nil (and aborts the download) for an untrusted redirect target.
    func handleRedirect(taskIdentifier: Int, request: URLRequest) -> URLRequest? {
        if let nextURL = request.url, Self.isRedirectURLAllowed(nextURL) {
            return request
        }
        _rejectRedirect(taskIdentifier: taskIdentifier, blockedURL: request.url?.absoluteString ?? "(nil)")
        return nil
    }

    private func _rejectRedirect(taskIdentifier: Int, blockedURL: String) {
        guard let filename = taskToFilename[taskIdentifier] else { return }
        _cleanupDownloadState(
            filename: filename,
            taskIdentifier: taskIdentifier,
            errorMessage: "Download rejected: untrusted redirect target (\(blockedURL))"
        )
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        handleProgress(taskIdentifier: downloadTask.taskIdentifier, totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    func handleProgress(taskIdentifier: Int, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let filename = taskToFilename[taskIdentifier],
              let progress = _progress(for: filename, totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite) else { return }
        dispatchMain {
            self.downloadProgress[filename] = progress
        }
    }

    private func _progress(for filename: String, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) -> Double? {
        if let bundleState = activeBundleDownloads[filename] {
            return Self.bundleProgress(completedBytes: bundleState.completedBytes, totalBytesWritten: totalBytesWritten, totalExpectedBytes: bundleState.totalExpectedBytes)
        }
        return Self.singleFileProgress(totalBytesWritten: totalBytesWritten, totalBytesExpectedToWrite: totalBytesExpectedToWrite)
    }

    static func bundleProgress(completedBytes: Int64, totalBytesWritten: Int64, totalExpectedBytes: Int64) -> Double {
        return min(0.99, max(0.01, Double(completedBytes + totalBytesWritten) / Double(totalExpectedBytes)))
    }

    /// nil when the server did not announce a length (no progress update in that case).
    static func singleFileProgress(totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) -> Double? {
        return totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : nil
    }

    // MARK: - Integrity Verification (Shared via AudioTranscriber)
    public static func computeSHA256(of url: URL) throws -> String {
        return try AudioTranscriber.computeSHA256(of: url)
    }

    public static func verifyFileIntegrity(at url: URL, expectedSize: Int64, expectedSHA256: String) -> (isValid: Bool, error: String?) {
        return AudioTranscriber.verifyFileIntegrity(at: url, expectedSize: expectedSize, expectedSHA256: expectedSHA256)
    }

    /// nil when the file passes size + SHA-256 verification, otherwise the error message to report.
    static func integrityError(at location: URL, expectedSize: Int64, expectedSHA256: String, fallback: String) -> String? {
        let verification = verifyFileIntegrity(at: location, expectedSize: expectedSize, expectedSHA256: expectedSHA256)
        guard !verification.isValid else { return nil }
        return verification.error ?? fallback
    }

    /// The HTTP status code when the response is an HTTP response outside 200...299, else nil.
    static func failedHTTPStatus(_ response: URLResponse?) -> Int? {
        guard let httpResp = response as? HTTPURLResponse, !(200...299).contains(httpResp.statusCode) else { return nil }
        return httpResp.statusCode
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        handleFinishedDownload(taskIdentifier: downloadTask.taskIdentifier, response: downloadTask.response, location: location)
    }

    func handleFinishedDownload(taskIdentifier: Int, response: URLResponse?, location: URL) {
        guard let filename = taskToFilename[taskIdentifier] else { return }

        if let status = Self.failedHTTPStatus(response) {
            try? FileManager.default.removeItem(at: location)
            dispatchMain {
                self._cleanupDownloadState(
                    filename: filename,
                    taskIdentifier: taskIdentifier,
                    errorMessage: "Download failed for \(filename): server returned HTTP \(status)"
                )
            }
            return
        }

        if let bundleState = activeBundleDownloads[filename] {
            _handleBundleFileFinished(bundleState, filename: filename, taskIdentifier: taskIdentifier, location: location)
            return
        }
        _handleSingleFileFinished(filename: filename, taskIdentifier: taskIdentifier, location: location)
    }

    private func _failIntegrity(filename: String, taskIdentifier: Int?, location: URL, message: String) {
        try? FileManager.default.removeItem(at: location)
        print("❌ [ModelDownloadManager] \(message)")
        dispatchMain {
            self._cleanupDownloadState(filename: filename, taskIdentifier: taskIdentifier, errorMessage: message)
        }
    }

    private func _handleBundleFileFinished(_ bundleState: BundleDownloadState, filename: String, taskIdentifier: Int, location: URL) {
        taskToFilename.removeValue(forKey: taskIdentifier)
        let fileSpec = bundleState.model.bundleFiles[bundleState.nextFileIndex]
        if let errorMsg = Self.integrityError(
            at: location,
            expectedSize: fileSpec.expectedSizeBytes,
            expectedSHA256: fileSpec.sha256,
            fallback: "Downloaded model file \(fileSpec.relativePath) failed integrity check"
        ) {
            _failIntegrity(filename: filename, taskIdentifier: nil, location: location, message: errorMsg)
            return
        }

        do {
            try Self.stageBundleFile(from: location, to: bundleState.stagingDir.appendingPathComponent(fileSpec.relativePath))
            _advanceBundle(bundleState, filename: filename, completedFileBytes: fileSpec.expectedSizeBytes)
        } catch {
            try? FileManager.default.removeItem(at: location)
            dispatchMain {
                self._cleanupDownloadState(
                    filename: filename,
                    errorMessage: "Failed to stage model file \(fileSpec.relativePath): \(error.localizedDescription)"
                )
            }
        }
    }

    private func _advanceBundle(_ state: BundleDownloadState, filename: String, completedFileBytes: Int64) {
        var bundleState = state
        bundleState.completedBytes += completedFileBytes
        bundleState.nextFileIndex += 1
        bundleState.activeTask = nil
        activeBundleDownloads[filename] = bundleState
        downloadProgress[filename] = min(0.99, Double(bundleState.completedBytes) / Double(bundleState.totalExpectedBytes))
        startNextBundleFileDownload(for: filename)
    }

    private func _handleSingleFileFinished(filename: String, taskIdentifier: Int, location: URL) {
        // Issue 11: Validate file size and SHA-256 before moving to models directory
        if let modelInfo = modelCatalog.first(where: { $0.filename == filename }),
           let errorMsg = Self.integrityError(
               at: location,
               expectedSize: modelInfo.expectedSizeBytes,
               expectedSHA256: modelInfo.sha256,
               fallback: "Downloaded model failed integrity check"
           ) {
            _failIntegrity(filename: filename, taskIdentifier: taskIdentifier, location: location, message: errorMsg)
            return
        }

        do {
            try Self.installFile(from: location, modelsDir: modelsDirectory, filename: filename)
            dispatchMain {
                self._completeInstall(filename: filename, taskIdentifier: taskIdentifier)
            }
        } catch {
            dispatchMain {
                self._cleanupDownloadState(
                    filename: filename,
                    taskIdentifier: taskIdentifier,
                    errorMessage: "Failed to save model: \(error.localizedDescription)"
                )
            }
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handleCompletion(taskIdentifier: task.taskIdentifier, error: error)
    }

    func handleCompletion(taskIdentifier: Int, error: Error?) {
        let wasUserCancelled = cancelledTaskIdentifiers.remove(taskIdentifier) != nil
        guard let filename = taskToFilename[taskIdentifier] else { return }
        guard let error = error else {
            taskToFilename.removeValue(forKey: taskIdentifier)
            return
        }
        let msg = Self.completionErrorMessage(error, wasUserCancelled: wasUserCancelled)
        dispatchMain {
            self._cleanupDownloadState(filename: filename, taskIdentifier: taskIdentifier, errorMessage: msg)
        }
    }

    /// User-cancelled downloads end silently; anything else reports the transport error.
    static func completionErrorMessage(_ error: Error, wasUserCancelled: Bool) -> String? {
        return wasUserCancelled ? nil : "Download failed: \(error.localizedDescription)"
    }
}
