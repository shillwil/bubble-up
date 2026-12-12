import Foundation
import CoreData

/// Manages the queue of pending AI summary requests with retry and backoff.
actor RequestScheduler {
    private let persistenceController: PersistenceController
    private let keychainService: KeychainService
    private var isProcessing = false
    /// Set when `processQueue` is called while a pass is already running.
    private var needsAnotherPass = false
    /// The single scheduled re-run of the queue for the earliest pending backoff.
    private var retryWakeUpTask: Task<Void, Never>?
    var syncEngine: SyncEngine?

    init(persistenceController: PersistenceController, keychainService: KeychainService) {
        self.persistenceController = persistenceController
        self.keychainService = keychainService
    }

    // MARK: - Public API

    func setSyncEngine(_ engine: SyncEngine) {
        self.syncEngine = engine
    }

    /// Resume any pending/interrupted requests on app launch.
    func resumePendingRequests() async {
        let context = persistenceController.newBackgroundContext()

        await context.perform {
            let fetchRequest = PendingRequest.fetchRequest()
            fetchRequest.predicate = NSPredicate(
                format: "status == %@ OR status == %@",
                RequestStatus.inProgress.rawValue,
                RequestStatus.pending.rawValue
            )

            guard let requests = try? context.fetch(fetchRequest) else { return }

            for request in requests where request.statusEnum == .inProgress {
                request.statusEnum = .pending
            }
            try? context.save()
        }

        await processQueue()
    }

    /// Notify the scheduler that a new request was added.
    func notifyNewRequest() async {
        await processQueue()
    }

    /// Process the next batch of pending requests.
    func processQueue() async {
        guard !isProcessing else {
            // The running loop may already be past its last fetch, so ask it
            // for one more pass instead of dropping this notification.
            needsAnotherPass = true
            return
        }
        isProcessing = true
        defer { isProcessing = false }

        let context = persistenceController.newBackgroundContext()

        while true {
            needsAnotherPass = false

            let batch: (requests: [PendingRequestSnapshot], nextRetryAt: Date?) = await context.perform {
                // Requests are updated through other contexts while they run;
                // drop anything cached here so retry dates are read fresh.
                context.refreshAllObjects()

                let fetchRequest = PendingRequest.fetchRequest()
                fetchRequest.predicate = NSPredicate(format: "status == %@", RequestStatus.pending.rawValue)

                guard let pending = try? context.fetch(fetchRequest) else { return ([], nil) }

                let now = Date()

                // Select what is ready before applying the concurrency limit,
                // so requests waiting out a backoff cannot starve the ready
                // ones queued behind them.
                let ready = pending
                    .filter { request in
                        if let nextRetry = request.nextRetryAt {
                            return now >= nextRetry
                        }
                        return true
                    }
                    .sorted { lhs, rhs in
                        let lhsRank = Self.queueRank(of: lhs.priorityEnum)
                        let rhsRank = Self.queueRank(of: rhs.priorityEnum)
                        if lhsRank != rhsRank {
                            return lhsRank < rhsRank
                        }
                        return (lhs.createdAt ?? .distantPast) < (rhs.createdAt ?? .distantPast)
                    }
                    .prefix(Config.maxConcurrentRequests)

                for request in ready {
                    request.statusEnum = .inProgress
                    request.lastAttemptAt = now
                }
                try? context.save()

                let nextRetryAt = pending
                    .compactMap { $0.nextRetryAt }
                    .filter { $0 > now }
                    .min()

                return (ready.compactMap { PendingRequestSnapshot(from: $0) }, nextRetryAt)
            }

            if !batch.requests.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for snapshot in batch.requests {
                        group.addTask {
                            await self.processRequest(snapshot)
                        }
                    }
                }
                continue
            }

            // Nothing is ready. Whatever is still pending is waiting out a
            // backoff, and nothing else re-runs the queue when that expires.
            scheduleRetryWakeUp(at: batch.nextRetryAt)

            if !needsAnotherPass { break }
        }
    }

    /// Schedules the one wake-up that re-runs the queue at `date`, replacing
    /// any earlier one. Pass nil when no pending request is in backoff.
    private func scheduleRetryWakeUp(at date: Date?) {
        retryWakeUpTask?.cancel()
        retryWakeUpTask = nil
        guard let date else { return }

        let delay = max(date.timeIntervalSinceNow, 0)
        retryWakeUpTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            await self?.retryWakeUpDidFire()
        }
    }

    private func retryWakeUpDidFire() async {
        // Cancelled means a newer wake-up replaced this one.
        guard !Task.isCancelled else { return }
        // This task goes on to run the queue itself. Forget it first, so the
        // rescheduling at the end of that run cannot cancel it mid-pass.
        retryWakeUpTask = nil
        await processQueue()
    }

    // MARK: - Request Processing

    private func processRequest(_ snapshot: PendingRequestSnapshot) async {
        let context = persistenceController.newBackgroundContext()

        do {
            if snapshot.requestType == "link_summary" {
                try await processLinkSummary(snapshot, context: context)
            } else if let length = SummaryLength(bookRequestType: snapshot.requestType) {
                try await processBookSummary(snapshot, length: length, context: context)
            } else if snapshot.requestType == "youtube_summary" {
                try await processYouTubeSummary(snapshot, context: context)
            } else if snapshot.requestType == "pdf_summary" {
                try await processPDFSummary(snapshot, context: context)
            }
        } catch {
            print("❌ RequestScheduler error for \(snapshot.requestType) [item: \(snapshot.libraryItemID)]: \(error)")
            if let urlError = error as? URLError {
                print("  URLError code: \(urlError.code.rawValue)")
            }
            await context.perform {
                self.handleRequestFailure(context: context, requestID: snapshot.id, error: error)
            }
        }
    }

    private func processLinkSummary(_ snapshot: PendingRequestSnapshot, context: NSManagedObjectContext) async throws {
        // 1. Get the URL from the library item
        let itemInfo: (url: String?, title: String?, rawContent: String?) = await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
            fetchRequest.fetchLimit = 1
            guard let item = try? context.fetch(fetchRequest).first else { return (nil, nil, nil) }
            return (item.url, item.title, item.rawContent)
        }

        guard let urlString = itemInfo.url, let url = URL(string: urlString) else {
            throw SummaryProviderError.contentTooShort
        }

        // 2. Extract content from the web page if not already cached
        var content = itemInfo.rawContent ?? ""
        var extractedTitle = itemInfo.title
        var didSkipAI = false

        if content.isEmpty {
            let processor = ContentProcessorFactory.processor(for: url)
            let extracted = try await processor.extractContent(from: url)
            content = extracted.textContent ?? ""
            if extractedTitle == LibraryItem.titlePlaceholder || extractedTitle?.isEmpty == true {
                extractedTitle = extracted.title
            }

            // If extraction didn't find a title, leave it as the placeholder so
            // the AI-generated title (or URL fallback) can claim it in
            // writeSummaryResult. Avoid URL-deriving here — a real AI title is
            // better than a hostname.

            // Short-content bypass: memes, one-liners, and image-only tweets/reddit
            // posts shouldn't be summarized — rendering the extracted content verbatim
            // gives a better UX than a one-bullet "summary" or a failure card.
            //
            // But only bypass when we already have a real title. Otherwise we still
            // need the AI call so it can generate a concise title; leaving the item
            // stuck at "Loading..." is worse UX than showing bullets for a tweet.
            let wordCount = content.split { $0.isWhitespace }.count
            let hasRealTitle = extractedTitle != nil
                && extractedTitle != LibraryItem.titlePlaceholder
                && extractedTitle?.isEmpty == false
            let shouldSkipAI = wordCount < Self.shortContentWordThreshold && hasRealTitle

            // Cache the extracted content and metadata back to the item
            await context.perform {
                let fetchRequest = LibraryItem.fetchRequest()
                fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
                fetchRequest.fetchLimit = 1
                if let item = try? context.fetch(fetchRequest).first {
                    item.rawContent = content
                    if let title = extractedTitle, item.title == LibraryItem.titlePlaceholder || item.title?.isEmpty == true {
                        item.title = title
                    }
                    if let author = extracted.authorName, item.authorName?.isEmpty != false {
                        item.authorName = author
                    }
                    if let readTime = extracted.estimatedReadTime {
                        item.estimatedReadTime = Int16(readTime)
                    }
                    if let thumbnailURL = extracted.thumbnailURL {
                        item.thumbnailURL = thumbnailURL.absoluteString
                    }
                    item.contentMimeType = extracted.contentMimeType
                    item.summaryStatusEnum = shouldSkipAI ? .skipped : .generating
                    try? context.save()
                }
            }

            didSkipAI = shouldSkipAI
        }

        // 3. If we bypassed the AI (short content with a real title), mark the
        //    request done and kick off thumbnail download — the reader will
        //    render rawContent directly.
        if didSkipAI {
            await context.perform {
                self.markRequestCompleted(context: context, requestID: snapshot.id)
            }
            await syncEngine?.enqueuePush()
            await downloadSavedThumbnail(for: snapshot.libraryItemID, context: context)
            return
        }

        // 4. Generate summary. For short content that we couldn't bypass (no
        //    real title yet), we still need the AI call — but only to harvest
        //    the title. Bullets that just restate a 35-word tweet are noise.
        let wordsInContent = content.split { $0.isWhitespace }.count
        let titleOnlyRun = wordsInContent < Self.shortContentWordThreshold

        let provider = getSummaryProvider(for: snapshot.requestType)
        let result = try await provider.generateLinkSummary(
            content: content,
            title: extractedTitle,
            url: urlString
        )

        // 5. Write result back. Title-only runs keep status `.skipped` so the
        //    feed card shows the raw body preview rather than AI bullets.
        await context.perform {
            if titleOnlyRun {
                self.writeTitleOnlyResult(
                    context: context,
                    itemID: snapshot.libraryItemID,
                    aiTitle: result.title,
                    fallbackSummary: result.summary
                )
            } else {
                self.writeSummaryResult(
                    context: context,
                    itemID: snapshot.libraryItemID,
                    summary: result.summary,
                    bullets: result.bullets,
                    estimatedReadTime: result.estimatedReadTime,
                    aiTitle: result.title
                )
            }
            self.markRequestCompleted(context: context, requestID: snapshot.id)
        }

        await syncEngine?.enqueuePush()

        // 6. Download thumbnail image for offline use
        await downloadSavedThumbnail(for: snapshot.libraryItemID, context: context)
    }

    /// Content shorter than this (in whitespace-delimited tokens) skips the AI
    /// call and is rendered verbatim. 40 ≈ what a reader can parse at a glance.
    private static let shortContentWordThreshold = 40

    private func downloadSavedThumbnail(for itemID: UUID, context: NSManagedObjectContext) async {
        let savedThumbnailURL: String? = await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
            fetchRequest.fetchLimit = 1
            return try? context.fetch(fetchRequest).first?.thumbnailURL
        }
        if let thumbnailURLString = savedThumbnailURL, let thumbnailURL = URL(string: thumbnailURLString) {
            Task {
                await self.downloadThumbnail(itemID: itemID, from: thumbnailURL)
            }
        }
    }

    private func processBookSummary(
        _ snapshot: PendingRequestSnapshot,
        length: SummaryLength,
        context: NSManagedObjectContext
    ) async throws {
        let itemInfo: (title: String?, author: String?) = await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
            fetchRequest.fetchLimit = 1
            guard let item = try? context.fetch(fetchRequest).first else { return (nil, nil) }
            item.summaryStatusEnum = .generating
            try? context.save()
            return (item.title, item.authorName)
        }

        guard let title = itemInfo.title else {
            throw SummaryProviderError.contentTooShort
        }

        let provider = getSummaryProvider(for: snapshot.requestType)
        let result = try await provider.generateBookSummary(
            title: title,
            author: itemInfo.author,
            length: length
        )

        await context.perform {
            self.writeBookSummaryResult(
                context: context,
                itemID: snapshot.libraryItemID,
                summary: result.summary,
                elevatorPitch: result.elevatorPitch,
                pages: result.pages.map { ($0.title, $0.content) }
            )
            self.markRequestCompleted(context: context, requestID: snapshot.id)
        }

        await syncEngine?.enqueuePush()

        // Fetch book cover image
        Task {
            await self.fetchAndSaveBookCover(
                itemID: snapshot.libraryItemID,
                title: itemInfo.title ?? "",
                author: itemInfo.author
            )
        }
    }

    private func processYouTubeSummary(_ snapshot: PendingRequestSnapshot, context: NSManagedObjectContext) async throws {
        // 1. Get the URL from the library item
        let itemInfo: (url: String?, title: String?) = await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
            fetchRequest.fetchLimit = 1
            guard let item = try? context.fetch(fetchRequest).first else { return (nil, nil) }
            return (item.url, item.title)
        }

        guard let urlString = itemInfo.url, let url = URL(string: urlString) else {
            throw SummaryProviderError.contentTooShort
        }

        // 2. Extract transcript and metadata
        let processor = YouTubeProcessor()
        let extracted = try await processor.extractContent(from: url)

        let transcript = extracted.textContent ?? ""
        let extractedTitle = extracted.title ?? itemInfo.title

        // Cache metadata back to the item
        await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
            fetchRequest.fetchLimit = 1
            if let item = try? context.fetch(fetchRequest).first {
                if let title = extractedTitle, item.title == LibraryItem.titlePlaceholder || item.title?.isEmpty == true {
                    item.title = title
                }
                if let author = extracted.authorName {
                    item.authorName = author
                }
                if let thumbnailURL = extracted.thumbnailURL {
                    item.thumbnailURL = thumbnailURL.absoluteString
                }
                if let readTime = extracted.estimatedReadTime {
                    item.estimatedReadTime = Int16(readTime)
                }
                if !transcript.isEmpty {
                    item.rawContent = transcript
                }
                item.summaryStatusEnum = .generating
                try? context.save()
            }
        }

        // 3. Generate summary from the transcript. No provider is sent the
        // video itself, so a prompt holding only the URL gets a summary
        // guessed from the title. Without a transcript, pass along the
        // metadata we do have and say plainly that it is all there is.
        let provider = getSummaryProvider(for: snapshot.requestType)

        let summaryContent: String
        if !transcript.isEmpty {
            summaryContent = transcript
        } else {
            // With neither a transcript nor a title there is nothing to
            // summarize (the page fetch most likely failed), so retry with
            // backoff rather than store a summary of a bare URL.
            guard let knownTitle = extractedTitle, !knownTitle.isEmpty,
                  knownTitle != LibraryItem.titlePlaceholder else {
                throw SummaryProviderError.contentTooShort
            }

            var lines = [
                "This is a YouTube video. No transcript is available for it, and the video itself cannot be watched or analyzed. The only information available is the metadata below.",
                ""
            ]
            lines.append("Title: \(knownTitle)")
            if let channel = extracted.authorName, !channel.isEmpty {
                lines.append("Channel: \(channel)")
            }
            lines.append("URL: \(urlString)")
            lines.append("")
            lines.append("Summarize only what the title and metadata above support, and state that no transcript was available. Do not invent or guess specifics about what is said or shown in the video.")
            summaryContent = lines.joined(separator: "\n")
        }

        let result = try await provider.generateLinkSummary(
            content: summaryContent,
            title: extractedTitle,
            url: urlString
        )

        // 4. Write result back
        await context.perform {
            self.writeSummaryResult(
                context: context,
                itemID: snapshot.libraryItemID,
                summary: result.summary,
                bullets: result.bullets,
                estimatedReadTime: result.estimatedReadTime,
                aiTitle: result.title
            )
            self.markRequestCompleted(context: context, requestID: snapshot.id)
        }

        await syncEngine?.enqueuePush()

        // 5. Download thumbnail
        if let thumbnailURL = extracted.thumbnailURL {
            Task {
                await self.downloadThumbnail(itemID: snapshot.libraryItemID, from: thumbnailURL)
            }
        }
    }

    private func processPDFSummary(_ snapshot: PendingRequestSnapshot, context: NSManagedObjectContext) async throws {
        // 1. Get the URL or local file path from the library item
        let itemInfo: (url: String?, localFilePath: String?, title: String?, rawContent: String?) = await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
            fetchRequest.fetchLimit = 1
            guard let item = try? context.fetch(fetchRequest).first else { return (nil, nil, nil, nil) }
            return (item.url, item.localFilePath, item.title, item.rawContent)
        }

        // 2. Determine the source URL (remote URL or local file)
        let sourceURL: URL
        if let urlString = itemInfo.url, let url = URL(string: urlString) {
            sourceURL = url
        } else if let localFilePath = itemInfo.localFilePath,
                  let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Config.appGroupIdentifier) {
            sourceURL = containerURL.appendingPathComponent("SharedFiles").appendingPathComponent(localFilePath)
        } else {
            throw SummaryProviderError.contentTooShort
        }

        var content = itemInfo.rawContent ?? ""
        var extractedTitle = itemInfo.title

        // 3. Load the PDF once. Text extraction, the thumbnail, and the paged
        //    summary source below all read from the same bytes.
        let processor = PDFProcessor()
        let pdfData: Data?
        do {
            pdfData = try await PDFProcessor.loadData(from: sourceURL)
        } catch {
            // On a retry the text is already cached, so a failed load only
            // costs the paged summary. Without cached text there is nothing
            // to summarize.
            guard !content.isEmpty else { throw error }
            pdfData = nil
        }

        // 4. Extract content if not already cached
        if content.isEmpty, let pdfData {
            let extracted = try processor.extractContent(from: pdfData, sourceURL: sourceURL)
            content = extracted.textContent ?? ""

            if extractedTitle == LibraryItem.titlePlaceholder || extractedTitle?.isEmpty == true {
                extractedTitle = extracted.title
            }

            // Generate thumbnail from PDF first page
            let thumbnailData = processor.generateThumbnail(from: pdfData)

            // Cache extracted content and metadata
            await context.perform {
                let fetchRequest = LibraryItem.fetchRequest()
                fetchRequest.predicate = NSPredicate(format: "id == %@", snapshot.libraryItemID as CVarArg)
                fetchRequest.fetchLimit = 1
                if let item = try? context.fetch(fetchRequest).first {
                    item.rawContent = content
                    if let title = extractedTitle, item.title == LibraryItem.titlePlaceholder || item.title?.isEmpty == true {
                        item.title = title
                    }
                    if let author = extracted.authorName {
                        item.authorName = author
                    }
                    if let readTime = extracted.estimatedReadTime {
                        item.estimatedReadTime = Int16(readTime)
                    }
                    if let thumbData = thumbnailData {
                        item.thumbnailData = thumbData
                    }
                    item.summaryStatusEnum = .generating
                    try? context.save()
                }
            }
        }

        // For scanned/image-only PDFs, provide minimal context instead of failing
        guard !content.isEmpty || extractedTitle != nil else {
            throw SummaryProviderError.contentTooShort
        }
        if content.isEmpty {
            content = "PDF document titled: \(extractedTitle ?? sourceURL.lastPathComponent). The PDF contains scanned images without extractable text. Please provide a brief description based on the title."
        }

        // 5. Generate summary and write it back. A long document gets a paged
        //    summary whose length grows with the document, on top of the
        //    usual title/summary/bullets; shorter ones keep the plain summary.
        let urlString = itemInfo.url ?? sourceURL.absoluteString
        let provider = getSummaryProvider(for: snapshot.requestType)

        if let pdfData,
           let source = processor.summarySource(from: pdfData),
           let summaryPageCount = DocumentSummaryPolicy.summaryPageCount(forDocumentPages: source.pageCount),
           !source.text.isEmpty {
            let result = try await provider.generateDocumentSummary(
                content: source.text,
                title: extractedTitle,
                url: urlString,
                documentPageCount: source.pageCount,
                summaryPageCount: summaryPageCount
            )

            // A provider may return no pages; writeSummaryResult then stores
            // this exactly like a plain summary. The page count is only
            // requested in the prompt, so cap it here.
            let pages = result.pages
                .prefix(DocumentSummaryPolicy.maximumSummaryPages)
                .map { (title: $0.title, content: $0.content) }

            await context.perform {
                self.writeSummaryResult(
                    context: context,
                    itemID: snapshot.libraryItemID,
                    summary: result.summary,
                    bullets: result.bullets,
                    estimatedReadTime: result.estimatedReadTime,
                    aiTitle: result.title,
                    pages: pages
                )
                self.markRequestCompleted(context: context, requestID: snapshot.id)
            }
        } else {
            let result = try await provider.generateLinkSummary(
                content: content,
                title: extractedTitle,
                url: urlString
            )

            await context.perform {
                self.writeSummaryResult(
                    context: context,
                    itemID: snapshot.libraryItemID,
                    summary: result.summary,
                    bullets: result.bullets,
                    estimatedReadTime: result.estimatedReadTime,
                    aiTitle: result.title
                )
                self.markRequestCompleted(context: context, requestID: snapshot.id)
            }
        }

        await syncEngine?.enqueuePush()
    }

    // MARK: - Provider Selection

    private func getSummaryProvider(for requestType: String) -> SummaryProvider {
        let provider: SummaryProvider
        if let geminiKey = keychainService.get(.geminiAPIKey) {
            provider = GeminiSummaryProvider(apiKey: geminiKey)
        } else if let claudeKey = keychainService.get(.claudeAPIKey) {
            provider = ClaudeSummaryProvider(apiKey: claudeKey)
        } else if let openAIKey = keychainService.get(.openAIAPIKey) {
            provider = OpenAISummaryProvider(apiKey: openAIKey)
        } else {
            // Default: Supabase Edge Functions (F&F)
            provider = SupabaseSummaryProvider()
        }
        print("🤖 [Scheduler] Using provider: \(provider.providerName) for \(requestType)")
        return provider
    }

    // MARK: - Core Data Helpers (called within context.perform)

    /// Queue position for a priority; lower runs first. Ranked explicitly
    /// because the raw strings sort "background" ahead of "userInitiated".
    private nonisolated static func queueRank(of priority: RequestPriority) -> Int {
        switch priority {
        case .userInitiated: return 0
        case .background: return 1
        }
    }

    private nonisolated func writeSummaryResult(
        context: NSManagedObjectContext,
        itemID: UUID,
        summary: String,
        bullets: [String],
        estimatedReadTime: Int?,
        aiTitle: String? = nil,
        pages: [(title: String, content: String)] = []
    ) {
        let fetchRequest = LibraryItem.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
        fetchRequest.fetchLimit = 1
        guard let item = try? context.fetch(fetchRequest).first else { return }

        // If the title is still the placeholder (user didn't provide one and
        // extraction didn't find one), prefer the AI-generated title. If the
        // provider dropped the title field, derive one from the summary so we
        // never land on an ugly URL-derived title when we have better text.
        if item.title == LibraryItem.titlePlaceholder || item.title?.isEmpty == true {
            item.title = Self.resolveTitle(aiTitle: aiTitle, summary: summary, url: item.url)
        }

        item.summary = summary
        item.summaryBulletsArray = bullets
        item.summaryStatusEnum = .completed
        if let readTime = estimatedReadTime {
            item.estimatedReadTime = Int16(readTime)
        }
        item.updatedAt = Date()
        if item.syncStatus == SyncStatus.synced.rawValue {
            item.syncStatus = SyncStatus.pendingUpdate.rawValue
        }

        // Only a paged document summary carries pages. A plain summary
        // leaves whatever pages the item has untouched.
        if !pages.isEmpty {
            replacePages(of: item, with: pages, context: context)
        }
        try? context.save()
    }

    /// Write only a title to the item without storing the AI summary/bullets.
    /// Used for short social posts where a bullet "summary" of the tweet body
    /// would just restate it — but we still want a concise AI-generated title.
    /// Leaves `summaryStatus` as `.skipped` so the feed card renders the raw
    /// body preview (see FeedCardView `.skipped` branch).
    private nonisolated func writeTitleOnlyResult(
        context: NSManagedObjectContext,
        itemID: UUID,
        aiTitle: String?,
        fallbackSummary: String
    ) {
        let fetchRequest = LibraryItem.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
        fetchRequest.fetchLimit = 1
        guard let item = try? context.fetch(fetchRequest).first else { return }

        if item.title == LibraryItem.titlePlaceholder || item.title?.isEmpty == true {
            item.title = Self.resolveTitle(aiTitle: aiTitle, summary: fallbackSummary, url: item.url)
        }
        // Explicitly keep `.skipped` — the bullets / summary text aren't stored.
        item.summaryStatusEnum = .skipped
        item.updatedAt = Date()
        if item.syncStatus == SyncStatus.synced.rawValue {
            item.syncStatus = SyncStatus.pendingUpdate.rawValue
        }
        try? context.save()
    }

    /// Resolution order: AI-provided title → first clause of the summary →
    /// URL-derived hostname. Used by both full and title-only writes so they
    /// share a single source of truth.
    private nonisolated static func resolveTitle(aiTitle: String?, summary: String, url: String?) -> String {
        let trimmedAI = aiTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let ai = trimmedAI, !ai.isEmpty {
            return ai
        }
        if let derived = titleFromSummary(summary), !derived.isEmpty {
            return derived
        }
        if let urlString = url {
            return titleFromURL(urlString)
        }
        return LibraryItem.titlePlaceholder
    }

    /// Extracts a concise, headline-style title from a summary sentence.
    /// Aims for 3-6 words capped at ~40 chars so the fallback reads like a
    /// real title instead of a truncated sentence. This is a safety net for
    /// providers that drop the AI-supplied `title` field.
    private nonisolated static func titleFromSummary(_ summary: String) -> String? {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // First sentence (split on ".", "!", "?")
        let terminators: Set<Character> = [".", "!", "?"]
        let firstSentence = String(trimmed.prefix(while: { !terminators.contains($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let source = firstSentence.isEmpty ? trimmed : firstSentence

        // Drop leading throat-clearing ("The article discusses", "This post is about")
        // so the title leads with content.
        let lowered = source.lowercased()
        let leadsToStrip = [
            "the article discusses ", "this article discusses ",
            "the article is about ", "this article is about ",
            "the post discusses ", "this post discusses ",
            "the post is about ", "this post is about ",
            "the tweet states that ", "the tweet says that ",
            "the author claims that ", "the author reports that ",
            "it is reported that ", "reportedly "
        ]
        var head = source
        for prefix in leadsToStrip where lowered.hasPrefix(prefix) {
            head = String(source.dropFirst(prefix.count))
            break
        }

        // Take 3-6 words, cap at ~40 chars.
        let words = head.split(separator: " ", omittingEmptySubsequences: true)
        guard !words.isEmpty else { return nil }

        var result = ""
        for (idx, word) in words.enumerated() {
            let candidate = result.isEmpty ? String(word) : result + " " + word
            if idx >= 6 || candidate.count > 40 {
                break
            }
            result = candidate
            if idx >= 2, ",;:".contains(word.last ?? " ") {
                result.removeLast() // drop trailing punctuation
                break
            }
        }
        if result.isEmpty { return nil }
        // Add ellipsis if we cut off mid-thought.
        if words.count > result.split(separator: " ").count { result += "…" }
        return result
    }

    private nonisolated func writeBookSummaryResult(
        context: NSManagedObjectContext,
        itemID: UUID,
        summary: String,
        elevatorPitch: String,
        pages: [(title: String, content: String)]
    ) {
        let fetchRequest = LibraryItem.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
        fetchRequest.fetchLimit = 1
        guard let item = try? context.fetch(fetchRequest).first else { return }

        item.summary = summary
        item.summaryBulletsArray = [elevatorPitch]
        item.summaryStatusEnum = .completed
        item.updatedAt = Date()
        if item.syncStatus == SyncStatus.synced.rawValue {
            item.syncStatus = SyncStatus.pendingUpdate.rawValue
        }

        replacePages(of: item, with: pages, context: context)
        try? context.save()
    }

    /// Replaces the item's pages with `pages`, numbered 1...n in order.
    /// The caller saves.
    private nonisolated func replacePages(
        of item: LibraryItem,
        with pages: [(title: String, content: String)],
        context: NSManagedObjectContext
    ) {
        // Delete the pages of an earlier run first, so a regenerated summary
        // never ends up with duplicates. They are fetched rather than read
        // from `item.pages` so the relationship is not mutated while it is
        // being enumerated.
        let existingPagesFetch = PagedItem.fetchRequest()
        existingPagesFetch.predicate = NSPredicate(format: "libraryItem == %@", item)
        if let existingPages = try? context.fetch(existingPagesFetch) {
            for page in existingPages {
                context.delete(page)
            }
        }

        for (index, page) in pages.enumerated() {
            let _ = PagedItem(
                context: context,
                pageNumber: Int16(index + 1),
                pageTitle: page.title,
                content: page.content,
                libraryItem: item
            )
        }
    }

    private nonisolated func markRequestCompleted(context: NSManagedObjectContext, requestID: UUID) {
        let fetchRequest = PendingRequest.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", requestID as CVarArg)
        fetchRequest.fetchLimit = 1
        guard let request = try? context.fetch(fetchRequest).first else { return }
        context.delete(request)
        try? context.save()
    }

    private nonisolated func handleRequestFailure(context: NSManagedObjectContext, requestID: UUID, error: Error) {
        let fetchRequest = PendingRequest.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", requestID as CVarArg)
        fetchRequest.fetchLimit = 1
        guard let request = try? context.fetch(fetchRequest).first else { return }

        request.retryCount += 1
        request.errorMessage = error.localizedDescription

        if request.isExhausted {
            request.statusEnum = .failed

            let itemFetch = LibraryItem.fetchRequest()
            itemFetch.predicate = NSPredicate(format: "id == %@", (request.libraryItemID ?? UUID()) as CVarArg)
            itemFetch.fetchLimit = 1
            if let item = try? context.fetch(itemFetch).first {
                item.summaryStatusEnum = .failed
            }
        } else {
            request.statusEnum = .pending
            request.nextRetryAt = Date().addingTimeInterval(request.backoffDelay)
        }

        try? context.save()
    }
    // MARK: - Book Cover Fetch

    private func fetchAndSaveBookCover(itemID: UUID, title: String, author: String?) async {
        guard let coverURL = await BookCoverService().fetchCoverURL(title: title, author: author) else { return }

        let context = persistenceController.newBackgroundContext()

        // Save the cover URL first for immediate AsyncImage display
        await context.perform {
            let fetchRequest = LibraryItem.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
            fetchRequest.fetchLimit = 1
            if let item = try? context.fetch(fetchRequest).first {
                item.thumbnailURL = coverURL.absoluteString
                try? context.save()
            }
        }

        // Download binary data for offline use
        await self.downloadThumbnail(itemID: itemID, from: coverURL)
    }

    // MARK: - Thumbnail Download

    private func downloadThumbnail(itemID: UUID, from url: URL) async {
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let context = persistenceController.newBackgroundContext()
            await context.perform {
                let fetchRequest = LibraryItem.fetchRequest()
                fetchRequest.predicate = NSPredicate(format: "id == %@", itemID as CVarArg)
                fetchRequest.fetchLimit = 1
                if let item = try? context.fetch(fetchRequest).first {
                    item.thumbnailData = data
                    try? context.save()
                }
            }
        } catch {
            print("Thumbnail download failed: \(error)")
        }
    }

    // MARK: - Title Fallback

    /// Derives a human-readable title from a URL when content extraction fails.
    static func titleFromURL(_ urlString: String) -> String {
        guard let url = URL(string: urlString) else { return urlString }
        let host = url.host?.replacingOccurrences(of: "www.", with: "") ?? ""
        let lastComponent = url.lastPathComponent

        if !lastComponent.isEmpty && lastComponent != "/" {
            // Clean up path component: "great-article-2024" -> "Great Article 2024"
            let cleaned = lastComponent
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .split(separator: " ")
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
            return "\(host) \u{2014} \(cleaned)"
        }
        return host.isEmpty ? urlString : host
    }
}

// MARK: - Snapshot for safe cross-actor transfer

private struct PendingRequestSnapshot: Sendable {
    let id: UUID
    let libraryItemID: UUID
    let requestType: String
    let priority: String

    init?(from request: PendingRequest) {
        guard let id = request.id, let itemID = request.libraryItemID else { return nil }
        self.id = id
        self.libraryItemID = itemID
        self.requestType = request.requestType ?? "link_summary"
        self.priority = request.priority ?? "background"
    }
}
