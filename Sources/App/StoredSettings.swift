import Foundation

/// Restores saved settings at launch, falling back to defaults for anything missing or no longer valid.
enum StoredSettings {
    static func storedBool(_ key: String, default fallback: Bool, in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) != nil ? defaults.bool(forKey: key) : fallback
    }

    static func initialLanguage(stored: String?) -> String {
        AppState.supportedLanguages.contains(where: { $0.code == stored }) ? stored! : AppState.supportedLanguages[0].code
    }

    static let recordingsFolderName = "VoiceBoy-Recordings"
    /// The misspelled folder name used up to v1.1.2; kept while it holds someone's recordings.
    static let legacyRecordingsFolderName = "VaultBoy-Recordings"

    static func defaultRecordingsDirectory() -> URL {
        let musicURL = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Music")
        return defaultRecordingsDirectory(in: musicURL)
    }

    /// `VoiceBoy-Recordings` in `musicURL`, unless only the old `VaultBoy-Recordings` folder exists there.
    static func defaultRecordingsDirectory(in musicURL: URL) -> URL {
        let current = musicURL.appendingPathComponent(recordingsFolderName)
        let legacy = musicURL.appendingPathComponent(legacyRecordingsFolderName)
        let fm = FileManager.default
        let keepLegacy = !fm.fileExists(atPath: current.path) && fm.fileExists(atPath: legacy.path)
        return keepLegacy ? legacy : current
    }

    static func initialRecordingsDirectory(saved: String?, fallback: URL) -> URL {
        saved.map { URL(fileURLWithPath: $0) } ?? fallback
    }

    /// The stored model when it is still a known model, otherwise the default.
    static func initialModelName(stored: String?) -> String {
        let validStoredModel = stored.flatMap { name in
            ModelCatalog.knownModels.contains(where: { $0.filename == name }) ? name : nil
        }
        return validStoredModel ?? "asr4all-s"
    }

    /// The on-disk name a model resolves to, or the name itself when nothing resolves.
    static func resolvedModelName(_ name: String) -> String {
        ModelLocator.resolveModelPath(named: name).map { URL(fileURLWithPath: $0).lastPathComponent } ?? name
    }
}
