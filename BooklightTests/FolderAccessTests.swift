import XCTest
@testable import Booklight

@MainActor
final class FolderAccessTests: XCTestCase {
    private func name(_ path: String?) -> String? {
        path.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    private func resolved(_ url: URL?) -> String? {
        url?.resolvingSymlinksInPath().path(percentEncoded: false)
    }

    func testFoldersAreRestoredOnTheNextLaunch() throws {
        let defaults = makeTemporaryDefaults()
        let tracking = try TestSupport.makeTempDirectory()
        let library = try TestSupport.makeTempDirectory()
        let access = FolderAccess(defaults: defaults)
        try access.selectTrackingDirectory(at: tracking)
        try access.addLocalLibrary(at: library)

        let restored = FolderAccess(defaults: defaults)

        XCTAssertEqual(resolved(restored.trackingDirectoryURL), resolved(tracking))
        XCTAssertEqual(restored.localLibraries.map { resolved($0.url) }, [resolved(library)])
        XCTAssertNil(restored.unavailableTrackingDirectoryPath)
    }

    func testUnavailableLibraryIsKeptAndComesBack() throws {
        let defaults = makeTemporaryDefaults()
        let library = try TestSupport.makeTempDirectory()
        try FolderAccess(defaults: defaults).addLocalLibrary(at: library)
        // Like a drive that isn't plugged in at launch.
        try FileManager.default.removeItem(at: library)

        let restored = FolderAccess(defaults: defaults)

        XCTAssertEqual(restored.localLibraries.map(\.isAvailable), [false])
        XCTAssertEqual(name(restored.localLibraries.first?.path), library.lastPathComponent)
        // Not forgotten on the launch after that either.
        XCTAssertEqual(FolderAccess(defaults: defaults).localLibraries.count, 1)

        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        XCTAssertTrue(restored.updateAvailability())
        XCTAssertEqual(restored.localLibraries.map(\.isAvailable), [true])
    }

    func testFolderThatGoesAwayWhileRunningBecomesUnavailable() throws {
        let access = FolderAccess(defaults: makeTemporaryDefaults())
        let library = try TestSupport.makeTempDirectory()
        try access.addLocalLibrary(at: library)
        XCTAssertFalse(access.updateAvailability(), "nothing changed yet")

        try FileManager.default.removeItem(at: library)

        XCTAssertTrue(access.updateAvailability())
        XCTAssertEqual(access.localLibraries.map(\.isAvailable), [false])
    }

    func testUnavailableTrackingDirectoryIsKept() throws {
        let defaults = makeTemporaryDefaults()
        let tracking = try TestSupport.makeTempDirectory()
        try FolderAccess(defaults: defaults).selectTrackingDirectory(at: tracking)
        try FileManager.default.removeItem(at: tracking)

        let restored = FolderAccess(defaults: defaults)

        XCTAssertNil(restored.trackingDirectoryURL)
        XCTAssertEqual(name(restored.unavailableTrackingDirectoryPath), tracking.lastPathComponent)
    }

    func testAddingTheSameFolderTwiceIsRejected() throws {
        let access = FolderAccess(defaults: makeTemporaryDefaults())
        let library = try TestSupport.makeTempDirectory()
        try access.addLocalLibrary(at: library)

        XCTAssertThrowsError(try access.addLocalLibrary(at: library))
        XCTAssertEqual(access.localLibraries.count, 1)
    }

    func testRemovedLibraryIsForgotten() throws {
        let defaults = makeTemporaryDefaults()
        let access = FolderAccess(defaults: defaults)
        try access.addLocalLibrary(at: try TestSupport.makeTempDirectory())

        access.removeLocalLibrary(at: 0)

        XCTAssertTrue(access.localLibraries.isEmpty)
        XCTAssertTrue(FolderAccess(defaults: defaults).localLibraries.isEmpty)
    }
}
