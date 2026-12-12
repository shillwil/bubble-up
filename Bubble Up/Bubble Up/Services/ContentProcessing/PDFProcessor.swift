import Foundation
import PDFKit

/// Text for the AI summary of a PDF, sized to fit the model's input budget.
struct PDFSummarySource: Sendable {
    /// The document's true page count (not capped).
    let pageCount: Int
    /// The whole document's text when it fits the budget; otherwise
    /// contiguous sections sampled evenly across the document.
    let text: String
    /// True when `text` is a sample rather than the whole document.
    let isSampled: Bool
}

/// Extracts text content from PDF documents using PDFKit.
struct PDFProcessor: ContentProcessor {

    func canProcess(url: URL, contentType: ContentType) -> Bool {
        contentType == .pdf
    }

    func extractContent(from url: URL) async throws -> ExtractedContent {
        let data = try await Self.loadData(from: url)
        return try extractContent(from: data, sourceURL: url)
    }

    /// Loads PDF bytes from a local file or a remote URL.
    nonisolated static func loadData(from url: URL) async throws -> Data {
        if url.isFileURL {
            return try Data(contentsOf: url)
        }
        let (downloaded, _) = try await URLSession.shared.data(from: url)
        return downloaded
    }

    /// Extracts reader text and metadata from PDF bytes that are already loaded.
    func extractContent(from data: Data, sourceURL url: URL) throws -> ExtractedContent {
        guard let pdfDocument = PDFDocument(data: data) else {
            throw ContentProcessorError.extractionFailed("Invalid PDF document")
        }

        // Extract text from pages (cap at 50 pages to avoid excessive processing)
        var fullText = ""
        let pageCount = min(pdfDocument.pageCount, 50)
        for i in 0..<pageCount {
            if let page = pdfDocument.page(at: i), let pageText = page.string {
                fullText += pageText + "\n"
            }
        }

        // Extract metadata
        let attributes = pdfDocument.documentAttributes
        let title = attributes?[PDFDocumentAttribute.titleAttribute] as? String
        let author = attributes?[PDFDocumentAttribute.authorAttribute] as? String

        let wordCount = fullText.split(separator: " ").count

        return ExtractedContent(
            title: title ?? cleanFilename(from: url),
            authorName: author,
            textContent: fullText.isEmpty ? nil : fullText,
            thumbnailURL: nil,
            estimatedReadTime: wordCount > 0 ? max(1, wordCount / 200) : nil,
            contentMimeType: "application/pdf",
            pageCount: pdfDocument.pageCount
        )
    }

    /// Builds the text to summarize from the whole document, not just the
    /// first 50 pages that `extractContent` keeps for the reader.
    ///
    /// If the full text exceeds `characterBudget`, the document is split into
    /// as many contiguous sections as the summary will have pages, and the
    /// start of each section is kept, so every part of the document is
    /// represented. Returns nil if `data` is not a readable PDF.
    func summarySource(
        from data: Data,
        characterBudget: Int = DocumentSummaryPolicy.maxContentCharacters
    ) -> PDFSummarySource? {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else { return nil }

        let pageCount = document.pageCount
        let pageTexts: [String] = (0..<pageCount).map { document.page(at: $0)?.string ?? "" }
        let totalCharacters = pageTexts.reduce(0) { $0 + $1.count }

        if totalCharacters <= characterBudget {
            let text = pageTexts.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return PDFSummarySource(pageCount: pageCount, text: text, isSampled: false)
        }

        let sectionCount = min(
            pageCount,
            DocumentSummaryPolicy.summaryPageCount(forDocumentPages: pageCount) ?? 1
        )
        let sectionBudget = characterBudget / sectionCount
        var sections: [String] = []

        for section in 0..<sectionCount {
            let firstPage = section * pageCount / sectionCount
            let endPage = (section + 1) * pageCount / sectionCount // exclusive
            var sectionText = ""
            var remaining = sectionBudget

            for index in firstPage..<endPage where remaining > 0 {
                let slice = pageTexts[index].prefix(remaining)
                guard !slice.isEmpty else { continue }
                sectionText.append(contentsOf: slice)
                sectionText.append("\n")
                remaining -= slice.count
            }

            guard !sectionText.isEmpty else { continue }
            sections.append("[Pages \(firstPage + 1)-\(endPage) of \(pageCount)]\n\(sectionText)")
        }

        return PDFSummarySource(
            pageCount: pageCount,
            text: sections.joined(separator: "\n"),
            isSampled: true
        )
    }

    /// Generate a thumbnail image from the first page of a PDF.
    func generateThumbnail(from data: Data) -> Data? {
        guard let pdfDocument = PDFDocument(data: data),
              let firstPage = pdfDocument.page(at: 0) else { return nil }

        let thumbnail = firstPage.thumbnail(of: CGSize(width: 600, height: 800), for: .mediaBox)
        return thumbnail.pngData()
    }

    /// Cleans a filename from a URL for use as a fallback title.
    private func cleanFilename(from url: URL) -> String {
        let filename = url.lastPathComponent
        return filename
            .replacingOccurrences(of: ".pdf", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
    }
}
