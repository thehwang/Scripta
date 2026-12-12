import Foundation
import ScriptaCore

public enum OllamaSummaryError: Error, LocalizedError {
    case emptyTranscript
    case unreachable(String)
    case httpStatus(Int)
    case apiError(String)
    case decodeFailed
    case writeFailed(String)
    case pathNotFound(String)
    case outputExists(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTranscript:
            return "Transcript is empty"
        case .unreachable(let detail):
            return "Cannot reach Ollama at localhost:11434 (\(detail))"
        case .httpStatus(let code):
            return "Ollama returned HTTP \(code)"
        case .apiError(let msg):
            return msg
        case .decodeFailed:
            return "Failed to decode Ollama response"
        case .writeFailed(let path):
            return "Failed to write summary: \(path)"
        case .pathNotFound(let path):
            return "Path not found: \(path)"
        case .outputExists(let path):
            return "Output already exists (pass --overwrite): \(path)"
        }
    }

    public var exitCode: CLIExitCode {
        switch self {
        case .emptyTranscript:
            return .invalidArguments
        case .unreachable, .httpStatus, .apiError, .decodeFailed:
            return .ollamaFailed
        case .pathNotFound, .outputExists, .writeFailed:
            return .pathOrPermission
        }
    }
}

public struct OllamaSummaryService: Sendable {
    public static let defaultBaseURL = URL(string: "http://localhost:11434")!
    public static let defaultModel = "qwen2.5:3b"

    public var baseURL: URL
    public var overwrite: Bool

    public init(baseURL: URL = defaultBaseURL, overwrite: Bool = false) {
        self.baseURL = baseURL
        self.overwrite = overwrite
    }

    public static func contextTokens(for model: String) -> Int {
        let lower = model.lowercased()
        if lower.contains("gemma4") || lower.contains("llama3.2") {
            return 131_072
        }
        if lower.contains("qwen") {
            return 32_768
        }
        return 32_768
    }

    /// Lightweight health check for `scripta doctor`.
    public func isReachable() async -> Bool {
        let url = baseURL.appendingPathComponent("api/tags")
        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    public func listModelNames() async throws -> [String] {
        let url = baseURL.appendingPathComponent("api/tags")
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw OllamaSummaryError.unreachable(error.localizedDescription)
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw OllamaSummaryError.httpStatus(code) }
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let models = json["models"] as? [[String: Any]]
        else {
            throw OllamaSummaryError.decodeFailed
        }
        return models.compactMap { $0["name"] as? String }
    }

    public func summarizeText(
        transcript: String,
        model: String,
        recognitionLanguage: String
    ) async throws -> String {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OllamaSummaryError.emptyTranscript }

        let contextTokens = Self.contextTokens(for: model)
        let prompt = Self.buildPrompt(
            transcript: trimmed,
            contextTokens: contextTokens,
            outputLanguageInstruction: MeetingLanguage.outputLanguageInstruction(for: recognitionLanguage)
        )

        let url = baseURL.appendingPathComponent("api/generate")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let body: [String: Any] = [
            "model": model,
            "prompt": prompt,
            "stream": false,
            "options": [
                "temperature": 0.4,
                "top_p": 0.9,
                "repeat_penalty": 1.2,
                "num_predict": 512,
                "num_ctx": contextTokens,
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw OllamaSummaryError.unreachable(error.localizedDescription)
        }

        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? String {
                throw OllamaSummaryError.apiError(err)
            }
            throw OllamaSummaryError.httpStatus(code)
        }

        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let text = json["response"] as? String
        else {
            throw OllamaSummaryError.decodeFailed
        }

        return Self.cleanOutput(text)
    }

    public func summarizeFile(
        input: URL,
        outputDirectory: URL?,
        model: String,
        recognitionLanguage: String
    ) async throws -> (SummaryResult, URL) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: input.path, isDirectory: &isDir), !isDir.boolValue else {
            throw OllamaSummaryError.pathNotFound(input.path)
        }

        let transcriptText = try Self.loadTranscriptText(from: input)
        let summary = try await summarizeText(
            transcript: transcriptText,
            model: model,
            recognitionLanguage: recognitionLanguage
        )

        let outDir = outputDirectory ?? input.deletingLastPathComponent()
        try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

        let stem = input.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "-transcript", with: "")
        let outURL = outDir.appendingPathComponent("\(stem)-summary.md")
        if !overwrite, fm.fileExists(atPath: outURL.path) {
            throw OllamaSummaryError.outputExists(outURL.path)
        }

        let result = SummaryResult(
            input: input.path,
            model: model,
            language: recognitionLanguage,
            summary: summary
        )
        let md = Self.markdown(from: result)
        do {
            try md.write(to: outURL, atomically: true, encoding: .utf8)
        } catch {
            throw OllamaSummaryError.writeFailed(outURL.path)
        }
        return (result, outURL)
    }

    // MARK: - prompt / IO (mirrors App SummaryService intent, no UI)

    public static func buildPrompt(
        transcript: String,
        contextTokens: Int,
        outputLanguageInstruction: String
    ) -> String {
        let promptOverheadTokens = 1200
        let charsPerToken = 3.5
        let availableTokens = max(1_500, contextTokens - promptOverheadTokens)
        let maxChars = Int(Double(availableTokens) * charsPerToken)
        let truncated: String
        if transcript.count > maxChars {
            truncated = String(transcript.suffix(maxChars))
        } else {
            truncated = transcript
        }

        return """
        You summarize meetings. Be concise. Output ONLY the summary, nothing else.
        \(outputLanguageInstruction)

        Summarize this meeting transcript.

        TRANSCRIPT:
        \(truncated)
        END TRANSCRIPT

        Write a short summary (3-5 bullet points) and list any action items. Format:

        SUMMARY:
        - point 1
        - point 2

        ACTION ITEMS:
        - task 1 (owner)
        - task 2 (owner)

        If no action items, write "None identified."
        """
    }

    public static func cleanOutput(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        while lines.count > 2 {
            let last = lines.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let prev = lines[lines.count - 2].trimmingCharacters(in: .whitespacesAndNewlines)
            if last == prev && !last.isEmpty {
                lines.removeLast()
            } else {
                break
            }
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func markdown(from result: SummaryResult) -> String {
        """
        # Summary

        - Input: `\(result.input)`
        - Provider: \(result.provider)
        - Model: \(result.model)
        - Language: \(result.language)

        \(result.summary)
        """
    }

    public static func loadTranscriptText(from url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if url.pathExtension.lowercased() == "json" {
            if let result = try? JSONDecoder().decode(TranscriptionResult.self, from: data) {
                if !result.text.isEmpty { return result.text }
                return result.segments.map(\.text).joined(separator: " ")
            }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let text = obj["text"] as? String {
                return text
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw OllamaSummaryError.pathNotFound(url.path)
        }
        // Strip CLI markdown chrome: keep timestamp lines / body.
        let lines = text.components(separatedBy: "\n")
        let body = lines.filter { line in
            if line.hasPrefix("# ") { return false }
            if line.hasPrefix("- Input:") || line.hasPrefix("- Engine:") || line.hasPrefix("- Language:") {
                return false
            }
            if line.trimmingCharacters(in: .whitespaces).isEmpty { return false }
            return true
        }
        return body.joined(separator: "\n")
    }
}
