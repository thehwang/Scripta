import Foundation
import ScriptaCore

enum ScriptExporter {

    /// Creates a session folder with audio + `session.json`.
    /// Does **not** write live captions to disk — `transcript.md` is Final-only.
    static func exportSessionShell(
        micAudioURL: URL?,
        systemAudioURL: URL?,
        persistAudio: Bool,
        startedAt: Date?,
        endedAt: Date? = nil,
        language: String = "en-US",
        title: String? = nil,
        scheduledRecordingId: UUID? = nil,
        transcriptStatus: String = SessionTranscriptStatus.finalizing.rawValue
    ) throws -> URL {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        let baseDir = docs.appendingPathComponent("ScriptaScripts", isDirectory: true)
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let folderName = formatter.string(from: startedAt ?? Date())
        let sessionDir = baseDir.appendingPathComponent(folderName, isDirectory: true)
        try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true)

        var hasAudio = false
        if persistAudio {
            if let src = micAudioURL, fm.fileExists(atPath: src.path) {
                let dst = sessionDir.appendingPathComponent("audio-mic.m4a")
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
                hasAudio = true
            }
            if let src = systemAudioURL, fm.fileExists(atPath: src.path) {
                let dst = sessionDir.appendingPathComponent("audio-system.m4a")
                try? fm.removeItem(at: dst)
                try fm.copyItem(at: src, to: dst)
                hasAudio = true
            }
        } else {
            hasAudio = (micAudioURL != nil) || (systemAudioURL != nil)
        }

        let duration: TimeInterval
        if let start = startedAt, let end = endedAt {
            duration = max(0, end.timeIntervalSince(start))
        } else if let start = startedAt {
            duration = Date().timeIntervalSince(start)
        } else {
            duration = 0
        }

        let metadata = SessionMetadata(
            date: startedAt ?? Date(),
            duration: duration,
            entryCount: 0,
            language: language,
            hasSummary: false,
            hasAudio: persistAudio && hasAudio,
            title: title,
            scheduledRecordingId: scheduledRecordingId?.uuidString,
            transcriptStatus: transcriptStatus,
            transcriptEngine: nil
        )
        try writeMetadata(metadata, to: sessionDir)
        return sessionDir
    }

    static func writeMetadata(_ metadata: SessionMetadata, to sessionDir: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        let jsonData = try encoder.encode(metadata)
        let metaURL = sessionDir.appendingPathComponent("session.json")
        try jsonData.write(to: metaURL, options: .atomic)
    }

    static func updateTranscriptStatus(
        in sessionDir: URL,
        status: SessionTranscriptStatus,
        entryCount: Int?,
        engine: String?,
        hasSummary: Bool? = nil
    ) {
        let metaURL = sessionDir.appendingPathComponent("session.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard
            let data = try? Data(contentsOf: metaURL),
            var meta = try? decoder.decode(SessionMetadata.self, from: data)
        else { return }

        meta.transcriptStatus = status.rawValue
        if let entryCount { meta.entryCount = entryCount }
        if let engine { meta.transcriptEngine = engine }
        if let hasSummary { meta.hasSummary = hasSummary }
        try? writeMetadata(meta, to: sessionDir)
    }

    static func makeScriptFileContent(startedAt: Date?, endedAt: Date?, entries: [TranscriptEntry]) -> String {
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm:ss"

        let startText = startedAt.map { dateFmt.string(from: $0) } ?? "unknown"
        let endText = endedAt.map { dateFmt.string(from: $0) } ?? "unknown"

        var lines: [String] = [
            "Scripta Script",
            "====================",
            "Start: \(startText)",
            "End: \(endText)",
            "",
            "Transcript",
            "----------",
        ]

        if entries.isEmpty {
            lines.append("[No transcript captured]")
        } else {
            for entry in entries {
                let ts = timeFmt.string(from: entry.timestamp)
                lines.append("[\(ts)] \(entry.speaker): \(entry.text)")
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Generate a bilingual transcript with translations inline.
    static func makeTranslatedContent(startedAt: Date?, endedAt: Date?, entries: [TranscriptEntry]) -> String? {
        let hasTranslations = entries.contains { $0.translatedText != nil }
        guard hasTranslations else { return nil }

        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "HH:mm:ss"

        let startText = startedAt.map { dateFmt.string(from: $0) } ?? "unknown"
        let endText = endedAt.map { dateFmt.string(from: $0) } ?? "unknown"

        var lines: [String] = [
            "Scripta — Bilingual Transcript",
            "=====================================",
            "Start: \(startText)",
            "End: \(endText)",
            "",
        ]

        for entry in entries {
            let ts = timeFmt.string(from: entry.timestamp)
            lines.append("[\(ts)] \(entry.speaker): \(entry.text)")
            if let translated = entry.translatedText {
                lines.append("    → \(translated)")
            }
        }

        return lines.joined(separator: "\n")
    }
}
