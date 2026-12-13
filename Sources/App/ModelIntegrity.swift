import Foundation
import CryptoKit

/// Size and SHA-256 verification of downloaded model files, memoised per file identity.
public enum ModelIntegrity {
    // MARK: - Integrity Verification (Shared SHA-256 & Size Check)
    public static func computeSHA256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty {
                return false
            }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyFileIntegrity(at url: URL, expectedSize: Int64, expectedSHA256: String) -> (isValid: Bool, error: String?) {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let fileSize = attrs[.size] as? Int64 else {
                return (false, "Could not determine file size for \(url.lastPathComponent)")
            }
            if fileSize != expectedSize {
                return (false, "Integrity check failed for \(url.lastPathComponent): file size mismatch (expected \(expectedSize) bytes, got \(fileSize) bytes)")
            }
            let computedSHA = try computeSHA256(of: url)
            if computedSHA.lowercased() != expectedSHA256.lowercased() {
                return (false, "Integrity check failed for \(url.lastPathComponent): SHA-256 checksum mismatch (expected \(expectedSHA256), got \(computedSHA))")
            }
            return (true, nil)
        } catch {
            return (false, "Integrity check failed for \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Identity of a file on disk; any write, replace, or rename-over changes at least one field.
    private struct FileIdentity: Hashable {
        let dev: Int32
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let expectedSHA256: String
    }

    private static let verifiedFilesLock = NSLock()

    private static var verifiedFiles: [String: FileIdentity] = [:]

    private static func _fileIdentity(of url: URL, expectedSHA256: String) -> FileIdentity? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        return FileIdentity(
            dev: st.st_dev,
            ino: st.st_ino,
            size: st.st_size,
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            expectedSHA256: expectedSHA256.lowercased()
        )
    }

    /// Verifies a model file, skipping the full SHA-256 when this exact file (same inode, size, mtime, ctime)
    /// already passed in this process. Only successes are cached.
    static func _verifyFileIntegrityMemoized(at url: URL, expectedSize: Int64, expectedSHA256: String) -> (isValid: Bool, error: String?) {
        let key = url.standardizedFileURL.path
        let before = _fileIdentity(of: url, expectedSHA256: expectedSHA256)
        if _isVerifiedInCache(key: key, identity: before) {
            return (true, nil)
        }
        let result = verifyFileIntegrity(at: url, expectedSize: expectedSize, expectedSHA256: expectedSHA256)
        _recordVerification(key: key, isValid: result.isValid, before: before, url: url, expectedSHA256: expectedSHA256)
        return result
    }

    /// True when this exact file identity already passed verification in this process.
    private static func _isVerifiedInCache(key: String, identity: FileIdentity?) -> Bool {
        guard let identity = identity else { return false }
        verifiedFilesLock.lock()
        let cached = verifiedFiles[key]
        verifiedFilesLock.unlock()
        return cached == identity
    }

    /// Caches a success only if the file did not change during hashing; anything else evicts the entry.
    private static func _recordVerification(key: String, isValid: Bool, before: FileIdentity?, url: URL, expectedSHA256: String) {
        verifiedFilesLock.lock()
        if isValid, let before = before, _fileIdentity(of: url, expectedSHA256: expectedSHA256) == before {
            verifiedFiles[key] = before
        } else {
            verifiedFiles.removeValue(forKey: key)
        }
        verifiedFilesLock.unlock()
    }

    public static func verifyKnownModelIntegrityIfMatched(at path: String) -> (isValid: Bool, error: String?) {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard let model = ModelCatalog.knownModels.first(where: { $0.filename == name }) else {
            return (true, nil)
        }
        switch model.engine {
        case .whisper:
            return _verifyFileIntegrityMemoized(at: URL(fileURLWithPath: path), expectedSize: model.expectedSizeBytes, expectedSHA256: model.sha256)
        case .asr4all:
            return _verifyBundleIntegrity(of: model, at: path)
        }
    }

    /// Verifies every file of an ASR4ALL bundle, returning the first failure.
    private static func _verifyBundleIntegrity(of model: ModelInfo, at path: String) -> (isValid: Bool, error: String?) {
        let baseURL = URL(fileURLWithPath: path, isDirectory: true)
        for file in model.bundleFiles {
            let fileURL = baseURL.appendingPathComponent(file.relativePath)
            let check = _verifyFileIntegrityMemoized(at: fileURL, expectedSize: file.expectedSizeBytes, expectedSHA256: file.sha256)
            if !check.isValid {
                return check
            }
        }
        return (true, nil)
    }
}
