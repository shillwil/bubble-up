import SwiftUI
import CoreData

/// Full-screen page-turn reader for an item's summary pages.
/// Used for long PDFs, whose detail view otherwise scrolls; present it with
/// `.fullScreenCover`.
struct SummaryPagesReaderView: View {
    @ObservedObject var item: LibraryItem
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var currentPage = 0

    var body: some View {
        let pages = item.orderedPages

        NavigationStack {
            VStack(spacing: 0) {
                ReadingProgressBar(
                    progress: SummaryReadingMode.pageProgress(
                        currentPage: currentPage,
                        pageCount: pages.count
                    )
                )

                if pages.isEmpty {
                    Spacer(minLength: 0)
                } else {
                    SummaryPageTurnView(pages: pages, currentPage: $currentPage)
                }
            }
            .background(Color.bubbleUpBackground(for: colorScheme))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("KEY IDEAS")
                        .font(.metaLabel(12))
                        .tracking(2)
                        .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundColor(BubbleUpTheme.primary)
                }
            }
        }
    }
}
