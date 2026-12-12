import Foundation
import ScriptaCore

final class SummaryService: ObservableObject {
    @Published var streamingText: String = ""
    @Published var isGenerating: Bool = false
    @Published var lastError: String = ""

    private var generationID = UUID()

    private let maxTokens = 512
    private static let baseURL = "http://localhost:11434"

    /// Reserve tokens for prompt scaffolding + output before filling with transcript.
    /// Empirically: ~150 tokens template + 512 reserved for output + 500 safety margin.
    private static let promptOverheadTokens = 1200
    /// Conservative chars-per-token estimate that holds for mixed English/Chinese content.
    private static let charsPerToken = 3.5

    @MainActor
    func reset() {
        generationID = UUID()
        streamingText = ""
        isGenerating = false
        lastError = ""
    }

    func generateSummary(
        from entries: [TranscriptEntry],
        modelName: String,
        outputLanguageInstruction: String = MeetingLanguage.outputLanguageInstruction(for: "en-US")
    ) async {
        let transcript = entries.map { "[\($0.speaker)] \($0.text)" }.joined(separator: "\n")
        await generateSummary(
            fromTranscriptText: transcript,
            modelName: modelName,
            outputLanguageInstruction: outputLanguageInstruction
        )
    }

    func generateSummary(
        fromTranscriptText transcript: String,
        modelName: String,
        outputLanguageInstruction: String = MeetingLanguage.outputLanguageInstruction(for: "en-US")
    ) async {
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            await MainActor.run { lastError = "No final transcript to summarize yet." }
            return
        }

        guard !modelName.isEmpty else {
            await MainActor.run { lastError = "No AI model selected. Please select one in Settings." }
            return
        }

        let runID = await MainActor.run {
            generationID = UUID()
            let id = generationID
            streamingText = ""
            isGenerating = true
            lastError = ""
            return id
        }

        let contextTokens = SummaryModelManager.contextWindow(for: modelName)
        let prompt = buildPrompt(
            transcript: transcript,
            contextTokens: contextTokens,
            outputLanguageInstruction: outputLanguageInstruction
        )
        mplog("Summary: model=\(modelName) ctx=\(contextTokens) transcriptChars=\(transcript.count) promptChars=\(prompt.count)")

        guard let url = URL(string: "\(Self.baseURL)/api/generate") else {
            await MainActor.run {
                guard generationID == runID else { return }
                isGenerating = false
                lastError = "Invalid Ollama URL"
            }
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let body: [String: Any] = [
            "model": modelName,
            "prompt": prompt,
            "stream": true,
            "options": [
                "temperature": 0.4,
                "top_p": 0.9,
                "repeat_penalty": 1.2,
                "num_predict": maxTokens,
                "num_ctx": contextTokens,
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)

            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                await MainActor.run {
                    guard generationID == runID else { return }
                    isGenerating = false
                    lastError = "Ollama returned HTTP \(code). Is the model '\(modelName)' installed?"
                }
                return
            }

            var output = ""
            var recentLines: [String] = []

            for try await line in bytes.lines {
                guard let lineData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }

                if let piece = json["response"] as? String {
                    output += piece

                    if detectLoop(in: output, recentLines: &recentLines) {
                        mplog("Loop detected, stopping generation")
                        break
                    }

                    let cleaned = cleanOutput(output)
                    await MainActor.run {
                        guard generationID == runID else { return }
                        streamingText = cleaned
                    }
                }

                if let done = json["done"] as? Bool, done {
                    break
                }

                if let errorMsg = json["error"] as? String {
                    await MainActor.run {
                        guard generationID == runID else { return }
                        isGenerating = false
                        lastError = errorMsg
                    }
                    return
                }
            }

            let finalOutput = output
            await MainActor.run {
                guard generationID == runID else { return }
                streamingText = cleanOutput(finalOutput)
                isGenerating = false
            }
            mplog("Summary generation complete (\(finalOutput.count) chars)")
        } catch {
            await MainActor.run {
                guard generationID == runID else { return }
                isGenerating = false
                lastError = "Connection to Ollama failed: \(error.localizedDescription)"
            }
            mplog("Summary generation failed: \(error.localizedDescription)")
        }
    }

    @Published var chatStreamingText: String = ""
    @Published var isChatGenerating: Bool = false

    func askQuestion(
        transcript: String,
        chatHistory: [(role: String, text: String)],
        question: String,
        modelName: String,
        outputLanguageInstruction: String = MeetingLanguage.outputLanguageInstruction(for: "en-US")
    ) async throws -> String {
        guard !modelName.isEmpty else { throw ChatError.noModel }

        await MainActor.run {
            chatStreamingText = ""
            isChatGenerating = true
        }

        let contextTokens = SummaryModelManager.contextWindow(for: modelName)
        let maxTranscriptChars = max(2_000, Int(Double(contextTokens - Self.promptOverheadTokens) * Self.charsPerToken))

        var prompt: String
        if transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            prompt = """
            You are a helpful AI assistant. Be concise and specific.
            \(outputLanguageInstruction)

            """
        } else {
            let truncated = transcript.count > maxTranscriptChars
                ? String(transcript.suffix(maxTranscriptChars))
                : transcript
            prompt = """
            You are an AI assistant helping analyze a meeting transcript. Answer questions based ONLY on the transcript content. Be concise and specific.
            \(outputLanguageInstruction)

            MEETING TRANSCRIPT:
            \(truncated)
            END TRANSCRIPT

            """
        }

        for msg in chatHistory {
            if msg.role == "user" {
                prompt += "User: \(msg.text)\n"
            } else {
                prompt += "Assistant: \(msg.text)\n"
            }
        }
        prompt += "User: \(question)\nAssistant:"
        mplog("Chat: model=\(modelName) ctx=\(contextTokens) transcriptChars=\(transcript.count) promptChars=\(prompt.count)")

        guard let url = URL(string: "\(Self.baseURL)/api/generate") else {
            await MainActor.run { isChatGenerating = false }
            throw ChatError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300

        let body: [String: Any] = [
            "model": modelName,
            "prompt": prompt,
            "stream": true,
            "options": [
                "temperature": 0.5,
                "top_p": 0.9,
                "num_predict": 512,
                "num_ctx": contextTokens,
            ]
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)

            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                await MainActor.run { isChatGenerating = false }
                throw ChatError.httpError(code)
            }

            var output = ""
            for try await line in bytes.lines {
                guard let lineData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }

                if let piece = json["response"] as? String {
                    output += piece
                    let snapshot = output
                    await MainActor.run { chatStreamingText = snapshot }
                }

                if let done = json["done"] as? Bool, done { break }
            }

            await MainActor.run { isChatGenerating = false }
            return output.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            await MainActor.run { isChatGenerating = false }
            throw error
        }
    }

    enum ChatError: LocalizedError {
        case noModel
        case invalidURL
        case httpError(Int)

        var errorDescription: String? {
            switch self {
            case .noModel: return "No AI model selected."
            case .invalidURL: return "Invalid Ollama URL."
            case .httpError(let code): return "Ollama returned HTTP \(code)."
            }
        }
    }

    private func buildPrompt(
        transcript: String,
        contextTokens: Int,
        outputLanguageInstruction: String
    ) -> String {
        // Size transcript truncation to the model's actual context window.
        // Reserve overhead for the prompt template + the maxTokens we want for output.
        let availableTokens = max(1_500, contextTokens - Self.promptOverheadTokens)
        let maxChars = Int(Double(availableTokens) * Self.charsPerToken)

        let truncated: String
        if transcript.count > maxChars {
            // Take the tail — most action items and decisions tend to land near the end.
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

    private func detectLoop(in text: String, recentLines: inout [String]) -> Bool {
        let lines = text.components(separatedBy: "\n")
        guard lines.count > recentLines.count else { return false }

        let newLines = Array(lines[recentLines.count...])
        recentLines = lines

        for line in newLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > 10 else { continue }

            let occurrences = lines.filter {
                $0.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
            }.count
            if occurrences >= 3 {
                mplog("Loop detected: '\(trimmed)' repeated \(occurrences) times, stopping.")
                return true
            }
        }
        return false
    }

    private func cleanOutput(_ text: String) -> String {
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
}
