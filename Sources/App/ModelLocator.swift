import Foundation

/// Finds installed models in the XDG models directory and picks a fallback when the requested one is missing.
public enum ModelLocator {
    /// XDG-compliant base models directory: ${XDG_DATA_HOME:-$HOME/.local/share}/voiceboy/models
    public static var xdgModelsDirectory: URL {
        let env = ProcessInfo.processInfo.environment
        let baseURL: URL
        if let xdgData = env["XDG_DATA_HOME"], !xdgData.trimmingCharacters(in: .whitespaces).isEmpty {
            baseURL = URL(fileURLWithPath: xdgData)
        } else {
            baseURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local")
                .appendingPathComponent("share")
        }
        let dir = baseURL.appendingPathComponent("voiceboy").appendingPathComponent("models")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// True if `path` exists and is not a directory.
    static func isRegularFile(atPath path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && !isDir.boolValue
    }

    /// True if `path` is a usable model of unknown name: a regular file or an ASR4ALL bundle directory.
    static func isUsableModelPath(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue || ModelCatalog.isAsr4allBundle(at: path)
    }

    /// Path traversal sanitization: rejects names containing relative dots or relative sub-paths.
    static func isPathTraversal(_ name: String) -> Bool {
        return name.contains("..") || (name.contains("/") && !name.hasPrefix("/"))
    }

    /// A last path component that can safely be looked up in the model directories.
    static func isLookupableName(_ safeName: String) -> Bool {
        return !safeName.isEmpty && safeName != "." && safeName != ".."
    }

    /// True for a language code that asks for a non-English model ("en", "auto", empty or nil do not).
    static func isNonEnglishLanguage(_ language: String?) -> Bool {
        guard let lang = language?.lowercased() else { return false }
        return !lang.isEmpty && lang != "en" && lang != "auto"
    }

    static let nonEnglishFallbackOrder = [
        "voice-input-multilingual-74.bin",
        "voice-input-multilingual-244.bin",
        "asr4all-s",
        "asr4all-m",
        "asr4all-l"
    ]

    static let englishFallbackOrder = [
        "asr4all-s",
        "asr4all-m",
        "asr4all-l",
        "asr4all-s-plus",
        "asr4all-m-plus",
        "asr4all-l-plus",
        "voice-input-multilingual-74.bin",
        "voice-input-multilingual-244.bin"
    ]

    /// Order in which installed models are tried when the requested one is not on disk.
    static func fallbackModelOrder(language: String?) -> [String] {
        return isNonEnglishLanguage(language) ? nonEnglishFallbackOrder : englishFallbackOrder
    }

    /// Returns the first non-nil `transform` result, in order, without evaluating later items.
    static func firstNonNil(_ items: [String], _ transform: (String) -> String?) -> String? {
        for item in items {
            if let value = transform(item) {
                return value
            }
        }
        return nil
    }

    /// Resolves the absolute path for a model file name or returns a standard fallback.
    public static func resolveModelPath(named name: String = "asr4all-s", language: String? = nil) -> String? {
        guard !isPathTraversal(name) else { return nil }
        // 1. Direct path or exact name lookup; 2. installed fallbacks; 3. anything usable in the XDG directory.
        return resolveExactModel(named: name)
            ?? firstNonNil(fallbackModelOrder(language: language)) { findModelOnDisk(named: $0) }
            ?? firstModelInDirectory(xdgModelsDirectory)
    }

    /// Step 1 of `resolveModelPath`: an absolute path to a usable model, or the model's own name on disk.
    static func resolveExactModel(named name: String) -> String? {
        if name.hasPrefix("/") && isUsableModelPath(name) {
            return name
        }
        let safeName = URL(fileURLWithPath: name).lastPathComponent
        guard isLookupableName(safeName) else { return nil }
        return findModelOnDisk(named: safeName)
    }

    /// Step 3 of `resolveModelPath`: the first (sorted, non-hidden) `.bin` model or ASR4ALL bundle in `dir`.
    static func firstModelInDirectory(_ dir: URL) -> String? {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        let visible = contents.sorted().filter { !$0.hasPrefix(".") }
        return firstNonNil(visible) { directoryModelCandidate(in: dir, file: $0) }
    }

    /// The full path of `file` in `dir` if it is an existing `.bin` model or an ASR4ALL bundle.
    static func directoryModelCandidate(in dir: URL, file: String) -> String? {
        let fullPath = dir.appendingPathComponent(file).path
        let isBinModel = file.hasSuffix(".bin") && FileManager.default.fileExists(atPath: fullPath)
        return (isBinModel || ModelCatalog.isAsr4allBundle(at: fullPath)) ? fullPath : nil
    }

    /// Locations searched for a model named `safeName`, in priority order.
    static func modelSearchCandidates(for safeName: String) -> [String] {
        let candidateList: [String?] = [
            // 1. XDG Models Directory (~/.local/share/voiceboy/models)
            xdgModelsDirectory.appendingPathComponent(safeName).path,
            // 2. Bundle Resources
            Bundle.main.path(forResource: (safeName as NSString).deletingPathExtension, ofType: (safeName as NSString).pathExtension),
            Bundle.main.resourceURL?.appendingPathComponent(safeName).path,
            Bundle.main.resourceURL?.appendingPathComponent("models/\(safeName)").path,
            // 3. Fallback for CLI development in repo
            URL(fileURLWithPath: "models/\(safeName)").path,
            URL(fileURLWithPath: safeName).path,
            // 4. Relative to binary
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("models/\(safeName)").path,
            Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("../Resources/models/\(safeName)").path
        ]
        return candidateList.compactMap { $0 }
    }

    /// A known model must be completely installed; an unknown name only has to be a usable file or bundle.
    static func isCandidateInstalled(_ path: String, known: ModelInfo?) -> Bool {
        guard let known = known else { return isUsableModelPath(path) }
        return ModelCatalog.isModelInstalled(known, at: path)
    }

    public static func findModelOnDisk(named safeName: String) -> String? {
        let known = ModelCatalog.knownModels.first(where: { $0.filename == safeName })
        return firstNonNil(modelSearchCandidates(for: safeName)) { isCandidateInstalled($0, known: known) ? $0 : nil }
    }
}
