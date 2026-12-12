import SwiftUI

/// Single page of a paged summary in the page-turn layout.
/// Scrolls vertically inside itself so long pages (or large text sizes) never
/// get cut off. `footer` is appended below the page content.
struct BookSummaryPageView<Footer: View>: View {
    @ObservedObject var page: PagedItem
    let position: Int
    let totalPages: Int
    private let footer: Footer

    /// - Parameter position: 1-based position shown in the "n / total"
    ///   indicator. Defaults to the page's stored `pageNumber`.
    init(
        page: PagedItem,
        position: Int? = nil,
        totalPages: Int,
        @ViewBuilder footer: () -> Footer
    ) {
        self._page = ObservedObject(wrappedValue: page)
        self.position = position ?? Int(page.pageNumber)
        self.totalPages = totalPages
        self.footer = footer()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SummaryPageContent(
                    page: page,
                    style: .fullPage(position: position, total: totalPages)
                )

                footer
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, BubbleUpTheme.paddingHorizontal)
            .padding(.top, 24)
            .padding(.bottom, 60)
        }
    }
}

extension BookSummaryPageView where Footer == EmptyView {
    init(page: PagedItem, position: Int? = nil, totalPages: Int) {
        self.init(page: page, position: position, totalPages: totalPages) {
            EmptyView()
        }
    }
}
