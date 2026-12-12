import Foundation
import Supabase

/// F&F summary provider — routes through Supabase Edge Functions.
///
/// Note: for AI-generated titles to land on items where the user didn't
/// supply one, the `summarize-link` Edge Function must also return a
/// `title` field in its JSON response. `SummaryResult.title` is optional,
/// so responses without it decode cleanly and just fall back to the URL-
/// derived title in `RequestScheduler.writeSummaryResult`.
///
/// Note: paged summaries of long documents need a `summarize-document` Edge
/// Function, which is not deployed yet. Its contract:
/// - Request (JSON body): `url` (string), `title` (string, empty if unknown),
///   `content` (string, up to `DocumentSummaryPolicy.maxContentCharacters`
///   characters: the whole document text, or sampled sections each introduced
///   by a `[Pages a-b of N]` marker line; the function must not truncate it),
///   `documentPageCount` (integer, pages in the original document) and
///   `summaryPageCount` (integer, the exact number of pages to return).
/// - Response (JSON, decoded as `DocumentSummaryResult`): `title` (string,
///   optional), `summary` (string), `bullets` (array of strings),
///   `estimatedReadTime` (integer minutes, optional) and `pages` (array of
///   `{ "pageNumber": integer, "title": string, "content": string }`,
///   required, numbered from 1).
/// While the function is missing the invoke fails with HTTP 404, and
/// `generateDocumentSummary` falls back to `summarize-link` and returns no
/// pages, so the caller stores a plain summary. Any other error propagates.
struct SupabaseSummaryProvider: SummaryProvider {
    let providerName = "Supabase (F&F)"

    func generateLinkSummary(content: String, title: String?, url: String) async throws -> SummaryResult {
        let body: [String: String] = [
            "url": url,
            "title": title ?? "",
            "content": String(content.prefix(8000))
        ]

        let result: SummaryResult = try await SupabaseClientProvider.shared.functions.invoke(
            "summarize-link",
            options: .init(body: body)
        )

        if result.title == nil || result.title?.isEmpty == true {
            print("⚠️ [Supabase] no title field returned — edge function needs update to include a \"title\" key in its JSON response.")
        }
        return result
    }

    func generateBookSummary(title: String, author: String?, length: SummaryLength) async throws -> BookSummaryResult {
        var body: [String: String] = [
            "bookTitle": title,
            "summaryLength": length.rawValue
        ]
        if let author { body["author"] = author }

        let result: BookSummaryResult = try await SupabaseClientProvider.shared.functions.invoke(
            "summarize-book",
            options: .init(body: body)
        )

        return result
    }

    func generateDocumentSummary(
        content: String,
        title: String?,
        url: String,
        documentPageCount: Int,
        summaryPageCount: Int
    ) async throws -> DocumentSummaryResult {
        let body = DocumentSummaryRequest(
            url: url,
            title: title ?? "",
            content: content,
            documentPageCount: documentPageCount,
            summaryPageCount: summaryPageCount
        )

        do {
            let result: DocumentSummaryResult = try await SupabaseClientProvider.shared.functions.invoke(
                "summarize-document",
                options: .init(body: body)
            )

            if result.title == nil || result.title?.isEmpty == true {
                print("⚠️ [Supabase] no title field returned by summarize-document.")
            }
            return result
        } catch let FunctionsError.httpError(code, _) where code == 404 {
            // The Edge Function isn't deployed yet: return a plain link
            // summary with no pages. Only "not found" falls back; rate limits
            // and other failures propagate to the caller.
            print("⚠️ [Supabase] summarize-document edge function not found — falling back to summarize-link without pages.")
            let linkSummary = try await generateLinkSummary(content: content, title: title, url: url)
            return DocumentSummaryResult(
                title: linkSummary.title,
                summary: linkSummary.summary,
                bullets: linkSummary.bullets,
                estimatedReadTime: linkSummary.estimatedReadTime,
                pages: []
            )
        }
    }

    // MARK: - Request bodies

    /// JSON body of the `summarize-document` Edge Function.
    private nonisolated struct DocumentSummaryRequest: Encodable {
        let url: String
        let title: String
        let content: String
        let documentPageCount: Int
        let summaryPageCount: Int
    }
}
