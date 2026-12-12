import Foundation

/// Strategy protocol for AI summary generation.
/// Implementations exist for each AI provider (Gemini, Claude, OpenAI) and for Supabase Edge Functions (F&F).
protocol SummaryProvider: Sendable {
    var providerName: String { get }

    func generateLinkSummary(
        content: String,
        title: String?,
        url: String
    ) async throws -> SummaryResult

    func generateBookSummary(
        title: String,
        author: String?,
        length: SummaryLength
    ) async throws -> BookSummaryResult

    /// Paged summary of a long document (a PDF of
    /// `DocumentSummaryPolicy.minimumDocumentPages` pages or more).
    ///
    /// `content` is already sized for the model by `PDFProcessor.summarySource`
    /// (the whole text, or sections sampled evenly across the document), so
    /// implementations must send it as given rather than truncating it again.
    /// `summaryPageCount` is the exact number of pages to return.
    ///
    /// A provider that cannot produce pages may return an empty `pages`
    /// array; the caller then stores a plain summary.
    func generateDocumentSummary(
        content: String,
        title: String?,
        url: String,
        documentPageCount: Int,
        summaryPageCount: Int
    ) async throws -> DocumentSummaryResult
}

// MARK: - Response DTOs

struct SummaryResult: Sendable, Codable {
    let summary: String
    let bullets: [String]
    let estimatedReadTime: Int?
    /// AI-generated concise title. Optional so older cached responses and
    /// providers that don't return a title still decode cleanly.
    let title: String?

    init(summary: String, bullets: [String], estimatedReadTime: Int?, title: String? = nil) {
        self.summary = summary
        self.bullets = bullets
        self.estimatedReadTime = estimatedReadTime
        self.title = title
    }
}

struct BookSummaryResult: Sendable, Codable {
    let summary: String
    let elevatorPitch: String
    let pages: [BookPage]

    struct BookPage: Sendable, Codable {
        let pageNumber: Int
        let title: String
        let content: String
    }
}

/// A link-style summary (title, overview, bullets) plus book-style pages.
struct DocumentSummaryResult: Sendable, Codable {
    /// AI-generated concise title; optional for the same reason as
    /// `SummaryResult.title`.
    let title: String?
    let summary: String
    let bullets: [String]
    let estimatedReadTime: Int?
    let pages: [BookSummaryResult.BookPage]
}

// MARK: - Errors

enum SummaryProviderError: Error, LocalizedError {
    case invalidAPIKey
    case rateLimitExceeded(retryAfter: TimeInterval?)
    case apiError(statusCode: Int, message: String)
    case decodingFailed
    case networkError(Error)
    case contentTooShort
    /// The provider declined to generate a response (safety refusal).
    case refused(category: String?)

    var errorDescription: String? {
        switch self {
        case .invalidAPIKey: return "Invalid API key"
        case .rateLimitExceeded: return "Rate limit exceeded. Please try again later."
        case .apiError(let code, let msg): return "API error (\(code)): \(msg)"
        case .decodingFailed: return "Failed to parse AI response"
        case .networkError(let error): return "Network error: \(error.localizedDescription)"
        case .contentTooShort: return "Content too short to summarize"
        case .refused(let category):
            return "The AI provider declined to summarize this content" + (category.map { " (\($0))" } ?? "")
        }
    }
}
