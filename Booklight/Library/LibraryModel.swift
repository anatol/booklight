import Foundation
import Observation

/// The app's library: which folders are configured, which books they contain,
/// and each book's reading progress. Views observe this; the file work is
/// delegated to `FolderAccess`, `LibraryScanner`, `ProgressStore` and `ActiveShelf`.
@MainActor
@Observable
final class LibraryModel {
    /// The tracking directory, while it is available.
    private(set) var trackingDirectoryURL: URL?
    /// Last known path of the tracking directory while it can't be reached
    /// (on a drive that is unplugged, say).
    private(set) var unavailableTrackingDirectoryPath: String?
    private(set) var localLibraries: [LibraryFolder] = []
    private(set) var books: [Book] = []
    private(set) var isLoading = false
    /// True once the first scan has finished, so screens can tell "still
    /// scanning" from "scanned and found nothing".
    private(set) var hasLoadedOnce = false
    /// Failures of something the user just did (picking a folder, opening or
    /// removing a book). Shown as a modal alert.
    var errorMessage: String?
    /// Failures of background work (scans, delayed progress saves). Shown as a
    /// dismissible banner so a persistent problem, such as an unplugged drive,
    /// doesn't re-trigger a modal alert on every refresh.
    private(set) var backgroundProblem: String?
    /// Bumped per book when another device changed its progress, telling an open
    /// reader to jump to the new position.
    private var readerSyncTokens: [String: UUID] = [:]

    @ObservationIgnored private let folders: FolderAccess
    @ObservationIgnored private let scanner: LibraryScanner
    /// Per-tracking-directory services; replaced when the directory changes.
    @ObservationIgnored private var progressStore: ProgressStore?
    @ObservationIgnored private var shelf: ActiveShelf?

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Identifies the latest refresh so a superseded one can't publish stale
    /// results or clear the newer one's loading state.
    @ObservationIgnored private var refreshGeneration = 0
    /// Local-library files from the last full scan, reused by tracking-only
    /// refreshes so a progress change doesn't re-walk large collections.
    @ObservationIgnored private var libraryFiles: [ScannedFile] = []
    @ObservationIgnored private var hasCompletedFullScan = false
    /// A refresh requested while another was running; replayed when it finishes
    /// so change notifications that arrive mid-scan aren't lost.
    @ObservationIgnored private var queuedRefreshScope: RefreshScope?
    /// Watches books/ and progress/ for changes from other devices.
    @ObservationIgnored private var trackingMonitor: DirectoryMonitor?
    /// Safety net for folders whose provider doesn't deliver change events.
    @ObservationIgnored private var fallbackPollTask: Task<Void, Never>?
    private static let fallbackPollInterval: Duration = .seconds(60)
    /// Consecutive failed scans; lengthens the fallback poll interval.
    @ObservationIgnored private var consecutiveScanFailures = 0
    /// Unavailable libraries whose notice the user dismissed; it comes back
    /// when another library becomes unavailable.
    private var dismissedUnavailableLibraryPaths: Set<String> = []

    convenience init() {
        self.init(folders: FolderAccess(), scanner: LibraryScanner())
    }

    init(folders: FolderAccess, scanner: LibraryScanner) {
        self.folders = folders
        self.scanner = scanner
        syncFolderState()
        configureTrackingServices()
        if trackingDirectoryURL != nil {
            refresh(silently: false)
        }
        startFallbackPolling()
    }

    deinit {
        refreshTask?.cancel()
        fallbackPollTask?.cancel()
    }

    func dismissBackgroundProblem() {
        backgroundProblem = nil
    }

    func book(withID bookID: String) -> Book? {
        books.first(where: { $0.id == bookID })
    }

    // MARK: - Folders

    func handlePickedTrackingDirectory(_ result: Result<URL, Error>) {
        do {
            try folders.selectTrackingDirectory(at: result.get())
            syncFolderState()
            hasLoadedOnce = false
            configureTrackingServices()
            refresh(silently: false, restart: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func handlePickedLocalLibrary(_ result: Result<URL, Error>) {
        do {
            try folders.addLocalLibrary(at: result.get())
            syncFolderState()
            refresh(silently: false, restart: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeLocalLibrary(at index: Int) {
        folders.removeLocalLibrary(at: index)
        syncFolderState()
        refresh(silently: false, restart: true)
    }

    /// A notice for local libraries that can't be reached, unless dismissed.
    var unavailableLibrariesNotice: String? {
        let paths = localLibraries.filter { !$0.isAvailable }.map(\.path)
        guard !paths.isEmpty, !Set(paths).isSubset(of: dismissedUnavailableLibraryPaths) else { return nil }
        if paths.count == 1 {
            return "\(LibraryFolder.displayPath(paths[0])) isn’t available. Connect it to see its books."
        }
        return "\(paths.count) local libraries aren’t available. Connect them to see their books."
    }

    func dismissUnavailableLibrariesNotice() {
        dismissedUnavailableLibraryPaths = Set(localLibraries.filter { !$0.isAvailable }.map(\.path))
    }

    private func syncFolderState() {
        trackingDirectoryURL = folders.trackingDirectoryURL
        unavailableTrackingDirectoryPath = folders.unavailableTrackingDirectoryPath
        localLibraries = folders.localLibraries
    }

    /// Picks up folders that became available (a drive was plugged back in) or
    /// unavailable since the last full refresh.
    private func reconnectFolders() {
        let previousTrackingDirectory = trackingDirectoryURL
        guard folders.updateAvailability() else { return }
        syncFolderState()
        guard trackingDirectoryURL != previousTrackingDirectory else { return }
        // A scan of the old directory can't publish its results any more.
        refreshTask?.cancel()
        refreshTask = nil
        queuedRefreshScope = nil
        hasLoadedOnce = false
        configureTrackingServices()
    }

    /// Creates the progress store and shelf for the current tracking directory,
    /// flushing anything still queued for the previous one.
    private func configureTrackingServices() {
        if let previous = progressStore {
            Task { try? await previous.flush() }
        }

        trackingMonitor?.cancel()
        trackingMonitor = nil

        guard let trackingDirectoryURL else {
            progressStore = nil
            shelf = nil
            return
        }

        let layout = TrackingLayout(root: trackingDirectoryURL)
        startMonitoring(layout)
        progressStore = ProgressStore(layout: layout) { [weak self] error in
            self?.backgroundProblem = "Couldn’t save reading progress: \(error.localizedDescription)"
        }
        shelf = ActiveShelf(layout: layout)
    }

    // MARK: - Scanning

    enum RefreshScope {
        /// Rescan the tracking directory and every local library.
        case full
        /// Rescan only the tracking directory (books/ and progress/), reusing
        /// the local-library files from the last full scan.
        case trackingDirectory
    }

    /// Rescans folders. A refresh already in flight is left alone unless
    /// `restart` is set (used when the folder configuration changed). A
    /// tracking-only request falls back to a full scan until one has completed.
    func refresh(silently: Bool = false, restart: Bool = false, scope: RefreshScope = .full) {
        if scope == .full {
            reconnectFolders()
        }
        guard let trackingDirectoryURL, let progressStore else { return }
        if refreshTask != nil {
            guard restart else {
                queuedRefreshScope = (queuedRefreshScope == .full || scope == .full) ? .full : .trackingDirectory
                return
            }
            refreshTask?.cancel()
        }
        queuedRefreshScope = nil

        if scope == .full || trackingMonitor?.isValid == false {
            // Recreate the watcher in case the watched folders were replaced.
            startMonitoring(TrackingLayout(root: trackingDirectoryURL))
        }
        let scansLibraries = scope == .full || !hasCompletedFullScan

        if !silently {
            isLoading = true
        }

        refreshGeneration += 1
        let generation = refreshGeneration
        let layout = TrackingLayout(root: trackingDirectoryURL)
        let localLibraries = self.localLibraries.compactMap(\.url)

        refreshTask = Task { [weak self, scanner] in
            defer {
                if let self, self.refreshGeneration == generation {
                    self.refreshTask = nil
                    self.isLoading = false
                    if let queued = self.queuedRefreshScope {
                        self.refresh(silently: true, scope: queued)
                    }
                }
            }

            do {
                try FileManager.default.createDirectory(at: layout.booksDirectory, withIntermediateDirectories: true)
                let states = try await progressStore.loadAll()
                let trackingFiles = try await scanner.scan(directories: [layout.booksDirectory])
                let libraryFiles: [ScannedFile]
                if scansLibraries {
                    libraryFiles = try await scanner.scan(directories: localLibraries)
                } else {
                    libraryFiles = self?.libraryFiles ?? []
                }
                let scanned = LibraryScanner.composeBooks(
                    trackingFiles: trackingFiles,
                    libraryFiles: libraryFiles,
                    progressStates: states
                )
                let pending = await progressStore.pendingStates()

                guard let self, !Task.isCancelled, self.refreshGeneration == generation else { return }
                if scansLibraries {
                    self.libraryFiles = libraryFiles
                    self.hasCompletedFullScan = true
                }
                // The scan only sees what's on disk; re-apply debounced writes
                // that haven't landed yet so in-memory progress doesn't jump back.
                let refreshed = scanned.map { book in
                    guard let pendingState = pending[book.id] else { return book }
                    var updated = book
                    updated.progressState = ProgressStore.mergeStates(local: pendingState, remote: book.progressState)
                    return updated
                }
                // Observation notifies on every assignment; skip no-op refreshes so
                // views don't re-render when nothing changed.
                if refreshed != self.books {
                    self.books = refreshed
                }
                self.hasLoadedOnce = true
                self.backgroundProblem = nil
                self.consecutiveScanFailures = 0
            } catch {
                guard !Task.isCancelled, self?.refreshGeneration == generation else { return }
                self?.hasLoadedOnce = true
                self?.consecutiveScanFailures += 1
                self?.backgroundProblem = "Couldn’t read your library: \(error.localizedDescription)"
            }
        }
    }

    /// Waits until no refresh is running, including ones queued while another
    /// was in flight. Used by tests.
    func waitForPendingRefreshes() async {
        while let task = refreshTask {
            await task.value
        }
    }

    private func startMonitoring(_ layout: TrackingLayout) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: layout.booksDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: layout.progressDirectory, withIntermediateDirectories: true)

        trackingMonitor?.cancel()
        trackingMonitor = DirectoryMonitor(directories: [layout.booksDirectory, layout.progressDirectory]) { [weak self] in
            self?.refresh(silently: true, scope: .trackingDirectory)
        }
    }

    private func startFallbackPolling() {
        fallbackPollTask = Task { [weak self] in
            while !Task.isCancelled {
                // Back off while scans keep failing (up to 16x) instead of retrying
                // a missing drive every minute.
                let backoff = 1 << min(self?.consecutiveScanFailures ?? 0, 4)
                try? await Task.sleep(for: Self.fallbackPollInterval * backoff)
                guard !Task.isCancelled else { return }
                self?.refresh(silently: true, scope: .trackingDirectory)
            }
        }
    }

    // MARK: - Active shelf

    /// Moves the book onto the active shelf (copying it into the tracking
    /// directory) and stamps it as opened now.
    func markOpened(_ incomingBook: Book) {
        guard let shelf else {
            errorMessage = LibraryError.noTrackingDirectory.localizedDescription
            return
        }

        // Stamp the open right away, before any reading position is saved. Only
        // `lastOpenedAt` changes: opening a book isn't reading it, and a newer
        // `updatedAt` would let this device's position beat newer progress from
        // another device that hasn't synced here yet.
        var state = book(withID: incomingBook.id)?.progressState ?? incomingBook.progressState ?? .initial(bookID: incomingBook.id)
        state.lastOpenedAt = .now
        record(state)

        // Copying a large book from a slow drive can take seconds; keep it off
        // the main thread. The reader keeps using the original until then.
        Task { [weak self] in
            do {
                let trackedURL = try await Task.detached(priority: .utility) {
                    try shelf.ensureTracked(incomingBook)
                }.value
                guard let self, trackedURL != incomingBook.fileURL,
                    let index = self.books.firstIndex(where: { $0.id == incomingBook.id })
                else { return }
                // Point at the copy right away instead of waiting for the next scan.
                self.books[index].fileURL = trackedURL
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func markUnread(book: Book) {
        var state = book.progressState ?? .initial(bookID: book.id)
        state.updatedAt = .now
        state.progress = 0
        state.pdfPageIndex = 0
        state.pdfPageCount = nil
        state.pdfPageOffsetY = 0
        state.epubChapterIndex = 0
        state.epubChapterPath = nil
        state.epubChapterProgress = 0
        state.epubChapterOffsetY = 0
        record(state)
    }

    /// Removes the book's tracked copy and its progress file (on every synced device).
    func removeFromActive(book: Book) {
        guard let shelf, let progressStore else { return }

        do {
            try shelf.removeTrackedCopy(of: book)
        } catch {
            errorMessage = error.localizedDescription
        }

        Task { [weak self] in
            do {
                try await progressStore.remove(bookID: book.id)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.refresh(silently: true, restart: true)
        }
    }

    // MARK: - Progress

    func savePDFPosition(for book: Book, pageIndex: Int, pageCount: Int, pageOffsetY: Double = 0) {
        recordPosition(.pdf(bookID: book.id, pageIndex: pageIndex, pageCount: pageCount, pageOffsetY: pageOffsetY, lastOpenedAt: .now))
    }

    func saveEPUBPosition(
        for book: Book, chapterIndex: Int, chapterPath: String, chapterProgress: Double, chapterOffsetY: Double = 0,
        overallProgress: Double
    ) {
        recordPosition(
            .epub(
                bookID: book.id,
                chapterIndex: chapterIndex,
                chapterPath: chapterPath,
                chapterProgress: chapterProgress,
                chapterOffsetY: chapterOffsetY,
                overallProgress: overallProgress,
                lastOpenedAt: .now
            ))
    }

    func saveEPUBFontSize(for book: Book, fontSizePercent: Int) {
        guard var state = self.book(withID: book.id)?.progressState ?? book.progressState else { return }
        state.epubFontSizePercent = fontSizePercent
        state.updatedAt = .now
        record(state)
    }

    func readerSyncToken(for bookID: String) -> UUID? {
        readerSyncTokens[bookID]
    }

    /// Called when a reader opens, so only changes made after this point count as
    /// coming from another device.
    func registerReaderProgressObservation(for bookID: String) {
        guard let progressStore else { return }
        Task { await progressStore.noteCurrentModification(for: bookID) }
    }

    /// Picks up progress another device wrote for an open book and tells its
    /// reader to jump there.
    func synchronizeReaderProgressIfNeeded(for bookID: String) {
        guard let progressStore else { return }
        Task { [weak self] in
            guard let diskState = await progressStore.changedState(for: bookID), let self else { return }
            self.apply(state: diskState, toBookID: bookID)
            self.readerSyncTokens[bookID] = UUID()
        }
    }

    func flushPendingProgressWrites() async {
        guard let progressStore else { return }
        do {
            try await progressStore.flush()
        } catch {
            backgroundProblem = "Couldn’t save reading progress: \(error.localizedDescription)"
        }
    }

    /// Records a position a reader reported. Reporting the position the book is
    /// already at, as the readers do right after restoring it on open, only
    /// refreshes `lastOpenedAt`, for the same reason as in `markOpened`.
    private func recordPosition(_ reported: BookProgressState) {
        guard var current = book(withID: reported.bookID)?.progressState, current.hasSamePosition(as: reported) else {
            record(reported)
            return
        }
        current.lastOpenedAt = reported.lastOpenedAt
        record(current)
    }

    /// Updates the in-memory book immediately and queues the debounced write.
    private func record(_ state: BookProgressState) {
        let normalized = state.normalized()
        apply(state: normalized, toBookID: normalized.bookID)
        guard let progressStore else { return }
        Task { await progressStore.schedule(normalized) }
    }

    private func apply(state: BookProgressState, toBookID bookID: String) {
        guard let index = books.firstIndex(where: { $0.id == bookID }) else { return }
        books[index].progressState = ProgressStore.mergeStates(local: state, remote: books[index].progressState)
    }
}
