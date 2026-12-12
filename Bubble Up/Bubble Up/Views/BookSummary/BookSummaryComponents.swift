import SwiftUI
import CoreData

// Building blocks shared by the scroll and page-turn layouts of a paged
// summary (book summaries and long PDFs).

// MARK: - Header

/// Cover image, title, author, type label and tags of a book summary.
struct BookSummaryHeader: View {
    @ObservedObject var item: LibraryItem
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Book cover image
            if let thumbnailData = item.thumbnailData,
               let uiImage = UIImage(data: thumbnailData) {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 200)
                    .clipShape(RoundedRectangle(cornerRadius: BubbleUpTheme.cornerRadiusSm))
                    .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 16)
            } else if let thumbnailURL = item.thumbnailURL,
                      let url = URL(string: thumbnailURL) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: BubbleUpTheme.cornerRadiusSm))
                            .shadow(color: .black.opacity(0.15), radius: 8, y: 4)
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 16)
                    }
                }
            }

            Text(item.title ?? "Book Summary")
                .font(.display(32, weight: .bold))
                .foregroundColor(Color.bubbleUpText(for: colorScheme))

            if let author = item.authorName {
                Text(author.uppercased())
                    .font(.metaLabel(13))
                    .tracking(1.5)
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
            }

            Text("BOOK SUMMARY")
                .font(.metaLabel(12))
                .tracking(2)
                .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))

            if !item.tagsArray.isEmpty {
                HStack(spacing: 6) {
                    ForEach(item.tagsArray, id: \.self) { tag in
                        TagPill(label: tag)
                    }
                }
            }
        }
    }
}

// MARK: - Overview

/// Elevator pitch blockquote followed by the overview summary.
/// Emits its parts as siblings so the enclosing stack controls their spacing.
struct BookSummaryOverview: View {
    @ObservedObject var item: LibraryItem
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Elevator pitch as blockquote
        if let firstBullet = item.summaryBulletsArray.first, !firstBullet.isEmpty {
            ArticleBlockquote(text: firstBullet)
        }

        // Full summary
        if let summary = item.summary, !summary.isEmpty {
            Text(summary)
                .font(.bodyText(17))
                .foregroundColor(Color.bubbleUpText(for: colorScheme))
                .lineSpacing(8)
        }
    }
}

// MARK: - Page Content

/// Title and body of one summary page.
struct SummaryPageContent: View {
    enum Style {
        /// One of several pages stacked in the scroll layout.
        case inline
        /// A page on its own in the page-turn layout, with an "n / total" indicator.
        case fullPage(position: Int, total: Int)
    }

    @ObservedObject var page: PagedItem
    var style: Style = .inline
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: isFullPage ? 16 : 8) {
            if case .fullPage(let position, let total) = style {
                Text("\(position) / \(total)")
                    .font(.metaLabel(12))
                    .tracking(2)
                    .foregroundColor(Color.bubbleUpTextMuted(for: colorScheme))
            }

            Text(page.pageTitle ?? (isFullPage ? "Key Idea" : ""))
                .font(.display(isFullPage ? 24 : 20, weight: .bold))
                .foregroundColor(Color.bubbleUpText(for: colorScheme))

            Text(page.content ?? "")
                .font(.bodyText(17))
                .foregroundColor(Color.bubbleUpText(for: colorScheme))
                .lineSpacing(isFullPage ? 8 : 6)
        }
    }

    private var isFullPage: Bool {
        if case .fullPage = style { return true }
        return false
    }
}

// MARK: - Key Ideas Section

/// "Key Ideas" section of the scroll layout: divider, heading, then every page.
/// Emits its parts as siblings so the enclosing stack controls their spacing.
/// Pass `onReadAsPages` to add a quiet control that opens the pages in the
/// page-turn reader.
struct KeyIdeasSection: View {
    let pages: [PagedItem]
    var onReadAsPages: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Divider().padding(.vertical, 8)

        if let onReadAsPages {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                heading

                Spacer(minLength: 0)

                Button(action: onReadAsPages) {
                    HStack(spacing: 6) {
                        Image(systemName: SummaryReadingMode.pageTurn.systemImage)
                        Text("READ AS PAGES")
                            .tracking(1.5)
                    }
                    .font(.metaLabel(12))
                    .foregroundColor(BubbleUpTheme.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Read key ideas as pages")
            }
        } else {
            heading
        }

        ForEach(pages) { page in
            SummaryPageContent(page: page)
                .padding(.vertical, 8)
        }
    }

    private var heading: some View {
        Text("Key Ideas")
            .font(.display(24, weight: .bold))
            .foregroundColor(Color.bubbleUpText(for: colorScheme))
    }
}

// MARK: - Save Button

/// "SAVE & CLOSE" button shown at the end of a freshly generated summary.
struct SaveAndCloseButton: View {
    let isSaved: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(isSaved ? "SAVED TO LIBRARY" : "SAVE & CLOSE")
                .font(.buttonText())
                .tracking(1.5)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(isSaved ? Color.green : BubbleUpTheme.primary)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: BubbleUpTheme.cornerRadiusSm))
                .animation(.easeInOut, value: isSaved)
        }
        .disabled(isSaved)
    }
}
