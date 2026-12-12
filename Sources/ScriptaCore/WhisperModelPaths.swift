import Foundation

/// Shared on-disk locations for whisper.cpp models (App + CLI).
public enum WhisperModelPaths {
    public static let defaultModelName = "ggml-base.bin"

    public static var modelDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("Scripta/models")
    }

    public static var defaultModelPath: URL {
        modelDirectory.appendingPathComponent(defaultModelName)
    }

    public static var isModelDownloaded: Bool {
        FileManager.default.fileExists(atPath: defaultModelPath.path)
    }
}
