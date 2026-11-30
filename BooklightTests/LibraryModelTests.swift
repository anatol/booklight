import XCTest
@testable import Booklight

@MainActor
final class LibraryModelTests: XCTestCase {
    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A model over a tracking directory (a fresh one unless given) and the
    /// given libraries, after its first scan.
    private func makeModel(tracking: URL? = nil, libraries: [URL] = []) async throws -> (model: LibraryModel, tracking: URL) {
        let tracking = try tracking ?? TestSupport.makeTempDirectory()
        let folders = FolderAccess(defaults: makeTemporaryDefaults())
        try folders.selectTrackingDirectory(at: tracking)
        for library in libraries {
            try folders.addLocalLibrary(at: library)
        }
        let model = LibraryModel(folders: folders, scanner: LibraryScanner(cacheDirectory: try TestSupport.makeTempDirectory()))
        await model.waitForPendingRefreshes()
        return (model, tracking)
    }

    private func refresh(_ model: LibraryModel) async {
        model.refresh(silently: true, restart: true)
        await model.waitForPendingRefreshes()
    }

    func testFirstScanFindsLibraryBooks() async throws {
        let library = try TestSupport.makeTempDirectory()
        try write("pdf bytes", to: library.appending(path: "Sub/Book.pdf"))

        let (model, _) = try await makeModel(libraries: [library])

        XCTAssertTrue(model.hasLoadedOnce)
        XCTAssertEqual(model.books.map(\.title), ["Book"])
    }

    /// A device that opens a book before newer progress from another device has
    /// synced to it must not turn its stale position into the newest one.
    func testOpeningABookOrReportingTheSamePositionIsNotAnUpdate() async throws {
        let library = try TestSupport.makeTempDirectory()
        let bookURL = library.appending(path: "Book.pdf")
        try write("pdf bytes", to: bookURL)
        let id = try LibraryScanner.calculateHash(fileURL: bookURL)
        let tracking = try TestSupport.makeTempDirectory()
        let savedAt = Date(timeIntervalSince1970: 1_000_000)
        var saved = BookProgressState.pdf(bookID: id, pageIndex: 4, pageCount: 10, pageOffsetY: 0.25, lastOpenedAt: savedAt)
        saved.updatedAt = savedAt
        let store = ProgressStore(layout: TrackingLayout(root: tracking), debounce: .seconds(60))
        await store.schedule(saved)
        try await store.flush()

        let (model, _) = try await makeModel(tracking: tracking, libraries: [library])
        let book = try XCTUnwrap(model.book(withID: id))
        model.markOpened(book)
        // The reader restores the position and reports where it landed.
        model.savePDFPosition(for: book, pageIndex: 4, pageCount: 10, pageOffsetY: 0.252)

        let opened = try XCTUnwrap(model.book(withID: id)?.progressState)
        XCTAssertEqual(opened.updatedAt, savedAt)
        XCTAssertGreaterThan(try XCTUnwrap(opened.lastOpenedAt), savedAt)
        XCTAssertEqual(try XCTUnwrap(opened.pdfPageOffsetY), 0.25, accuracy: 0.000_1)

        // Actually moving on is an update.
        model.savePDFPosition(for: book, pageIndex: 6, pageCount: 10)
        let moved = try XCTUnwrap(model.book(withID: id)?.progressState)
        XCTAssertGreaterThan(moved.updatedAt, savedAt)
        XCTAssertEqual(moved.pdfPageIndex, 6)
    }

    func testLibraryThatGoesAwayIsReportedAndComesBack() async throws {
        let library = try TestSupport.makeTempDirectory()
        try write("pdf bytes", to: library.appending(path: "Book.pdf"))
        let (model, _) = try await makeModel(libraries: [library])

        try FileManager.default.removeItem(at: library)
        await refresh(model)

        XCTAssertEqual(model.localLibraries.map(\.isAvailable), [false])
        XCTAssertTrue(model.books.isEmpty)
        XCTAssertNotNil(model.unavailableLibrariesNotice)
        model.dismissUnavailableLibrariesNotice()
        XCTAssertNil(model.unavailableLibrariesNotice)

        try write("pdf bytes", to: library.appending(path: "Book.pdf"))
        await refresh(model)

        XCTAssertEqual(model.localLibraries.map(\.isAvailable), [true])
        XCTAssertEqual(model.books.map(\.title), ["Book"])
    }

    func testUnavailableTrackingDirectoryIsReportedAndReconnects() async throws {
        let (model, tracking) = try await makeModel()

        try FileManager.default.removeItem(at: tracking)
        await refresh(model)

        XCTAssertNil(model.trackingDirectoryURL)
        XCTAssertNotNil(model.unavailableTrackingDirectoryPath)

        try FileManager.default.createDirectory(at: tracking, withIntermediateDirectories: true)
        await refresh(model)

        XCTAssertNotNil(model.trackingDirectoryURL)
        XCTAssertNil(model.unavailableTrackingDirectoryPath)
        XCTAssertTrue(model.hasLoadedOnce)
    }
}
