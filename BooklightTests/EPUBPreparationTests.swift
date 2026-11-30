import XCTest
import os
@testable import Booklight

final class EPUBPreparationTests: XCTestCase {
    /// A book with a unique id, whose extraction is removed after the test.
    private func makeBook(chapters: Int) throws -> Book {
        let url = try TestSupport.makeTempDirectory().appending(path: "Book.epub")
        try EPUBFixture.write(to: url, chapters: chapters)
        let id = "test-\(UUID().uuidString)"
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: "EPUBCache/\(id)", directoryHint: .isDirectory)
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
