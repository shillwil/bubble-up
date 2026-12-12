import Foundation

/// How a paged summary is laid out: one continuous scroll, or one page at a
/// time with a page-curl turn.
enum SummaryReadingMode: String, CaseIterable, Sendable {
    case scroll
    case pageTurn

    /// `@AppStorage` key for the reader's preferred mode.
    static let storageKey = "summaryReadingMode"

    var title: String {
        switch self {
        case .scroll: return "Scroll"
        case .pageTurn: return "Page Turn"
        }
    }

    var systemImage: String {
        switch self {
        case .scroll: return "scroll"
        case .pageTurn: return "book.pages"
        }
    }

    /// Reading progress (0...1) for a position within `pageCount` pages,
    /// reaching 1 on the last page.
    static func pageProgress(currentPage: Int, pageCount: Int) -> Double {
        guard pageCount > 1 else { return pageCount == 1 ? 1 : 0 }
        let page = min(max(currentPage, 0), pageCount - 1)
        return Double(page) / Double(pageCount - 1)
    }
}
