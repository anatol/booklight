import XCTest
import os
@testable import Booklight

final class EPUBPreparationTests: XCTestCase {
    /// A book with a unique id, whose extraction is removed after the test.
    private func makeBook(chapters: Int) throws -> Book {
        let url = try TestSupport.makeTempDirectory().appending(path: "Book.epub")
        try EPUBFixture.write(to: url, chapters: chapters)
        let id = "test-\(UUID().uuidString)"
        let cache = EPUBPreparation.cacheRoot.appending(path: id, directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: cache) }
        return Book(
            id: id, title: "Book", fileURL: url, format: .epub, fileSize: 0, addedAt: .now, modifiedAt: .now, progressState: nil)
    }

    func testPreparedDocumentHasEveryChapter() async throws {
        let book = try makeBook(chapters: 3)

        let document = try await EPUBPreparation.prepare(for: book, sourceURL: book.fileURL)
        let html = try String(contentsOf: document.combinedHTMLURL, encoding: .utf8)

        XCTAssertEqual(document.spine.count, 3)
        for chapter in 0..<3 {
            XCTAssertTrue(html.contains("Marker \(chapter) end"), "chapter \(chapter)")
        }
    }

    /// The extraction folder is named after the content hash, so a finished
    /// one is reused even when the file's date changes (as it can for the copy
    /// in the tracking directory), and opening refreshes its date for pruning.
    func testReopeningReusesTheExtractionAndRecordsTheOpen() async throws {
        let book = try makeBook(chapters: 2)
        let first = try await EPUBPreparation.prepare(for: book, sourceURL: book.fileURL)
        let chapter = first.spine[0].url
        try Data("<html><body><p>Edited in the cache</p></body></html>".utf8).write(to: chapter)
        let marker = first.extractedRootURL.appending(path: ".extracted")
        let longAgo = Date(timeIntervalSinceNow: -90 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: marker.path(percentEncoded: false))
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: book.fileURL.path(percentEncoded: false))

        _ = try await EPUBPreparation.prepare(for: book, sourceURL: book.fileURL)

        XCTAssertEqual(try String(contentsOf: chapter, encoding: .utf8), "<html><body><p>Edited in the cache</p></body></html>")
        let openedAt = try XCTUnwrap(marker.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        XCTAssertGreaterThan(openedAt, Date(timeIntervalSinceNow: -60))
    }

    // MARK: - Cache housekeeping

    private func makeExtraction(_ name: String, in root: URL, marker: String?, openedDaysAgo days: Double, files: [String] = []) throws -> URL {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in files {
            try Data().write(to: folder.appending(path: file))
        }
        let date = Date(timeIntervalSinceNow: -days * 24 * 3600)
        if let marker {
            let markerURL = folder.appending(path: marker)
            try Data().write(to: markerURL)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: markerURL.path(percentEncoded: false))
        }
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: folder.path(percentEncoded: false))
        return folder
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    func testPruningDropsBooksNotOpenedForAMonthAndOutdatedCombinedDocuments() async throws {
        let root = try TestSupport.makeTempDirectory()
        let stale = try makeExtraction(TestSupport.bookID("a"), in: root, marker: ".extracted", openedDaysAgo: 40)
        let legacyStale = try makeExtraction(TestSupport.bookID("b"), in: root, marker: ".version", openedDaysAgo: 40)
        let unfinished = try makeExtraction(TestSupport.bookID("c"), in: root, marker: nil, openedDaysAgo: 40)
        let recent = try makeExtraction(
            TestSupport.bookID("d"), in: root, marker: ".extracted", openedDaysAgo: 2,
            files: ["_combined-v10.html", EPUBCombiner.combinedFileName, "chapter.xhtml"])

        await EPUBPreparation.pruneCache(at: root)

        XCTAssertFalse(exists(stale))
        XCTAssertFalse(exists(legacyStale))
        XCTAssertFalse(exists(unfinished))
        XCTAssertTrue(exists(recent))
        XCTAssertFalse(exists(recent.appending(path: "_combined-v10.html")))
        XCTAssertTrue(exists(recent.appending(path: EPUBCombiner.combinedFileName)))
        XCTAssertTrue(exists(recent.appending(path: "chapter.xhtml")))
    }

    func testLegacyExtractionsMoveAndOtherFoldersStay() throws {
        let legacyRoot = try TestSupport.makeTempDirectory()
        let root = try TestSupport.makeTempDirectory().appending(path: "EPUBCache", directoryHint: .isDirectory)
        _ = try makeExtraction(TestSupport.bookID("e"), in: legacyRoot, marker: ".version", openedDaysAgo: 1, files: ["c.xhtml"])
        let unfinished = try makeExtraction(TestSupport.bookID("f"), in: legacyRoot, marker: nil, openedDaysAgo: 1)
        let foreign = try makeExtraction("SomeOtherAppsData", in: legacyRoot, marker: ".version", openedDaysAgo: 1)

        EPUBPreparation.migrateLegacyCache(from: legacyRoot, to: root)

        XCTAssertTrue(exists(root.appending(path: "\(TestSupport.bookID("e"))/c.xhtml")))
        XCTAssertFalse(exists(legacyRoot.appending(path: TestSupport.bookID("e"))))
        XCTAssertTrue(exists(unfinished), "not clearly ours")
        XCTAssertTrue(exists(foreign), "not ours")
    }

    // MARK: - KeyedSerialQueue

    /// Collects events from concurrently running work.
    private final class EventLog: Sendable {
        private let events = OSAllocatedUnfairLock(initialState: [String]())
        func append(_ event: String) { events.withLock { $0.append(event) } }
        var all: [String] { events.withLock { $0 } }
    }

    private struct Failure: Error {}

    /// Preparing one book twice at once (reopening it while it is still being
    /// extracted, two windows) must not interleave: the second run would wipe
    /// the first one's half-extracted folder.
    func testRunsWithTheSameKeyNeverOverlapEvenAfterAFailure() async throws {
        let queue = KeyedSerialQueue()
        let log = EventLog()

        async let first: Void = queue.run(key: "book") {
            log.append("first start")
            Thread.sleep(forTimeInterval: 0.2)
            log.append("first end")
            throw Failure()
        }
        try await Task.sleep(for: .milliseconds(50))
        async let second: Void = queue.run(key: "book") {
            log.append("second start")
            log.append("second end")
        }

        _ = try? await first
        try await second
        XCTAssertEqual(log.all, ["first start", "first end", "second start", "second end"])
    }

    func testRunsWithDifferentKeysProceedInParallel() async throws {
        let queue = KeyedSerialQueue()
        let log = EventLog()

        async let first: Void = queue.run(key: "a") {
            log.append("a start")
            Thread.sleep(forTimeInterval: 0.3)
            log.append("a end")
        }
        try await Task.sleep(for: .milliseconds(50))
        async let second: Void = queue.run(key: "b") {
            log.append("b start")
            log.append("b end")
        }

        try await (first, second)
        XCTAssertEqual(log.all, ["a start", "b start", "b end", "a end"])
    }
}
