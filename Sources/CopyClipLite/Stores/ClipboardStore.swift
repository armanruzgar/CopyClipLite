import AppKit
import Combine
import Foundation

struct ClipboardStoreClock: Sendable {
    var now: @Sendable () -> Date
    var sleep: @Sendable (UInt64) async throws -> Void

    static let live = ClipboardStoreClock(
        now: { Date() },
        sleep: { try await Task.sleep(nanoseconds: $0) }
    )
}

@MainActor
final class ClipboardStore: ObservableObject {
    /// Content deleted while a pasteboard read was in flight; the read must not bring it back.
    private struct CaptureDiscard {
        var texts: Set<String> = []
        var imageHashes: Set<String> = []
        var linkURLs: Set<URL> = []

        func discards(_ outcome: ClipboardImageCaptureOutcome) -> Bool {
            switch outcome {
            case let .processed(image, _):
                return image.contentHash.map(imageHashes.contains) ?? false
            case let .failed(_, request):
                if let fileURL = request.candidate.fileURL {
                    return linkURLs.contains(fileURL)
                }
                return request.associatedText.map { texts.contains($0.text) } ?? false
            }
        }
    }

    private enum DefaultsKey {
        static let historyLimit = "historyLimit"
        static let retentionPolicy = "retentionPolicy"
        static let keepPinnedOnClear = "keepPinnedOnClear"
        static let clearUnpinnedOnQuit = "clearUnpinnedOnQuit"
        static let quitCleanupPending = "quitCleanupPending"
        static let monitoringEnabled = "monitoringEnabled"
        static let monitoringPausedUntil = "monitoringPausedUntil"
        static let directPasteEnabled = "directPasteEnabled"
    }

    private static let defaultHistoryLimit = 50
    private static let pollInterval: TimeInterval = 0.5
    private static let pruneInterval: TimeInterval = 15 * 60
    private static let backupCleanupErrorMessage =
        "Clipboard backups could not be deleted. Check the Data section in Settings."
    static let imageCleanupErrorMessage =
        "Some image files could not be deleted and remain on disk. Retry image cleanup in Settings → Data."
    /// Forces the next poll to read the pasteboard again; real change counts are never negative.
    private static let unreadChangeCount = -1
    /// How many further polls look at a pasteboard that was empty when it was first read.
    private static let maximumEmptyReadRetries = 4

    private var historyPolicy: ClipboardHistoryPolicy {
        ClipboardHistoryPolicy(
            unpinnedLimit: historyLimit,
            retentionPolicy: retentionPolicy
        )
    }

    @Published private(set) var items: [ClipboardItem]
    @Published private(set) var historyLimit: Int
    @Published private(set) var retentionPolicy: ClipboardRetentionPolicy
    @Published var keepPinnedOnClear: Bool {
        didSet {
            defaults.set(keepPinnedOnClear, forKey: DefaultsKey.keepPinnedOnClear)
        }
    }
    @Published var clearUnpinnedOnQuit: Bool {
        didSet {
            defaults.set(clearUnpinnedOnQuit, forKey: DefaultsKey.clearUnpinnedOnQuit)
            Self.setQuitCleanupPending(clearUnpinnedOnQuit, defaults: defaults)
        }
    }
    @Published var directPasteEnabled: Bool {
        didSet {
            defaults.set(directPasteEnabled, forKey: DefaultsKey.directPasteEnabled)
        }
    }
    @Published private(set) var isMonitoringEnabled: Bool {
        didSet {
            defaults.set(isMonitoringEnabled, forKey: DefaultsKey.monitoringEnabled)
            if isMonitoringEnabled {
                lastPasteboardChangeCount = pasteboard.changeCount
                startMonitoring()
            } else {
                stopMonitoring()
            }
        }
    }
    @Published private(set) var monitoringPausedUntil: Date?
    @Published private(set) var ignoredApplications: [ClipboardSourceApplication]
    @Published private(set) var lastCopiedID: ClipboardItem.ID?
    @Published private(set) var storageErrorMessage: String?
    @Published private(set) var captureWarning: String?
    @Published private(set) var pasteboardWriteWarning: String?
    @Published private(set) var backupInventory: ClipboardBackupInventory
    @Published private(set) var imageCleanupPending: Bool
    private let pasteboard: any ClipboardStorePasteboard
    private let storage: any ClipboardStoreRepository
    private let defaults: UserDefaults
    private let ignoredApplicationStore: ClipboardIgnoredApplicationStore
    private let sourceApplicationProvider: () -> ClipboardSourceApplication?
    private let usesWorkspaceSourceTracking: Bool
    private var lastPasteboardChangeCount: Int
    private var emptyRead: (changeCount: Int, retries: Int)?
    private var lastActiveApplication: ClipboardSourceApplication?
    /// The history file could not be read, so nothing is saved over it.
    @Published private(set) var persistenceBlockedByLoadFailure: Bool
    private var persistenceLoadFailureMessage: String?
    private var loadRecoveryMessage: String?
    private var owesQuitCleanup = false
    nonisolated(unsafe) private var workspaceActivationObserver: NotificationObserverToken?
    private var clearCopiedIndicatorTask: Task<Void, Never>?
    private let persistenceCoordinator: ClipboardPersistenceCoordinator
    private let imageCaptureQueue: ClipboardImageCaptureQueue
    private let captureReadQueue: ClipboardCaptureReadQueue?
    private var pendingCaptureReads: [UInt64: CaptureDiscard] = [:]
    private var nextCaptureReadID: UInt64 = 0
    private let pasteboardWriter: any ClipboardPasteboardWriting
    private let dragProviderFactory: ClipboardDragProviderFactory
    private let transferCoordinator: ClipboardStoreTransferCoordinator
    private let clock: ClipboardStoreClock
    private let monitoringSchedule: ClipboardMonitoringSchedule
    private var thumbnailCache = ClipboardThumbnailCache()
    private let thumbnailLoader: @Sendable (ClipboardItem) -> ClipboardThumbnailResult?
    private var transferObservation: AnyCancellable? = nil
    private var exportLimitWarningMessage: String?

    var isTransferBusy: Bool { transferCoordinator.isBusy }
    var transferProgressText: String? { transferCoordinator.progressText }
    var pasteboardChangeCount: Int { pasteboard.changeCount }

    var storageLocation: URL {
        storage.fileURL
    }

    var backupLocation: URL {
        storage.fileURL.deletingLastPathComponent()
    }

    func cachedThumbnailData(for item: ClipboardItem) -> Data? {
        switch thumbnailCache.lookup(for: item, now: clock.now()) {
        case let .data(data):
            return data
        case .unavailable:
            return nil
        case let .load(load):
            let thumbnailLoader = thumbnailLoader
            let expectedContentHash = item.image?.contentHash
            let expectedFileName = item.image?.fileName
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .utility) {
                    thumbnailLoader(item)
                }.value
                guard let self else { return }
                // A save scheduled now would hold pre-import items and could land after the commit.
                guard !self.isTransferBusy else {
                    self.thumbnailCache.finishLoading(
                        id: item.id,
                        load: load,
                        data: nil,
                        now: self.clock.now()
                    )
                    return
                }
                guard let result,
                      let itemIndex = self.items.firstIndex(where: { $0.id == item.id }),
                      self.items[itemIndex].image?.contentHash == expectedContentHash,
                      self.items[itemIndex].image?.fileName == expectedFileName else {
                    self.thumbnailCache.finishLoading(
                        id: item.id,
                        load: load,
                        data: nil,
                        now: self.clock.now()
                    )
                    if result != nil {
                        self.persist()
                    }
                    return
                }
                if self.items[itemIndex].image?.thumbnailFileName != result.fileName {
                    self.items[itemIndex].image?.thumbnailFileName = result.fileName
                    self.items[itemIndex].image?.thumbnailData = nil
                    self.persist()
                }
                self.thumbnailCache.finishLoading(
                    id: item.id,
                    load: load,
                    data: result.data,
                    now: self.clock.now()
                )
                self.objectWillChange.send()
            }
        }
        return nil
    }

    var historySummaryText: String {
        let pinnedCount = items.filter(\.isPinned).count
        let unpinnedText = "\(shortHistorySummaryText) unpinned"
        return pinnedCount > 0 ? "\(unpinnedText) + \(pinnedCount) pinned" : unpinnedText
    }

    /// How full the history is, for where the whole summary does not fit.
    var shortHistorySummaryText: String {
        "\(items.filter { !$0.isPinned }.count)/\(historyLimit)"
    }

    var monitoringStatusText: String {
        ClipboardMonitoringPreferences.statusText(
            isEnabled: isMonitoringEnabled,
            pausedUntil: monitoringPausedUntil,
            now: clock.now()
        )
    }

    init(
        pasteboard: any ClipboardStorePasteboard = NSPasteboard.general,
        storage: any ClipboardStoreRepository = ClipboardStorage(),
        defaults: UserDefaults = .standard,
        sourceApplicationProvider: (() -> ClipboardSourceApplication?)? = nil,
        imageProcessor: any ClipboardImageProcessing = ClipboardImageProcessingService(),
        pasteboardWriter: (any ClipboardPasteboardWriting)? = nil,
        thumbnailLoader: (@Sendable (ClipboardItem) -> ClipboardThumbnailResult?)? = nil,
        clock: ClipboardStoreClock = .live,
        captureExecution: ClipboardCaptureExecution? = nil,
        persistenceQueue: DispatchQueue? = nil,
        scheduleDelayedSave: (@Sendable (DispatchWorkItem) -> Void)? = nil,
        dragStagingDirectory: URL
    ) {
        let loadResult = storage.loadResult()
        let ignoredApplicationStore = ClipboardIgnoredApplicationStore(defaults: defaults)
        ClipboardDefaultExclusionsSeeder.seedIfNeeded(
            defaults: defaults,
            store: ignoredApplicationStore
        )
        self.pasteboard = pasteboard
        self.storage = storage
        self.defaults = defaults
        self.ignoredApplicationStore = ignoredApplicationStore
        self.imageCaptureQueue = ClipboardImageCaptureQueue(processor: imageProcessor)
        self.pasteboardWriter = pasteboardWriter ?? SystemClipboardPasteboardWriter(
            pasteboard: pasteboard
        )
        self.dragProviderFactory = ClipboardDragProviderFactory(
            imageReader: storage,
            stagingDirectory: dragStagingDirectory
        )
        let persistenceCoordinator = persistenceQueue.map {
            ClipboardPersistenceCoordinator(
                storage: storage,
                queue: $0,
                scheduleDelayedSave: scheduleDelayedSave
            )
        } ?? ClipboardPersistenceCoordinator(
            storage: storage,
            scheduleDelayedSave: scheduleDelayedSave
        )
        self.persistenceCoordinator = persistenceCoordinator
        self.transferCoordinator = ClipboardStoreTransferCoordinator(
            transferService: ClipboardTransferService(storage: storage),
            persistenceCoordinator: persistenceCoordinator
        )
        self.clock = clock
        self.monitoringSchedule = ClipboardMonitoringSchedule(clock: clock)
        self.thumbnailLoader = thumbnailLoader ?? { storage.thumbnailDataRepairingIfNeeded(for: $0) }
        self.backupInventory = (try? storage.backupInventory()) ?? .empty
        self.imageCleanupPending = storage.imageCleanupPending
        let usesSystemPasteboard = pasteboard is NSPasteboard
        switch captureExecution ?? (usesSystemPasteboard ? .background : .inline) {
        case .inline:
            self.captureReadQueue = nil
        case .background:
            self.captureReadQueue = ClipboardCaptureReadQueue(pasteboard: pasteboard)
        }
        self.sourceApplicationProvider = sourceApplicationProvider
            ?? (usesSystemPasteboard ? ClipboardSourceApplication.frontmost : { nil })
        self.usesWorkspaceSourceTracking = sourceApplicationProvider == nil && usesSystemPasteboard
        self.lastActiveApplication = usesWorkspaceSourceTracking
            ? ClipboardSourceApplication.frontmost()
            : nil
        switch loadResult {
        case let .success(loadedItems):
            self.items = loadedItems.sorted { $0.lastCopiedAt > $1.lastCopiedAt }
            self.storageErrorMessage = storage.imageCleanupPending ? Self.imageCleanupErrorMessage : nil
            self.persistenceBlockedByLoadFailure = false
            self.persistenceLoadFailureMessage = nil
        case let .failure(error):
            self.items = []
            self.storageErrorMessage = error.localizedDescription
            if case .invalidHistory(backupFileName: .some) = error {
                // The damaged file was quarantined and storage accepts writes again.
                self.persistenceBlockedByLoadFailure = false
                self.persistenceLoadFailureMessage = nil
                self.loadRecoveryMessage = error.localizedDescription
            } else {
                self.persistenceBlockedByLoadFailure = true
                self.persistenceLoadFailureMessage = error.localizedDescription
            }
        }
        self.captureWarning = nil
        let storedHistoryLimit = defaults.object(forKey: DefaultsKey.historyLimit) as? Int
            ?? Self.defaultHistoryLimit
        let normalizedHistoryLimit = min(max(storedHistoryLimit, 10), 200)
        self.historyLimit = normalizedHistoryLimit
        if storedHistoryLimit != normalizedHistoryLimit {
            defaults.set(normalizedHistoryLimit, forKey: DefaultsKey.historyLimit)
        }
        self.retentionPolicy = defaults.string(forKey: DefaultsKey.retentionPolicy)
            .flatMap(ClipboardRetentionPolicy.init(rawValue:))
            ?? .sevenDays
        self.keepPinnedOnClear = defaults.object(forKey: DefaultsKey.keepPinnedOnClear) as? Bool
            ?? true
        self.clearUnpinnedOnQuit = defaults.object(forKey: DefaultsKey.clearUnpinnedOnQuit) as? Bool
            ?? false
        self.directPasteEnabled = defaults.object(forKey: DefaultsKey.directPasteEnabled) as? Bool
            ?? false
        self.ignoredApplications = ignoredApplicationStore.load()
        let monitoringState = ClipboardMonitoringPreferences.initialState(
            defaults: defaults,
            now: clock.now()
        )
        self.monitoringPausedUntil = monitoringState.pausedUntil
        self.isMonitoringEnabled = monitoringState.isEnabled
        self.lastPasteboardChangeCount = pasteboard.changeCount
        self.transferObservation = transferCoordinator.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }

        if clearUnpinnedOnQuit {
            if defaults.bool(forKey: DefaultsKey.quitCleanupPending) {
                completeInterruptedQuitCleanup()
            }
            Self.setQuitCleanupPending(true, defaults: defaults)
        }

        let oldItems = items
        pruneHistory()
        if items != oldItems {
            persist()
        }
        if isMonitoringEnabled {
            startMonitoring()
        }
        scheduleMonitoringResumeIfNeeded()
        startPeriodicPruning()
        installWorkspaceSourceTrackingIfNeeded()
    }

    deinit {
        clearCopiedIndicatorTask?.cancel()
        persistenceCoordinator.invalidateScheduledSave()
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver.value)
        }
    }

    func visibleItems(matching query: String, filter: ClipboardContentFilter = .all) -> [ClipboardItem] {
        let filteredItems = items.filter { filter.matches($0) }
        let searchQuery = ClipboardSearchQuery(query)
        return filteredItems.filter(searchQuery.matches)
    }

    func setHistoryLimit(_ limit: Int) {
        guard !isTransferBusy else { return }
        let normalizedLimit = min(max(limit, 10), 200)
        guard normalizedLimit != historyLimit else { return }
        historyLimit = normalizedLimit
        defaults.set(historyLimit, forKey: DefaultsKey.historyLimit)
        pruneHistory()
        persist()
    }

    func setRetentionPolicy(_ policy: ClipboardRetentionPolicy) {
        guard !isTransferBusy, policy != retentionPolicy else { return }
        retentionPolicy = policy
        defaults.set(retentionPolicy.rawValue, forKey: DefaultsKey.retentionPolicy)
        pruneHistory()
        persist()
    }

    func prospectiveDeletionCount(
        historyLimit proposedHistoryLimit: Int? = nil,
        retentionPolicy proposedRetentionPolicy: ClipboardRetentionPolicy? = nil,
        now: Date? = nil
    ) -> Int {
        let proposedPolicy = ClipboardHistoryPolicy(
            unpinnedLimit: min(max(proposedHistoryLimit ?? historyLimit, 10), 200),
            retentionPolicy: proposedRetentionPolicy ?? retentionPolicy
        )
        let result = ClipboardHistoryRules.applyingPolicy(
            to: items,
            policy: proposedPolicy,
            now: now ?? clock.now()
        )
        return result.expiredCount + result.overLimitCount
    }

    func setMonitoringEnabled(_ enabled: Bool) {
        clearMonitoringPause()
        if !enabled {
            invalidatePendingImageCaptures()
        }
        isMonitoringEnabled = enabled
    }

    func pauseMonitoring(for duration: ClipboardPauseDuration) {
        let until = duration.resumeDate(from: clock.now())
        monitoringPausedUntil = until
        defaults.set(until, forKey: DefaultsKey.monitoringPausedUntil)
        invalidatePendingImageCaptures()
        isMonitoringEnabled = false
        scheduleMonitoringResumeIfNeeded()
    }

    func addIgnoredApplication(_ application: ClipboardSourceApplication) {
        if let ownBundleIdentifier = Bundle.main.bundleIdentifier,
           application.bundleIdentifier == ownBundleIdentifier {
            return
        }

        guard !ignoredApplications.contains(where: { $0.bundleIdentifier == application.bundleIdentifier }) else {
            return
        }

        ignoredApplications.append(application)
        ignoredApplications.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        imageCaptureQueue.discardRequests {
            $0.sourceApplication?.bundleIdentifier == application.bundleIdentifier
        }
        persistIgnoredApplications()
    }

    func removeIgnoredApplication(_ application: ClipboardSourceApplication) {
        ignoredApplications.removeAll { $0.bundleIdentifier == application.bundleIdentifier }
        persistIgnoredApplications()
    }

    func isApplicationIgnored(_ application: ClipboardSourceApplication?) -> Bool {
        guard let application else {
            return false
        }

        return ignoredApplications.contains { $0.bundleIdentifier == application.bundleIdentifier }
    }

    func exportHistoryAsync(to url: URL) async throws {
        try await transferCoordinator.export(items, to: url)
    }

    /// The app's own backups are read from disk, where the import limits do not apply.
    func isOwnBackup(_ url: URL) -> Bool {
        func location(_ url: URL) -> URL {
            ((url as NSURL).filePathURL ?? url).resolvingSymlinksInPath().standardizedFileURL
        }
        return backupInventory.urls.map(location).contains(location(url))
    }

    func prepareImport(from url: URL) async throws -> ClipboardImportArtifact {
        try await transferCoordinator.prepareImport(from: url)
    }

    func prepareImport(
        data: Data,
        sourceFileName: String
    ) async throws -> ClipboardImportArtifact {
        try await transferCoordinator.prepareImport(
            data: data,
            sourceFileName: sourceFileName
        )
    }

    func dragItemProvider(for item: ClipboardItem) -> NSItemProvider {
        dragProviderFactory.provider(for: item)
    }

    func importProjection(
        for artifact: ClipboardImportArtifact,
        strategy: ClipboardImportStrategy,
        now: Date? = nil
    ) -> ClipboardImportProjection {
        importPlan(for: artifact, now: now).projection(for: strategy)
    }

    func importPlan(
        for artifact: ClipboardImportArtifact,
        now: Date? = nil
    ) -> ClipboardImportPlan {
        ClipboardImportPlanner.plan(
            artifact: artifact,
            currentItems: items,
            policy: historyPolicy,
            now: now ?? clock.now()
        )
    }

    @discardableResult
    func importHistory(
        artifact: ClipboardImportArtifact,
        strategy: ClipboardImportStrategy
    ) async throws -> ClipboardImportCommit {
        try await importHistory(
            plan: importPlan(for: artifact),
            strategy: strategy
        )
    }

    @discardableResult
    func importHistory(
        plan: ClipboardImportPlan,
        strategy: ClipboardImportStrategy
    ) async throws -> ClipboardImportCommit {
        guard items == plan.currentItems,
              historyLimit == plan.historyLimit,
              retentionPolicy == plan.retentionPolicy else {
            throw ClipboardStorageError.importPlanExpired
        }

        invalidatePendingImageCaptures()
        invalidatePendingPersist()
        stopMonitoring()
        defer {
            if isMonitoringEnabled {
                startMonitoring()
            }
        }

        defer { refreshBackupInventory() }
        let commit = try await transferCoordinator.commitImport(
            plan: plan,
            strategy: strategy
        )
        invalidatePendingPersist()
        items = commit.items
        thumbnailCache = ClipboardThumbnailCache()
        clearExportLimitWarningIfResolved()
        persistenceBlockedByLoadFailure = false
        persistenceLoadFailureMessage = nil
        loadRecoveryMessage = nil
        refreshImageCleanupStatus()
        return commit
    }

    @discardableResult
    func copy(_ item: ClipboardItem) -> Bool {
        copy(item, includingRichText: true)
    }

    @discardableResult
    func copyWithoutFormatting(_ item: ClipboardItem) -> Bool {
        guard item.contentKind == .text else { return false }
        return copy(item, includingRichText: false)
    }

    @discardableResult
    private func copy(
        _ item: ClipboardItem,
        includingRichText: Bool
    ) -> Bool {
        guard !isTransferBusy else {
            return false
        }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return false
        }

        let imageData: Data?
        if item.contentKind == .image {
            guard let storedImageData = storage.imageData(for: item) else {
                storageErrorMessage = "This image is missing from local storage and was not copied."
                return false
            }
            imageData = storedImageData
        } else {
            imageData = nil
        }

        guard let request = ClipboardPasteboardWriteRequest.copying(
            item,
            imageData: imageData,
            includingRichText: includingRichText
        ) else {
            storageErrorMessage = "The clip could not be written to the system clipboard."
            return false
        }
        let writeResult = pasteboardWriter.write(request)
        guard writeResult.wroteRequiredRepresentations else {
            storageErrorMessage = "The clip could not be written to the system clipboard."
            return false
        }
        if case let .degraded(optionalTypes) = writeResult {
            pasteboardWriteWarning = "The clip was copied without optional formats: \(optionalTypes.joined(separator: ", "))."
        } else {
            pasteboardWriteWarning = nil
        }
        clearTransientStorageError()

        var updated = items.remove(at: index)
        updated.lastCopiedAt = clock.now()
        updated.copyCount += 1
        items.insert(updated, at: 0)

        lastPasteboardChangeCount = pasteboard.changeCount
        lastCopiedID = updated.id

        pruneHistory()
        persist()
        clearCopiedIndicator(after: updated.id)
        return true
    }

    func copyWithTransformation(_ item: ClipboardItem, transformation: TextTransformation) {
        guard !isTransferBusy else { return }
        let transformedText = transformation.applied(to: item.text)
        guard !transformedText.isEmpty else {
            return
        }
        guard transformedText.count <= ClipboardStorage.maximumImportedTextCharacters else {
            captureWarning = "A text clip was skipped because it exceeds 20,000 characters."
            return
        }

        let result = pasteboardWriter.write(.plainText(transformedText))
        guard result.wroteRequiredRepresentations else {
            storageErrorMessage = "The transformed clip could not be written to the system clipboard."
            return
        }
        clearTransientStorageError()
        lastPasteboardChangeCount = pasteboard.changeCount

        if let existingIndex = items.firstIndex(where: {
            $0.contentKind == .text && $0.text == transformedText
        }) {
            var existing = items.remove(at: existingIndex)
            existing.lastCopiedAt = clock.now()
            existing.copyCount += 1
            existing.sourceApplication = item.sourceApplication ?? existing.sourceApplication
            items.insert(existing, at: 0)
        } else {
            let now = clock.now()
            items.insert(
                ClipboardItem(
                    text: transformedText,
                    createdAt: now,
                    lastCopiedAt: now,
                    sourceApplication: item.sourceApplication
                ),
                at: 0
            )
        }

        pruneHistory()
        persist()

        if let recordedItem = items.first, recordedItem.text == transformedText {
            lastCopiedID = recordedItem.id
            clearCopiedIndicator(after: recordedItem.id)
        }
    }

    func togglePin(_ item: ClipboardItem) {
        guard !isTransferBusy else { return }
        guard let index = items.firstIndex(where: { $0.id == item.id }) else {
            return
        }

        setPinned(!items[index].isPinned, ids: [item.id])
    }

    func setPinned(_ isPinned: Bool, ids: Set<ClipboardItem.ID>) {
        guard !isTransferBusy else { return }
        let matchingIndices = items.indices.filter { ids.contains(items[$0].id) }
        guard matchingIndices.contains(where: { items[$0].isPinned != isPinned }) else {
            return
        }
        for index in matchingIndices {
            items[index].isPinned = isPinned
        }
        pruneHistory()
        persist()
        if isPinned, items.count > ClipboardStorage.maximumImportedItems {
            let warning = "History cannot be exported: "
                + ClipboardTransferCodec.itemLimitExceededReason(itemCount: items.count)
            exportLimitWarningMessage = warning
            captureWarning = warning
        }
    }

    func unpinAll() {
        guard !isTransferBusy, items.contains(where: \.isPinned) else { return }
        for index in items.indices {
            items[index].isPinned = false
        }
        pruneHistory()
        persist()
    }

    func prospectiveUnpinAllDeletionCount(now: Date? = nil) -> Int {
        let unpinnedItems = items.map { item in
            var item = item
            item.isPinned = false
            return item
        }
        let result = ClipboardHistoryRules.applyingPolicy(
            to: unpinnedItems,
            policy: historyPolicy,
            now: now ?? clock.now()
        )
        return result.expiredCount + result.overLimitCount
    }

    @discardableResult
    func delete(_ item: ClipboardItem) async -> Bool {
        await delete(ids: [item.id])
    }

    @discardableResult
    func delete(ids: Set<ClipboardItem.ID>) async -> Bool {
        guard !isTransferBusy else { return false }
        let removedItems = items.filter { ids.contains($0.id) }
        let removedIDs = Set(removedItems.map(\.id))
        guard !removedIDs.isEmpty else { return false }
        let removedImageHashes = Set(removedItems.compactMap { $0.image?.contentHash })
        let removedTexts = Set(removedItems.filter { $0.contentKind == .text }.map(\.text))
        let removed = CaptureDiscard(
            texts: removedTexts,
            imageHashes: removedImageHashes,
            linkURLs: Set(removedItems.compactMap(\.linkURL))
        )
        imageCaptureQueue.discardOutcomes(where: removed.discards)
        for id in pendingCaptureReads.keys {
            pendingCaptureReads[id]?.texts.formUnion(removed.texts)
            pendingCaptureReads[id]?.imageHashes.formUnion(removed.imageHashes)
            pendingCaptureReads[id]?.linkURLs.formUnion(removed.linkURLs)
        }
        items.removeAll { removedIDs.contains($0.id) }
        thumbnailCache.invalidate(ids: removedIDs)
        clearExportLimitWarningIfResolved()
        let saved = await flushPendingPersist()
        return saved && !imageCleanupPending
    }

    @discardableResult
    func clearHistory() async -> Bool {
        guard !isTransferBusy else { return false }
        invalidatePendingImageCaptures()
        let previousIDs = Set(items.map(\.id))
        if keepPinnedOnClear {
            items.removeAll { !$0.isPinned }
        } else {
            items.removeAll()
        }

        thumbnailCache.invalidate(ids: previousIDs.subtracting(items.map(\.id)))
        clearExportLimitWarningIfResolved()
        guard await flushPendingPersist() else {
            return false
        }
        let purgedBackups = await purgeBackupsReportingFailureAsync()
        return purgedBackups && !imageCleanupPending
    }

    private func startMonitoring() {
        guard isMonitoringEnabled else { return }
        monitoringSchedule.startPolling(interval: Self.pollInterval) { [weak self] in
            self?.pollPasteboardForChanges()
        }
    }

    private func stopMonitoring() {
        monitoringSchedule.stopPolling()
    }

    private func startPeriodicPruning() {
        monitoringSchedule.startPruning(interval: Self.pruneInterval) { [weak self] in
            self?.pruneHistoryAndPersistIfNeeded()
        }
    }

    func pollPasteboardForChanges(sourceApplicationOverride: ClipboardSourceApplication? = nil) {
        guard isMonitoringEnabled, !isTransferBusy else {
            return
        }
        let currentChangeCount = pasteboard.changeCount

        guard currentChangeCount != lastPasteboardChangeCount else {
            return
        }

        lastPasteboardChangeCount = currentChangeCount

        guard !ClipboardCaptureReader.isMarkedPrivate(pasteboard.types) else {
            return
        }

        let sourceApplication = sourceApplicationOverride
            ?? (usesWorkspaceSourceTracking ? lastActiveApplication : sourceApplicationProvider())
        guard !isApplicationIgnored(sourceApplication) else {
            return
        }

        let capturedAt = clock.now()
        guard let captureReadQueue else {
            let snapshot = ClipboardCaptureReader.snapshot(from: pasteboard)
            readAgainLaterIfEmpty(snapshot, changeCount: currentChangeCount)
            record(
                snapshot,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt
            )
            return
        }

        let readID = nextCaptureReadID
        nextCaptureReadID &+= 1
        pendingCaptureReads[readID] = CaptureDiscard()
        captureReadQueue.read(expectedChangeCount: currentChangeCount) { [weak self] snapshot in
            self?.completeCaptureRead(
                readID,
                snapshot: snapshot,
                changeCount: currentChangeCount,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt
            )
        }
    }

    private func completeCaptureRead(
        _ readID: UInt64,
        snapshot: ClipboardCaptureSnapshot?,
        changeCount: Int,
        sourceApplication: ClipboardSourceApplication?,
        capturedAt: Date
    ) {
        guard let discard = pendingCaptureReads.removeValue(forKey: readID),
              let snapshot,
              isMonitoringEnabled,
              !isApplicationIgnored(sourceApplication) else {
            return
        }
        guard !isTransferBusy else {
            // Nothing may be recorded now; the first poll after the transfer reads it again.
            markUnread(changeCount: changeCount)
            return
        }
        readAgainLaterIfEmpty(snapshot, changeCount: changeCount)
        record(
            snapshot,
            sourceApplication: sourceApplication,
            capturedAt: capturedAt,
            discarding: discard
        )
    }

    /// Clearing the pasteboard moves its change count but the writes that follow do not,
    /// so a poll that lands in between sees nothing and would never look again.
    private func readAgainLaterIfEmpty(_ snapshot: ClipboardCaptureSnapshot, changeCount: Int) {
        guard case .empty = snapshot.content, snapshot.textWarning == nil else {
            emptyRead = nil
            return
        }
        let retries = emptyRead?.changeCount == changeCount ? (emptyRead?.retries ?? 0) : 0
        guard retries < Self.maximumEmptyReadRetries else { return }
        emptyRead = (changeCount, retries + 1)
        markUnread(changeCount: changeCount)
    }

    /// Does nothing when an in-app copy or a newer poll has moved on from `changeCount`.
    private func markUnread(changeCount: Int) {
        guard lastPasteboardChangeCount == changeCount else { return }
        lastPasteboardChangeCount = Self.unreadChangeCount
    }

    private func record(
        _ snapshot: ClipboardCaptureSnapshot,
        sourceApplication: ClipboardSourceApplication?,
        capturedAt: Date,
        discarding discard: CaptureDiscard = CaptureDiscard()
    ) {
        let textWarning = snapshot.textWarning
        switch snapshot.content {
        case let .files(fileURLs):
            let fileURLs = fileURLs.filter { !discard.linkURLs.contains($0) }
            guard !fileURLs.isEmpty else { return }
            recordFiles(
                fileURLs,
                textWarning: textWarning,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt
            )
        case let .image(candidate, associatedText):
            if let textWarning {
                captureWarning = textWarning
            }
            processImageCandidate(
                candidate,
                associatedText: associatedText,
                associatedWarning: textWarning,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt,
                discarding: discard
            )
        case let .oversizedImage(associatedText):
            captureWarning = ClipboardImageProcessingError.encodedDataTooLarge.localizedDescription
            if let associatedText, !discard.texts.contains(associatedText.text) {
                record(
                    associatedText.text,
                    rtfData: associatedText.rtfData,
                    htmlData: associatedText.htmlData,
                    sourceApplication: sourceApplication,
                    capturedAt: capturedAt
                )
            }
        case let .link(link):
            guard !discard.linkURLs.contains(link.url) else { return }
            captureWarning = textWarning
            record(link, sourceApplication: sourceApplication, capturedAt: capturedAt)
        case let .text(textSnapshot):
            guard !discard.texts.contains(textSnapshot.text) else { return }
            record(
                textSnapshot.text,
                rtfData: textSnapshot.rtfData,
                htmlData: textSnapshot.htmlData,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt
            )
            captureWarning = textWarning
        case .empty:
            if let textWarning {
                captureWarning = textWarning
            }
        }
    }

    private func processImageCandidate(
        _ candidate: ClipboardImageCandidate,
        associatedText: CapturedTextSnapshot?,
        associatedWarning: String?,
        sourceApplication: ClipboardSourceApplication?,
        capturedAt: Date,
        discarding discard: CaptureDiscard
    ) {
        imageCaptureQueue.enqueue(
            ClipboardImageCaptureRequest(
                candidate: candidate,
                associatedText: associatedText,
                associatedWarning: associatedWarning,
                sourceApplication: sourceApplication,
                capturedAt: capturedAt
            )
        ) { [weak self] outcome in
            guard let self, !discard.discards(outcome) else { return }
            switch outcome {
            case let .processed(image, request):
                record(
                    image,
                    associatedText: request.associatedText?.text,
                    sourceApplication: request.sourceApplication,
                    capturedAt: request.capturedAt
                )
                // The images still in line finish moments later and must not hide this.
                if captureWarning != ClipboardImageCaptureQueue.droppedCaptureMessage
                    || request.associatedWarning != nil {
                    captureWarning = request.associatedWarning
                }
            case let .failed(message, request):
                // A copied file is still a file when its picture cannot be stored.
                if let fileURL = request.candidate.fileURL {
                    recordFiles(
                        [fileURL],
                        textWarning: request.associatedWarning,
                        sourceApplication: request.sourceApplication,
                        capturedAt: request.capturedAt
                    )
                    return
                }
                captureWarning = message
                if let associatedText = request.associatedText {
                    record(
                        associatedText.text,
                        rtfData: associatedText.rtfData,
                        htmlData: associatedText.htmlData,
                        sourceApplication: request.sourceApplication,
                        capturedAt: request.capturedAt
                    )
                }
            }
        }
    }

    private func invalidatePendingImageCaptures() {
        pendingCaptureReads.removeAll()
        imageCaptureQueue.invalidate()
    }

    private func record(
        _ link: ClipboardLinkContent,
        sourceApplication: ClipboardSourceApplication? = nil,
        capturedAt: Date? = nil
    ) {
        // Export validates the encoded URL, which can be longer than the copied text.
        guard link.url.absoluteString.count <= ClipboardStorage.maximumImportedTextCharacters else {
            captureWarning = "A link clip was skipped because its URL exceeds 20,000 characters."
            return
        }

        let capturedAt = capturedAt ?? clock.now()
        items = ClipboardHistoryRules.recordingLink(
            link,
            sourceApplication: sourceApplication,
            capturedAt: capturedAt,
            in: items
        )
        pruneHistory()
        persist()
    }

    private func recordFiles(
        _ fileURLs: [URL],
        textWarning: String?,
        sourceApplication: ClipboardSourceApplication?,
        capturedAt: Date
    ) {
        let limit = ClipboardCaptureReader.maximumCapturedFiles
        let links = fileURLs.prefix(limit)
            .map(ClipboardCaptureReader.fileLink(for:))
            .filter { $0.url.absoluteString.count <= ClipboardStorage.maximumImportedTextCharacters }
        guard !links.isEmpty else {
            captureWarning = "A link clip was skipped because its URL exceeds 20,000 characters."
            return
        }

        items = ClipboardHistoryRules.recordingLinks(
            links,
            sourceApplication: sourceApplication,
            capturedAt: capturedAt,
            in: items
        )
        pruneHistory()
        persist()
        if fileURLs.count > limit {
            captureWarning = "Only the first \(limit) of \(fileURLs.count) copied files were saved."
        } else if links.count < min(fileURLs.count, limit) {
            captureWarning = "A link clip was skipped because its URL exceeds 20,000 characters."
        } else {
            captureWarning = textWarning
        }
    }

    @discardableResult
    nonisolated static func clearUnpinnedHistoryOnQuitIfNeeded(
        storage: any ClipboardHistoryRepository = ClipboardStorage(),
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaults.bool(forKey: DefaultsKey.clearUnpinnedOnQuit) else {
            return true
        }

        do {
            let loadedItems = try storage.loadResult().get()
            let itemsToKeep = itemsAfterQuitCleanup(loadedItems)
            _ = try storage.saveValidated(itemsToKeep)
            try storage.purgeBackups()
            guard !storage.imageCleanupPending else { return false }
            setQuitCleanupPending(false, defaults: defaults)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    func clearUnpinnedHistoryOnQuitIfNeeded() -> Bool {
        invalidatePendingImageCaptures()
        guard clearUnpinnedOnQuit else {
            return flushPendingPersistSynchronously()
        }

        let previousItems = items
        items = Self.itemsAfterQuitCleanup(items)
        thumbnailCache = ClipboardThumbnailCache()

        guard flushPendingPersistSynchronously() else {
            items = previousItems
            thumbnailCache = ClipboardThumbnailCache()
            return false
        }
        let purgedBackups = purgeBackupsReportingFailure()
        guard purgedBackups, !imageCleanupPending else { return false }
        Self.setQuitCleanupPending(false, defaults: defaults)
        return true
    }

    /// The previous session ended without finishing its quit cleanup (a crash,
    /// force quit, or a failed save), so finish it before anything new is captured.
    private func completeInterruptedQuitCleanup() {
        guard !persistenceBlockedByLoadFailure else {
            owesQuitCleanup = true
            return
        }
        let previousItems = items
        items = Self.itemsAfterQuitCleanup(items)
        thumbnailCache = ClipboardThumbnailCache()
        guard flushPendingPersistSynchronously() else {
            items = previousItems
            return
        }
        purgeBackupsReportingFailure()
    }

    nonisolated private static func setQuitCleanupPending(_ isPending: Bool, defaults: UserDefaults) {
        if isPending {
            defaults.set(true, forKey: DefaultsKey.quitCleanupPending)
        } else {
            defaults.removeObject(forKey: DefaultsKey.quitCleanupPending)
        }
    }

    nonisolated private static func itemsAfterQuitCleanup(
        _ items: [ClipboardItem]
    ) -> [ClipboardItem] {
        items.filter(\.isPinned)
    }

    private func record(
        _ text: String,
        rtfData: Data? = nil,
        htmlData: Data? = nil,
        sourceApplication: ClipboardSourceApplication? = nil,
        capturedAt: Date? = nil
    ) {
        let capturedAt = capturedAt ?? clock.now()
        guard text.count <= ClipboardStorage.maximumImportedTextCharacters else {
            captureWarning = "A text clip was skipped because it exceeds 20,000 characters."
            return
        }

        guard text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil else {
            return
        }

        items = ClipboardHistoryRules.recordingText(
            text,
            rtfData: rtfData,
            htmlData: htmlData,
            sourceApplication: sourceApplication,
            capturedAt: capturedAt,
            in: items
        )

        pruneHistory()
        persist()
    }

    private func record(
        _ image: ClipboardImagePayload,
        associatedText: String? = nil,
        sourceApplication: ClipboardSourceApplication? = nil,
        capturedAt: Date? = nil
    ) {
        let capturedAt = capturedAt ?? clock.now()
        guard let data = image.data, data.count <= ClipboardImageProcessor.maximumEncodedBytes else {
            captureWarning = ClipboardImageProcessingError.encodedDataTooLarge.localizedDescription
            return
        }

        var storedImage = image
        if storedImage.contentHash == nil {
            storedImage.contentHash = ClipboardImageProcessor.contentHash(for: data)
        }

        items = ClipboardHistoryRules.recordingImage(
            storedImage,
            associatedText: associatedText,
            sourceApplication: sourceApplication,
            capturedAt: capturedAt,
            in: items
        )
        pruneHistory()
        persist()
    }

    private func installWorkspaceSourceTrackingIfNeeded() {
        guard usesWorkspaceSourceTracking else { return }
        workspaceActivationObserver = NotificationObserverToken(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let runningApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                        as? NSRunningApplication else { return }
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let previousApplication = self.lastActiveApplication
                    self.pollPasteboardForChanges(sourceApplicationOverride: previousApplication)
                    self.lastActiveApplication = ClipboardSourceApplication(
                        runningApplication: runningApplication
                    )
                }
            }
        )
    }

    private func clearMonitoringPause() {
        monitoringSchedule.cancelResume()
        monitoringPausedUntil = nil
        defaults.removeObject(forKey: DefaultsKey.monitoringPausedUntil)
    }

    private func scheduleMonitoringResumeIfNeeded() {
        monitoringSchedule.cancelResume()

        guard let monitoringPausedUntil else {
            return
        }

        monitoringSchedule.scheduleResume(at: monitoringPausedUntil) { [weak self] in
            guard let self else { return }
            guard let pausedUntil = self.monitoringPausedUntil,
                  pausedUntil <= self.clock.now() else {
                return
            }

            self.clearMonitoringPause()
            self.isMonitoringEnabled = true
        }
    }

    private func persistIgnoredApplications() {
        ignoredApplicationStore.save(ignoredApplications)
    }

    private func pruneHistory(now: Date? = nil) {
        let now = now ?? clock.now()
        let previousIDs = Set(items.map(\.id))
        items = ClipboardHistoryRules.applyingPolicy(
            to: items,
            policy: historyPolicy,
            now: now
        ).items
        thumbnailCache.invalidate(ids: previousIDs.subtracting(items.map(\.id)))
        clearExportLimitWarningIfResolved()
    }

    private func pruneHistoryAndPersistIfNeeded(now: Date? = nil) {
        guard !isTransferBusy else { return }
        let now = now ?? clock.now()
        let oldItems = items

        pruneHistory(now: now)

        if items != oldItems {
            persist()
        }
    }

    /// Reads the history file again after it could not be read at launch, and adds the
    /// clips copied since then. Does nothing when the history loaded normally.
    @discardableResult
    func retryLoadingHistory() -> Bool {
        guard persistenceBlockedByLoadFailure else { return true }
        guard !isTransferBusy else { return false }

        let loadedItems: [ClipboardItem]
        switch storage.loadResult() {
        case let .success(items):
            loadedItems = owesQuitCleanup ? Self.itemsAfterQuitCleanup(items) : items
            loadRecoveryMessage = nil
            storageErrorMessage = nil
        case let .failure(error):
            storageErrorMessage = error.localizedDescription
            guard case .invalidHistory(backupFileName: .some) = error else {
                persistenceLoadFailureMessage = error.localizedDescription
                return false
            }
            // The damaged file was quarantined and storage accepts writes again.
            loadedItems = []
            loadRecoveryMessage = error.localizedDescription
        }

        persistenceBlockedByLoadFailure = false
        persistenceLoadFailureMessage = nil
        items = ClipboardHistoryRules.merging(existing: loadedItems, imported: items)
        thumbnailCache = ClipboardThumbnailCache()
        pruneHistory()
        if owesQuitCleanup {
            owesQuitCleanup = false
            purgeBackupsReportingFailure()
        }
        refreshBackupInventory()
        persist()
        return true
    }

    private func persist() {
        guard !persistenceBlockedByLoadFailure else {
            storageErrorMessage = persistenceLoadFailureMessage
            return
        }
        let snapshot = items
        persistenceCoordinator.scheduleSave(snapshot) { [weak self] result in
            self?.applyPersistenceResult(result)
        }
    }

    @discardableResult
    func flushPendingPersist() async -> Bool {
        invalidatePendingPersist()
        guard !persistenceBlockedByLoadFailure else {
            storageErrorMessage = persistenceLoadFailureMessage
            return false
        }
        let snapshot = items
        do {
            let persistedItems = try await persistenceCoordinator.flush(snapshot)
            return applyPersistenceResult(.success(persistedItems))
        } catch {
            return applyPersistenceResult(.failure(error))
        }
    }

    @discardableResult
    private func flushPendingPersistSynchronously() -> Bool {
        invalidatePendingPersist()
        guard !persistenceBlockedByLoadFailure else {
            storageErrorMessage = persistenceLoadFailureMessage
            return false
        }
        let snapshot = items
        return applyPersistenceResult(Result {
            try persistenceCoordinator.flushSynchronously(snapshot)
        })
    }

    @discardableResult
    private func applyPersistenceResult(_ result: Result<[ClipboardItem], Error>) -> Bool {
        switch result {
        case let .success(persistedItems):
            applyPersistedImageReferences(persistedItems)
            refreshImageCleanupStatus()
            return true
        case let .failure(error):
            storageErrorMessage = error.localizedDescription
            return false
        }
    }

    private func invalidatePendingPersist() {
        persistenceCoordinator.invalidateScheduledSave()
    }

    private func refreshImageCleanupStatus() {
        imageCleanupPending = storage.imageCleanupPending
        if imageCleanupPending {
            storageErrorMessage = Self.imageCleanupErrorMessage
        } else {
            clearTransientStorageError()
        }
    }

    /// A recovered-history notice stays up until it is dismissed or replaced.
    private func clearTransientStorageError() {
        guard storageErrorMessage != loadRecoveryMessage else { return }
        storageErrorMessage = nil
    }

    @discardableResult
    func retryImageCleanup() async -> Bool {
        guard !isTransferBusy else { return false }
        let saved = await flushPendingPersist()
        return saved && !imageCleanupPending
    }

    private func applyPersistedImageReferences(_ persistedItems: [ClipboardItem]) {
        let persistedByID = Dictionary(uniqueKeysWithValues: persistedItems.map { ($0.id, $0) })
        var updatedItems = items
        var didChange = false

        for index in updatedItems.indices {
            guard let currentImage = updatedItems[index].image,
                  let persistedImage = persistedByID[updatedItems[index].id]?.image,
                  currentImage.contentHash == persistedImage.contentHash,
                  currentImage != persistedImage else {
                continue
            }

            updatedItems[index].image = persistedImage
            didChange = true
        }

        if didChange {
            items = updatedItems
        }
    }

    func dismissStorageError() {
        storageErrorMessage = nil
        loadRecoveryMessage = nil
    }

    func dismissCaptureWarning() {
        captureWarning = nil
    }

    func dismissPasteboardWriteWarning() {
        pasteboardWriteWarning = nil
    }

    func deleteBackups() {
        guard !isTransferBusy else { return }
        purgeBackupsReportingFailure()
    }

    @discardableResult
    private func purgeBackupsReportingFailure() -> Bool {
        do {
            try storage.purgeBackups()
            backupInventory = .empty
            if storageErrorMessage == Self.backupCleanupErrorMessage {
                storageErrorMessage = nil
            }
            return true
        } catch {
            refreshBackupInventory()
            storageErrorMessage = Self.backupCleanupErrorMessage
            return false
        }
    }

    @discardableResult
    private func purgeBackupsReportingFailureAsync() async -> Bool {
        let storage = storage
        let result = await Task.detached(priority: .utility) {
            Result { try storage.purgeBackups() }
        }.value
        switch result {
        case .success:
            backupInventory = .empty
            if storageErrorMessage == Self.backupCleanupErrorMessage {
                storageErrorMessage = nil
            }
            return true
        case .failure:
            let inventory = await Task.detached(priority: .utility) {
                try? storage.backupInventory()
            }.value
            if let inventory {
                backupInventory = inventory
            }
            storageErrorMessage = Self.backupCleanupErrorMessage
            return false
        }
    }

    private func refreshBackupInventory() {
        if let inventory = try? storage.backupInventory() {
            backupInventory = inventory
        }
    }

    private func clearExportLimitWarningIfResolved() {
        guard items.count <= ClipboardStorage.maximumImportedItems,
              let exportLimitWarningMessage else { return }
        if captureWarning == exportLimitWarningMessage {
            captureWarning = nil
        }
        self.exportLimitWarningMessage = nil
    }

    private func clearCopiedIndicator(after id: ClipboardItem.ID) {
        clearCopiedIndicatorTask?.cancel()
        clearCopiedIndicatorTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await self.clock.sleep(1_200_000_000)
            guard !Task.isCancelled else { return }
            guard self.lastCopiedID == id else { return }
            self.lastCopiedID = nil
        }
    }
}
