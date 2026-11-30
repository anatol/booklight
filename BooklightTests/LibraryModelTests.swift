import XCTest
@testable import Booklight

@MainActor
final class LibraryModelTests: XCTestCase {
    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A model over a fresh tracking directory (and the given libraries), after
    /// its first scan.
    private func makeModel(libraries: [URL] = []) async throws -> (model: LibraryModel, tracking: URL) {
        let tracking = try TestSupport.makeTempDirectory()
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
