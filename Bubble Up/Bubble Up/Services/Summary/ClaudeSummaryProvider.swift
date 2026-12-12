import Foundation

/// BYOK Claude provider — calls Anthropic Messages API directly.
/// Uses Claude Sonnet 5.5 (`Config.claudeSummaryModel`) for link, book, and document summaries.
struct ClaudeSummaryProvider: SummaryProvider {
    let providerName = "Claude"
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func generateLinkSummary(content: String, title: String?, url: String) async throws -> SummaryResult {
        // Structured outputs constrain the response to the schema, so Claude
        // can't silently drop the `title` field (it did with plain JSON prompts).
        let prompt = buildLinkSummaryPrompt(content: content, title: title, url: url)
        let responseText = try await callClaudeAPI(
            systemPrompt: "You are a concise article summarizer.",
            userPrompt: prompt,
            schema: Self.linkSummarySchema,
            effort: "low",
            timeout: 120
        )
        return try parseSummaryResult(from: responseText)
    }

    func generateBookSummary(title: String, author: String?, length: SummaryLength) async throws -> BookSummaryResult {
        let prompt = buildBookSummaryPrompt(title: title, author: author, length: length)
        let responseText = try await callClaudeAPI(
            systemPrompt: "You are a book summary expert who creates Blinkist-style breakdowns.",
            userPrompt: prompt,
            schema: Self.bookSummarySchema,
            effort: "medium",
            // Long-form output arrives in one non-streamed response.
            timeout: 300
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
        let responseText = try await callClaudeAPI(
            systemPrompt: "You are a document summary expert who creates clear, page-by-page breakdowns of long documents.",
            userPrompt: prompt,
            schema: Self.documentSummarySchema,
            effort: "medium",
            // Long-form output arrives in one non-streamed response.
            timeout: 300
        )
        return try parseDocumentSummaryResult(from: responseText)
    }

    // MARK: - Response schemas

    private static let linkSummarySchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "title": [
                "type": "string",
                "description": "A concise 3-8 word title capturing the subject. MUST always be present."
            ],
            "summary": [
                "type": "string",
                "description": "A 1-2 sentence summary of the main idea."
            ],
            "bullets": [
                "type": "array",
                "items": ["type": "string"],
                "description": "Exactly 3 single-sentence bullet points with key insights."
            ],
            "estimatedReadTime": [
                "type": "integer",
                "description": "Estimated read time in minutes."
            ]
        ],
        "required": ["title", "summary", "bullets", "estimatedReadTime"]
    ]

    private static let bookSummarySchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "summary": [
                "type": "string",
                "description": "A 2-3 sentence overview of the book's main thesis."
            ],
            "elevatorPitch": [
                "type": "string",
                "description": "One compelling sentence."
            ],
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

    /// Link-style fields plus book-style pages. The number of pages varies
    /// per document, so it is set in the prompt rather than here.
    private static let documentSummarySchema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "properties": [
            "title": [
                "type": "string",
                "description": "A concise 3-8 word title capturing the subject. MUST always be present."
            ],
            "summary": [
                "type": "string",
                "description": "A 2-3 sentence overview of the whole document."
            ],
            "bullets": [
                "type": "array",
                "items": ["type": "string"],
                "description": "Exactly 3 single-sentence bullet points with key takeaways."
            ],
            "estimatedReadTime": [
                "type": "integer",
                "description": "Estimated time in minutes to read the original document."
            ],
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

    // MARK: - API Call

    /// Calls the Messages API with structured outputs and returns the JSON
    /// text, which is guaranteed to conform to `schema`.
    ///
    /// Sonnet 5.5 rejects forced `tool_choice`, so the schema is enforced
    /// with `output_config.format` instead of a forced tool call.
    private func callClaudeAPI(
        systemPrompt: String,
        userPrompt: String,
        schema: [String: Any],
        effort: String,
        timeout: TimeInterval
    ) async throws -> String {
        let url = URL(string: "https://api.anthropic.com/v1/messages")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = timeout

        let body: [String: Any] = [
            "model": Config.claudeSummaryModel,
            // Thinking is always on for this model and counts toward
            // max_tokens, so leave room for it on top of the summary itself.
            "max_tokens": 16000,
            "system": systemPrompt,
            "output_config": [
                "effort": effort,
                "format": ["type": "json_schema", "schema": schema]
            ],
            // If a safety classifier declines the request, let the API
            // retry it on its default fallback model within the same call.
            "fallbacks": "default",
            "messages": [
                ["role": "user", "content": userPrompt]
            ]
        ]

        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw SummaryProviderError.networkError(URLError(.badServerResponse))
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 429:
            throw SummaryProviderError.rateLimitExceeded(retryAfter: nil)
        default:
            let message = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw SummaryProviderError.apiError(statusCode: httpResponse.statusCode, message: message)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SummaryProviderError.decodingFailed
        }

        // A refusal is an HTTP 200 whose content may be empty — check it
        // before reading content.
        if (json["stop_reason"] as? String) == "refusal" {
            let category = (json["stop_details"] as? [String: Any])?["category"] as? String
            throw SummaryProviderError.refused(category: category)
        }

        // The response can begin with `thinking` (or `fallback`) blocks, so
        // select the text block by type rather than by position.
        guard let contentArray = json["content"] as? [[String: Any]],
              let textBlock = contentArray.last(where: { ($0["type"] as? String) == "text" }),
              let text = textBlock["text"] as? String else {
            print("⚠️ [Claude] text block missing — raw JSON: \(String(data: data, encoding: .utf8)?.prefix(400) ?? "<nil>")")
            throw SummaryProviderError.decodingFailed
        }

        return text
    }

    // MARK: - Prompts

    private func buildLinkSummaryPrompt(content: String, title: String?, url: String) -> String {
        """
        Summarize the following article. Return your response as a JSON object with this exact structure:
        {
            "title": "Concise 3-8 word title",
            "summary": "A 1-2 sentence summary of the article",
            "bullets": ["bullet point 1", "bullet point 2", "bullet point 3"],
            "estimatedReadTime": 5
        }

        Rules:
        - title is a concise, descriptive 3-8 word title capturing the article's subject. If the Title below is descriptive, you may return a lightly shortened version of it; otherwise generate one from the content.
        - The summary should be 1-2 concise sentences capturing the main idea
        - Provide exactly 3 bullet points, each one sentence, highlighting key insights
        - estimatedReadTime is in minutes
        - Return ONLY the JSON object, no other text

        Title: \(title ?? "Unknown")
        URL: \(url)

        Article content:
        \(String(content.prefix(8000)))
        """
    }

    private func buildBookSummaryPrompt(title: String, author: String?, length: SummaryLength) -> String {
        let authorText = author.map { " by \($0)" } ?? ""

        return """
        Generate a comprehensive book summary for "\(title)"\(authorText).

        Return your response as a JSON object with this exact structure:
        {
            "summary": "A comprehensive overview of the book's main thesis",
            "elevatorPitch": "One sentence elevator pitch",
            "pages": [
                {"pageNumber": 1, "title": "Key Idea Title", "content": "2-4 paragraphs..."},
                {"pageNumber": 2, "title": "Another Key Idea", "content": "..."}
            ]
        }

        Rules:
        - The summary should be 2-3 sentences
        - The elevator pitch should be one compelling sentence
        - Each page should have 2-4 rich paragraphs of substantive content (300-500 words per page)
        - Include \(length == .short ? "3-5" : "6-8") pages covering the book's key ideas
        - Write in an engaging, accessible style
        - Return ONLY the JSON object, no other text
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
        Summarize the following document, which is \(documentPageCount) pages long. Return your response as a JSON object with this exact structure:
        {
            "title": "Concise 3-8 word title",
            "summary": "A 2-3 sentence overview of the whole document",
            "bullets": ["key takeaway 1", "key takeaway 2", "key takeaway 3"],
            "estimatedReadTime": 45,
            "pages": [
                {"pageNumber": 1, "title": "Short Page Title", "content": "2-4 paragraphs..."},
                {"pageNumber": 2, "title": "Another Page Title", "content": "..."}
            ]
        }

        Rules:
        - title is a concise, descriptive 3-8 word title capturing the document's subject. If the Title below is descriptive, you may return a lightly shortened version of it; otherwise generate one from the content.
        - The summary should be 2-3 sentences giving an overview of the whole document
        - Provide exactly 3 bullet points, each one sentence, highlighting key takeaways
        - estimatedReadTime is the time in minutes to read the original \(documentPageCount)-page document
        - Include exactly \(summaryPageCount) pages, numbered 1 to \(summaryPageCount), following the order of the document
        - Each page should cover a distinct part or theme of the document, with a short title and 2-4 rich paragraphs of substantive content (300-500 words per page)
        - The document content below is either the full text or sections sampled evenly across the document. Each sampled section starts with a marker line such as [Pages 41-80 of 320] and may hold only the beginning of that page range. The markers are not part of the document, so do not quote or mention them.
        - Base everything on the provided text. Do not add facts from outside knowledge.
        - Write in an engaging, accessible style
        - Return ONLY the JSON object, no other text

        Title: \(title ?? "Unknown")
        URL: \(url)

        Document content:
        \(content)
        """
    }

    // MARK: - Parsing

    private func parseSummaryResult(from text: String) throws -> SummaryResult {
        guard let data = text.data(using: .utf8) else { throw SummaryProviderError.decodingFailed }
        let result = try JSONDecoder().decode(SummaryResult.self, from: data)
        if result.title == nil || result.title?.isEmpty == true {
            print("⚠️ [Claude] missing/empty title in response — raw text: \(text.prefix(400))")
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
            print("⚠️ [Claude] missing/empty title in document summary — raw text: \(text.prefix(400))")
        }
        return result
    }
}
