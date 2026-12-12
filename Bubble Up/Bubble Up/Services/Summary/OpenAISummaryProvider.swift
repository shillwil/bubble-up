import Foundation

/// BYOK OpenAI provider — calls OpenAI Chat Completions API directly.
/// Uses GPT-6.2 Sol (`Config.openAISummaryModel`) for link, book, and document summaries.
struct OpenAISummaryProvider: SummaryProvider {
    let providerName = "OpenAI"
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func generateLinkSummary(content: String, title: String?, url: String) async throws -> SummaryResult {
        let prompt = buildLinkSummaryPrompt(content: content, title: title, url: url)
        let responseText = try await callOpenAI(
            systemPrompt: "You are a concise article summarizer. Always respond with valid JSON only.",
            userPrompt: prompt,
            responseFormat: Self.linkSummarySchema,
            timeout: 60
        )
        return try parseSummaryResult(from: responseText)
    }

    func generateBookSummary(title: String, author: String?, length: SummaryLength) async throws -> BookSummaryResult {
        let prompt = buildBookSummaryPrompt(title: title, author: author, length: length)
        let responseText = try await callOpenAI(
            systemPrompt: "You are a book summary expert. Always respond with valid JSON only.",
            userPrompt: prompt,
            responseFormat: Self.bookSummarySchema,
            // Long-form output arrives in one non-streamed response.
            timeout: 180
        )
        return try parseBookSummaryResult(from: responseText)
    }

    func generateDocumentSummary(
        content: String,
        title: String?,
        url: String,
        documentPageCount: Int,
        summaryPageCount: Int
    ) async throws -> DocumentSummaryResult {
        let prompt = buildDocumentSummaryPrompt(
            content: content,
            title: title,
            url: url,
            documentPageCount: documentPageCount,
            summaryPageCount: summaryPageCount
        )
        let responseText = try await callOpenAI(
            systemPrompt: "You are a document summary expert. Always respond with valid JSON only.",
            userPrompt: prompt,
            responseFormat: Self.documentSummarySchema,
            // Long-form output arrives in one non-streamed response.
            timeout: 180
        )
        return try parseDocumentSummaryResult(from: responseText)
    }

    // MARK: - Response schemas

    /// Structured-output schema for the link summary. Forces the model to
    /// include a `title` field (previously some providers silently dropped it).
    private static let linkSummarySchema: [String: Any] = [
        "type": "json_schema",
        "json_schema": [
            "name": "LinkSummary",
            "strict": true,
            "schema": [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "title": ["type": "string", "description": "A concise 3-8 word title capturing the article's subject."],
                    "summary": ["type": "string", "description": "A 1-2 sentence summary of the article."],
                    "bullets": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Exactly 3 bullet points highlighting key insights."
                    ],
                    "estimatedReadTime": ["type": ["integer", "null"], "description": "Estimated read time in minutes."]
                ],
                "required": ["title", "summary", "bullets", "estimatedReadTime"]
            ]
        ]
    ]

    /// Structured-output schema for the book summary.
    private static let bookSummarySchema: [String: Any] = [
        "type": "json_schema",
        "json_schema": [
            "name": "BookSummary",
            "strict": true,
            "schema": [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "summary": ["type": "string", "description": "A 2-3 sentence overview of the book."],
                    "elevatorPitch": ["type": "string", "description": "One compelling sentence."],
                    "pages": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "additionalProperties": false,
                            "properties": [
                                "pageNumber": ["type": "integer"],
                                "title": ["type": "string"],
                                "content": ["type": "string"]
                            ],
                            "required": ["pageNumber", "title", "content"]
                        ]
                    ]
                ],
                "required": ["summary", "elevatorPitch", "pages"]
            ]
        ]
    ]

    /// Structured-output schema for the document summary: the link summary
    /// fields plus book-style pages. The number of pages varies per document,
    /// so it is set in the prompt rather than here.
    private static let documentSummarySchema: [String: Any] = [
        "type": "json_schema",
        "json_schema": [
            "name": "DocumentSummary",
            "strict": true,
            "schema": [
                "type": "object",
                "additionalProperties": false,
                "properties": [
                    "title": ["type": "string", "description": "A concise 3-8 word title capturing the document's subject."],
                    "summary": ["type": "string", "description": "A 2-3 sentence overview of the whole document."],
                    "bullets": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Exactly 3 bullet points highlighting key takeaways."
                    ],
                    "estimatedReadTime": ["type": ["integer", "null"], "description": "Estimated time in minutes to read the original document."],
                    "pages": [
                        "type": "array",
                        "description": "The summary pages, in document order, numbered from 1.",
                        "items": [
                            "type": "object",
                            "additionalProperties": false,
                            "properties": [
                                "pageNumber": ["type": "integer"],
                                "title": ["type": "string"],
                                "content": ["type": "string"]
                            ],
                            "required": ["pageNumber", "title", "content"]
                        ]
                    ]
                ],
                "required": ["title", "summary", "bullets", "estimatedReadTime", "pages"]
            ]
        ]
    ]

    // MARK: - API Call

    private func callOpenAI(systemPrompt: String, userPrompt: String, responseFormat: [String: Any], timeout: TimeInterval) async throws -> String {
        let url = URL(string: "https://api.openai.com/v1/chat/completions")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": Config.openAISummaryModel,
            // Reasoning can't be turned off on this model; "low" keeps summaries fast.
            "reasoning_effort": "low",
            "response_format": responseFormat,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SummaryProviderError.networkError(URLError(.badServerResponse))
        }

        switch httpResponse.statusCode {
        case 200: break
        case 429: throw SummaryProviderError.rateLimitExceeded(retryAfter: nil)
        default:
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw SummaryProviderError.apiError(statusCode: httpResponse.statusCode, message: message)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let text = message["content"] as? String else {
            throw SummaryProviderError.decodingFailed
        }

        return text
    }

    // MARK: - Prompts (shared format with other providers)

    private func buildLinkSummaryPrompt(content: String, title: String?, url: String) -> String {
        """
        Summarize the following article. Return a JSON object:
        {"title": "concise 3-8 word title", "summary": "1-2 sentences", "bullets": ["point 1", "point 2", "point 3"], "estimatedReadTime": 5}

        For "title": a concise, descriptive 3-8 word title that captures the article's subject. If a Title is provided below and is descriptive, you may return a lightly shortened version of it; otherwise generate one from the content.

        Title: \(title ?? "Unknown")
        URL: \(url)

        Content:
        \(String(content.prefix(8000)))
        """
    }

    private func buildBookSummaryPrompt(title: String, author: String?, length: SummaryLength) -> String {
        let authorText = author.map { " by \($0)" } ?? ""
        return """
        Generate a book summary for "\(title)"\(authorText). Return JSON:
        {"summary": "overview", "elevatorPitch": "one sentence", "pages": [{"pageNumber": 1, "title": "...", "content": "..."}]}
        Include \(length == .short ? "3-5" : "6-8") pages with 2-4 paragraphs each.
        """
    }

    private func buildDocumentSummaryPrompt(
        content: String,
        title: String?,
        url: String,
        documentPageCount: Int,
        summaryPageCount: Int
    ) -> String {
        """
        Summarize the following \(documentPageCount)-page document. Return a JSON object:
        {"title": "concise 3-8 word title", "summary": "2-3 sentences", "bullets": ["point 1", "point 2", "point 3"], "estimatedReadTime": 45, "pages": [{"pageNumber": 1, "title": "...", "content": "..."}]}

        For "title": a concise, descriptive 3-8 word title that captures the document's subject. If a Title is provided below and is descriptive, you may return a lightly shortened version of it; otherwise generate one from the content.
        For "summary": a 2-3 sentence overview of the whole document.
        For "bullets": exactly 3 key takeaways, one sentence each.
        For "estimatedReadTime": the minutes needed to read the original \(documentPageCount)-page document.
        For "pages": exactly \(summaryPageCount) pages, numbered 1 to \(summaryPageCount), in document order. Each page covers a distinct part or theme of the document, with a short title and 2-4 paragraphs (300-500 words).

        The content below is either the full document text or sections sampled evenly across the document. Each sampled section starts with a marker line such as [Pages 41-80 of 320] and may hold only the beginning of that page range. The markers are not part of the document, so do not quote or mention them. Base everything on the provided text, not on outside knowledge.

        Title: \(title ?? "Unknown")
        URL: \(url)

        Content:
        \(content)
        """
    }

    private func parseSummaryResult(from text: String) throws -> SummaryResult {
        guard let data = text.data(using: .utf8) else { throw SummaryProviderError.decodingFailed }
        let result = try JSONDecoder().decode(SummaryResult.self, from: data)
        if result.title == nil || result.title?.isEmpty == true {
            print("⚠️ [OpenAI] missing/empty title in response — raw text: \(text.prefix(400))")
        }
        return result
    }

    private func parseBookSummaryResult(from text: String) throws -> BookSummaryResult {
        guard let data = text.data(using: .utf8) else { throw SummaryProviderError.decodingFailed }
        return try JSONDecoder().decode(BookSummaryResult.self, from: data)
    }

    private func parseDocumentSummaryResult(from text: String) throws -> DocumentSummaryResult {
        guard let data = text.data(using: .utf8) else { throw SummaryProviderError.decodingFailed }
        let result = try JSONDecoder().decode(DocumentSummaryResult.self, from: data)
        if result.title == nil || result.title?.isEmpty == true {
            print("⚠️ [OpenAI] missing/empty title in document summary — raw text: \(text.prefix(400))")
        }
        return result
    }
}
