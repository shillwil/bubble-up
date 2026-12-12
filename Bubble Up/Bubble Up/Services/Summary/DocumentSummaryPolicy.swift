import Foundation

/// Decides when a document gets a paged (book-style) summary and how long
/// that summary is.
nonisolated enum DocumentSummaryPolicy {
    /// Documents shorter than this keep the plain summary + bullets.
    static let minimumDocumentPages = 10

    /// Upper bound on summary pages, matching a full book summary.
    static let maximumSummaryPages = 8

    /// Character budget for the document text sent to the model
    /// (roughly 30k tokens).
    static let maxContentCharacters = 120_000

    /// Number of summary pages for a document with `documentPages` pages, or
    /// nil if the document is too short for a paged summary.
    ///
    /// One summary page per ten document pages, plus one:
    /// 10 pages → 2, 30 → 4, 50 → 6, 70 or more → 8.
    static func summaryPageCount(forDocumentPages documentPages: Int) -> Int? {
        guard documentPages >= minimumDocumentPages else { return nil }
        return min(maximumSummaryPages, documentPages / 10 + 1)
    }
}
