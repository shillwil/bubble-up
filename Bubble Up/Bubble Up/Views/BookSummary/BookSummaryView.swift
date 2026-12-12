import SwiftUI
import CoreData

/// Displays a generated book summary (short or full mode).
/// Observes Core Data changes so the UI updates when the scheduler writes the summary.
/// Once the summary has pages, the reader can switch between the scroll layout
/// and a page-turn layout from the toolbar; the choice persists across launches.
struct BookSummaryView: View {
    let itemID: UUID
    var showSaveButton: Bool
    var onDone: (() -> Void)?

    @FetchRequest private var items: FetchedResults<LibraryItem>
    @Environment(LibraryItemsRepository.self) private var repository
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SummaryReadingMode.storageKey) private var readingMode: SummaryReadingMode = .scroll
    @State private var showSavedConfirmation = false
    @State private var readingProgress: Double = 0
    @State private var currentPage = 0

    init(itemID: UUID, showSaveButton: Bool = true, onDone: (() -> Void)? = nil) {
        self.itemID = itemID
        self.showSaveButton = showSaveButton
        self.onDone = onDone
        self._items = FetchRequest(
            sortDescriptors: [],
            predicate: NSPredicate(format: "id == %@", itemID as CVarArg)
        )
    }

    private var item: LibraryItem? { items.first }

    /// The scroll / page-turn choice is only offered once there are pages to turn.
    private var offersReadingModes: Bool {
        guard let item else { return false }
        return item.summaryStatusEnum == .completed && !item.orderedPages.isEmpty
    }

    var body: some View {
        Group {
            if let item {
                let pages = item.orderedPages
                let isPageTurn = offersReadingModes && readingMode == .pageTurn
                // In page-turn mode progress is the position within the pages;
                // the cover counts as the first page.
                let pageProgress = SummaryReadingMode.pageProgress(
                    currentPage: currentPage,
                    pageCount: pages.count + 1
                )

                ZStack(alignment: .top) {
                    ReadingProgressBar(progress: isPageTurn ? pageProgress : readingProgress)
                        .zIndex(1)

                    if isPageTurn {
                        pageTurnLayout(for: item, pages: pages)
                    } else {
                        scrollLayout(for: item)
                    }
                }
            } else {
                LoadingStateView("Loading summary")
            }
        }
        .background(Color.bubbleUpBackground(for: colorScheme))
        .toolbar {
            if offersReadingModes {
                ToolbarItem(placement: .topBarTrailing) {
                    readingModeMenu
                }
            }
        }
        .onChange(of: readingMode) { _, _ in
            // The scroll layout starts back at the top after a switch.
            readingProgress = 0
        }
    }

    // MARK: - Reading Mode

    private var readingModeMenu: some View {
        Menu {
            Picker("Reading Mode", selection: $readingMode) {
                ForEach(SummaryReadingMode.allCases, id: \.self) { mode in
                    Label(mode.title, systemImage: mode.systemImage)
                        .tag(mode)
                }
            }
        } label: {
            Image(systemName: readingMode.systemImage)
                .foregroundColor(Color.bubbleUpText(for: colorScheme))
        }
        .accessibilityLabel("Reading mode")
        .accessibilityValue(readingMode.title)
    }

    // MARK: - Scroll Layout

    private func scrollLayout(for item: LibraryItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                BookSummaryHeader(item: item)
                summaryContent(for: item)

                // Save / Done button (shown during generation flow, not when viewing from library)
                if showSaveButton && item.summaryStatusEnum == .completed {
                    SaveAndCloseButton(isSaved: showSavedConfirmation) {
                        saveAndClose()
                    }
                }
            }
            .padding(.horizontal, BubbleUpTheme.paddingHorizontal)
            .padding(.top, 24)
            .padding(.bottom, 60)
        }
        .onScrollGeometryChange(for: Double.self) { geo in
            let contentHeight = geo.contentSize.height - geo.containerSize.height
            return contentHeight > 0 ? geo.contentOffset.y / contentHeight : 0
        } action: { _, newValue in
            readingProgress = min(max(newValue, 0), 1)
        }
    }

    // MARK: - Page-Turn Layout

    /// Cover / overview page first, then one page per key idea. The save
    /// button sits at the end of the last page.
    private func pageTurnLayout(for item: LibraryItem, pages: [PagedItem]) -> some View {
        SummaryPageTurnView(pages: pages, currentPage: $currentPage) {
            BookSummaryHeader(item: item)
            BookSummaryOverview(item: item)
        } lastPageFooter: {
            if showSaveButton {
                SaveAndCloseButton(isSaved: showSavedConfirmation) {
                    saveAndClose()
                }
            }
        }
    }

    // MARK: - Save

    private func saveAndClose() {
        showSavedConfirmation = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if let onDone {
                onDone()
            } else {
                dismiss()
            }
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func summaryContent(for item: LibraryItem) -> some View {
        switch item.summaryStatusEnum {
        case .completed, .skipped:
            // .skipped doesn't occur for book summaries (no URL extraction step),
            // but we route it through the completed renderer defensively so future
            // short-content code paths don't surprise this view.
            BookSummaryOverview(item: item)

            // Pages
            let pages = item.orderedPages
            if !pages.isEmpty {
                KeyIdeasSection(pages: pages)
            }

        case .pending, .generating:
            VStack(spacing: 16) {
                ProgressView()
                    .scaleEffect(1.5)
                    .tint(BubbleUpTheme.textMuted)

                Text("GENERATING SUMMARY")
                    .font(.metaLabel(12))
                    .tracking(2)
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))

                Text("This may take up to 30 seconds")
                    .font(.bodyText(14))
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 80)

        case .failed:
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 32, weight: .light))
                    .foregroundColor(BubbleUpTheme.primary)

                Text("Summary generation failed")
                    .font(.bodyText(15))
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))

                Text("Check your internet connection and try again.")
                    .font(.bodyText(13))
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
                    .multilineTextAlignment(.center)

                Button {
                    repository.retryRequest(for: item)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise")
                        Text("Retry Summary")
                    }
                    .font(.bodyText(15))
                    .foregroundColor(BubbleUpTheme.primary)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 60)
        }
    }
}
