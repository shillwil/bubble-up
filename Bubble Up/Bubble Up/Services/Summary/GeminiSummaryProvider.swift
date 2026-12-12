import Foundation

/// BYOK Gemini provider — calls Google's Gemini API directly.
/// Uses Gemini 4 Hydrogen (`Config.geminiSummaryModel`) for link, book, and document summaries.
struct GeminiSummaryProvider: SummaryProvider {
    let providerName = "Gemini"
    private let apiKey: String
    private let session: URLSession

    init(apiKey: String, session: URLSession = .shared) {
        self.apiKey = apiKey
        self.session = session
    }

    func generateLinkSummary(content: String, title: String?, url: String) async throws -> SummaryResult {
        let prompt = buildLinkSummaryPrompt(content: content, title: title, url: url)

        let responseText = try await callGeminiAPI(prompt: prompt, responseSchema: Self.linkSummarySchema, timeout: 60)
        return try parseSummaryResult(from: responseText)
    }

    func generateBookSummary(title: String, author: String?, length: SummaryLength) async throws -> BookSummaryResult {
        let prompt = buildBookSummaryPrompt(title: title, author: author, length: length)

        // Long-form output arrives in one non-streamed response.
        let responseText = try await callGeminiAPI(prompt: prompt, responseSchema: nil, timeout: 180)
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

        // Long-form output arrives in one non-streamed response.
        let responseText = try await callGeminiAPI(prompt: prompt, responseSchema: Self.documentSummarySchema, timeout: 180)
        return try parseDocumentSummaryResult(from: responseText)
    }

    // MARK: - Response schema

    /// Forces Gemini to include every field — previously the model would
    /// sometimes drop `title` without a schema.
    private static let linkSummarySchema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string", "description": "A concise 3-8 word title capturing the article's subject."],
            "summary": ["type": "string", "description": "A 1-2 sentence summary of the article."],
            "bullets": [
                "type": "array",
                "items": ["type": "string"],
                "description": "Exactly 3 bullet points highlighting key insights."
            ],
            "estimatedReadTime": ["type": "integer", "description": "Estimated read time in minutes."]
        ],
        "required": ["title", "summary", "bullets", "estimatedReadTime"]
    ]

    /// Link-style fields plus book-style pages, so Gemini can't drop either
    /// part. The number of pages varies per document, so it is set in the
    /// prompt rather than here.
    private static let documentSummarySchema: [String: Any] = [
        "type": "object",
        "properties": [
            "title": ["type": "string", "description": "A concise 3-8 word title capturing the document's subject."],
            "summary": ["type": "string", "description": "A 2-3 sentence overview of the whole document."],
            "bullets": [
                "type": "array",
                "items": ["type": "string"],
                "description": "Exactly 3 bullet points highlighting key takeaways."
            ],
            "estimatedReadTime": ["type": "integer", "description": "Estimated time in minutes to read the original document."],
            "pages": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "pageNumber": ["type": "integer"],
                        "title": ["type": "string", "description": "A short title for this page."],
                        "content": ["type": "string", "description": "2-4 paragraphs covering one part or theme of the document."]
                    ],
                    "required": ["pageNumber", "title", "content"]
                ],
                "description": "The summary pages, in document order, numbered from 1."
            ]
        ],
        "required": ["title", "summary", "bullets", "estimatedReadTime", "pages"]
    ]

    // MARK: - API Call

    private func callGeminiAPI(prompt: String, responseSchema: [String: Any]?, timeout: TimeInterval) async throws -> String {
        let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(Config.geminiSummaryModel):generateContent")!

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.timeoutInterval = timeout

        var generationConfig: [String: Any] = [
            "responseMimeType": "application/json",
            // Thinking can't be disabled on Gemini 4 and defaults to "high";
            // "low" is the fastest setting and plenty for summarization.
            "thinkingConfig": ["thinkingLevel": "low"]
        ]
        if let schema = responseSchema {
            generationConfig["responseJsonSchema"] = schema
        }

        let body: [String: Any] = [
            "contents": [
                ["parts": [["text": prompt]]]
            ],
            "generationConfig": generationConfig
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

        // Parse Gemini response structure
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              let content = candidates.first?["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]],
              // Skip any thought-summary parts; the answer is the last text part.
              let answerPart = parts.last(where: { ($0["thought"] as? Bool) != true && ($0["text"] as? String) != nil }),
              let text = answerPart["text"] as? String else {
            throw SummaryProviderError.decodingFailed
        }

        return text
    }

    // MARK: - Prompt Building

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
        - estimatedReadTime is in minutes, estimate based on article length
        - Return ONLY the JSON object, no other text

        Title: \(title ?? "Unknown")
        URL: \(url)

        Article content:
        \(String(content.prefix(8000)))
        """
    }

    private func buildBookSummaryPrompt(title: String, author: String?, length: SummaryLength) -> String {
        let authorText = author.map { " by \($0)" } ?? ""
        let lengthInstruction = length == .short
            ? "Provide a short summary with an elevator pitch and 5-15 bullet points."
            : "Provide a comprehensive summary broken into 5-8 key idea pages."

        return """
        Generate a book summary for "\(title)"\(authorText). \(lengthInstruction)

        Return your response as a JSON object with this exact structure:
        {
            "summary": "A comprehensive overview of the book's main thesis and contribution",
            "elevatorPitch": "One sentence elevator pitch of the book",
            "pages": [
                {"pageNumber": 1, "title": "Key Idea Title", "content": "2-4 paragraphs explaining this key idea..."},
                {"pageNumber": 2, "title": "Another Key Idea", "content": "..."}
            ]
        }

        Rules:
        - The summary should be 2-3 sentences
        - The elevator pitch should be exactly one compelling sentence
        - Each page should have 2-4 paragraphs of substantive content
        - \(length == .short ? "Include 3-5 pages" : "Include 5-8 pages")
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
                {"pageNumber": 1, "title": "Short Page Title", "content": "2-4 paragraphs covering this part of the document..."},
                {"pageNumber": 2, "title": "Another Page Title", "content": "..."}
            ]
        }

        Rules:
        - title is a concise, descriptive 3-8 word title capturing the document's subject. If the Title below is descriptive, you may return a lightly shortened version of it; otherwise generate one from the content.
        - The summary should be 2-3 sentences giving an overview of the whole document
        - Provide exactly 3 bullet points, each one sentence, highlighting key takeaways
        - estimatedReadTime is in minutes, estimate the time to read the original \(documentPageCount)-page document
        - Include exactly \(summaryPageCount) pages, numbered 1 to \(summaryPageCount), following the order of the document
        - Each page should cover a distinct part or theme of the document, with a short title and 2-4 paragraphs of substantive content (300-500 words per page)
        - The document content below is either the full text or sections sampled evenly across the document. Each sampled section starts with a marker line such as [Pages 41-80 of 320] and may hold only the beginning of that page range. The markers are not part of the document, so do not quote or mention them.
        - Base everything on the provided text. Do not add facts from outside knowledge.
        - Return ONLY the JSON object, no other text

        Title: \(title ?? "Unknown")
        URL: \(url)

        Document content:
        \(content)
        """
    }

    // MARK: - Response Parsing

    private func parseSummaryResult(from text: String) throws -> SummaryResult {
        guard let data = text.data(using: .utf8) else {
            throw SummaryProviderError.decodingFailed
        }
        do {
            let result = try JSONDecoder().decode(SummaryResult.self, from: data)
            if result.title == nil || result.title?.isEmpty == true {
                print("⚠️ [Gemini] missing/empty title in response — raw text: \(text.prefix(400))")
            }
            return result
        } catch {
            throw SummaryProviderError.decodingFailed
        }
    }

    private func parseBookSummaryResult(from text: String) throws -> BookSummaryResult {
        guard let data = text.data(using: .utf8) else {
            throw SummaryProviderError.decodingFailed
        }
        do {
            return try JSONDecoder().decode(BookSummaryResult.self, from: data)
        } catch {
            throw SummaryProviderError.decodingFailed
        }
    }

    private func parseDocumentSummaryResult(from text: String) throws -> DocumentSummaryResult {
        guard let data = text.data(using: .utf8) else {
            throw SummaryProviderError.decodingFailed
        }
        do {
            let result = try JSONDecoder().decode(DocumentSummaryResult.self, from: data)
            if result.title == nil || result.title?.isEmpty == true {
                print("⚠️ [Gemini] missing/empty title in document summary — raw text: \(text.prefix(400))")
            }
            return result
        } catch {
            throw SummaryProviderError.decodingFailed
        }
    }
}
