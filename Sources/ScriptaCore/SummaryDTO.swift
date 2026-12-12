import Foundation

public struct SummaryResult: Codable, Equatable, Sendable {
    public var input: String
    public var model: String
    public var language: String
    public var summary: String
    public var provider: String

    public init(
        input: String,
        model: String,
        language: String,
        summary: String,
        provider: String = "ollama"
    ) {
        self.input = input
        self.model = model
        self.language = language
        self.summary = summary
        self.provider = provider
    }
}
