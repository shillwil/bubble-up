import SwiftUI

/// Page-turn layout of a paged summary: an optional cover page, then one page
/// per `PagedItem`, turned with a page curl.
///
/// `cover` is the content of the first page (omit it to start at the first
/// summary page). `lastPageFooter` is appended to the final page.
///
/// Pages are hosted outside the surrounding SwiftUI hierarchy (see
/// `PageCurlView`), so `cover` and `lastPageFooter` must not rely on custom
/// environment values or objects.
struct SummaryPageTurnView<Cover: View, LastPageFooter: View>: View {
    let pages: [PagedItem]
    @Binding var currentPage: Int
    private let cover: Cover
    private let lastPageFooter: LastPageFooter

    init(
        pages: [PagedItem],
        currentPage: Binding<Int>,
        @ViewBuilder cover: () -> Cover,
        @ViewBuilder lastPageFooter: () -> LastPageFooter
    ) {
        self.pages = pages
        self._currentPage = currentPage
        self.cover = cover()
        self.lastPageFooter = lastPageFooter()
    }

    private var hasCover: Bool { Cover.self != EmptyView.self }

    /// Number of turnable pages, including the cover.
    private var pageCount: Int { pages.count + (hasCover ? 1 : 0) }

    var body: some View {
        PageCurlView(pageCount: pageCount, currentPage: $currentPage) { index in
            pageView(at: index)
        }
        // Let the paper run under the tab bar / home indicator; each page's
        // own scroll view keeps its content clear of them.
        .ignoresSafeArea(.container, edges: .bottom)
    }

    // MARK: - Pages

    @ViewBuilder
    private func pageView(at index: Int) -> some View {
        let pageIndex = hasCover ? index - 1 : index

        if hasCover && index == 0 {
            coverPage
        } else if pages.indices.contains(pageIndex) {
            BookSummaryPageView(
                page: pages[pageIndex],
                position: pageIndex + 1,
                totalPages: pages.count
            ) {
                if pageIndex == pages.count - 1 {
                    lastPageFooter
                }
            }
        }
    }

    private var coverPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                cover

                if !pages.isEmpty {
                    TurnPageHint(pageCount: pages.count)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, BubbleUpTheme.paddingHorizontal)
            .padding(.top, 24)
            .padding(.bottom, 60)
        }
    }
}

/// Quiet pointer on the cover page to the pages that follow it.
/// A view of its own so it reads the color scheme from inside the hosted page.
private struct TurnPageHint: View {
    let pageCount: Int
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 8) {
            Text(pageCount == 1 ? "1 KEY IDEA" : "\(pageCount) KEY IDEAS")
                .tracking(2)
            Image(systemName: "chevron.forward")
        }
        .font(.metaLabel(12))
        .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.top, 8)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Swipe to turn the page")
    }
}

extension SummaryPageTurnView where Cover == EmptyView, LastPageFooter == EmptyView {
    /// Pages only: no cover page and nothing after the last page.
    init(pages: [PagedItem], currentPage: Binding<Int>) {
        self.init(pages: pages, currentPage: currentPage) {
            EmptyView()
        } lastPageFooter: {
            EmptyView()
        }
    }
}
