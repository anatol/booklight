import XCTest
@testable import Booklight

final class BookProgressTests: XCTestCase {
    private let oldDate = Date(timeIntervalSince1970: 1_000)
    private let newDate = Date(timeIntervalSince1970: 2_000)

    func testPDFProgressNormalization() {
        let state = BookProgressState.pdf(
            bookID: "test-pdf",
            pageIndex: 5,
            pageCount: 10,
            pageOffsetY: 0.5,
            lastOpenedAt: oldDate
        )

        // 10 pages -> 9 intervals. (5 + 0.5) / 9 = 5.5 / 9 = 0.6111
        XCTAssertEqual(state.progress, 0.6111, accuracy: 0.001)
        XCTAssertEqual(state.pdfPageIndex, 5)
        XCTAssertEqual(state.pdfPageOffsetY, 0.5)
        XCTAssertFalse(state.isFinished)
    }

    func testEPUBProgressNormalization() {
        let state = BookProgressState.epub(
            bookID: "test-epub",
            chapterIndex: 3,
            chapterPath: "chapter3.html",
            chapterProgress: 0.4,
            overallProgress: 0.9991,  // Should trigger isFinished
            lastOpenedAt: oldDate
        )

        XCTAssertEqual(state.progress, 1.0)
        XCTAssertTrue(state.isFinished)
        XCTAssertEqual(state.epubChapterIndex, 3)
    }

    func testPDFReadingPositionClampsValuesBeforeComputingProgress() {
        let position = PDFReadingPosition(pageIndex: 99, pageCount: 10, pageOffsetY: 1.5)

        XCTAssertEqual(position.pageIndex, 9)
        XCTAssertEqual(position.pageCount, 10)
        XCTAssertEqual(position.pageOffsetY, 1)
        XCTAssertEqual(position.progress, 1)
    }

    func testSinglePagePDFProgressFollowsTheOffset() {
        XCTAssertEqual(PDFReadingPosition(pageIndex: 0, pageCount: 1, pageOffsetY: 0).progress, 0)
        XCTAssertEqual(PDFReadingPosition(pageIndex: 0, pageCount: 1, pageOffsetY: 0.5).progress, 0.5)
        XCTAssertEqual(PDFReadingPosition(pageIndex: 0, pageCount: 1, pageOffsetY: 1).progress, 1)
        XCTAssertFalse(BookProgressState.pdf(bookID: "one", pageIndex: 0, pageCount: 1, lastOpenedAt: oldDate).isFinished)
    }

    func testEndOfTheLastPageIsFinished() {
        let state = BookProgressState.pdf(bookID: "end", pageIndex: 9, pageCount: 10, pageOffsetY: 1, lastOpenedAt: oldDate)
        XCTAssertEqual(state.progress, 1)
        XCTAssertTrue(state.isFinished)
    }

    func testMergeStatesPrefersMostRecentlyUpdatedPosition() {
        var olderState = BookProgressState.pdf(
            bookID: "merge",
            pageIndex: 2,
            pageCount: 10,
            lastOpenedAt: oldDate
        )
        olderState.updatedAt = oldDate

        var newerState = BookProgressState.pdf(
            bookID: "merge",
            pageIndex: 5,
            pageCount: 10,
            lastOpenedAt: newDate
        )
        newerState.updatedAt = newDate

        let merged = ProgressStore.mergeStates(local: olderState, remote: newerState)

        XCTAssertEqual(merged.pdfPageIndex, 5)
        XCTAssertEqual(merged.lastOpenedAt, newDate)
        XCTAssertEqual(merged.updatedAt, newDate)
    }

    func testMergeStatesKeepsNewestEPUBFontSizePreference() {
        var olderState = BookProgressState.epub(
            bookID: "merge-font",
            chapterIndex: 1,
            chapterPath: "chapter1.html",
            chapterProgress: 0.2,
            overallProgress: 0.2,
            lastOpenedAt: oldDate,
            fontSizePercent: 110
        )
        olderState.updatedAt = oldDate

        var newerState = olderState
        newerState.updatedAt = newDate
        newerState.epubFontSizePercent = 130

        let merged = ProgressStore.mergeStates(local: olderState, remote: newerState)

        XCTAssertEqual(merged.epubFontSizePercent, 130)
        XCTAssertEqual(merged.updatedAt, newDate)
    }

    func testMergeStatesAllowsNewerBackwardPosition() {
        var finishedState = BookProgressState.epub(
            bookID: "merge-finished",
            chapterIndex: 3,
            chapterPath: "chapter3.html",
            chapterProgress: 1,
            overallProgress: 1,
            lastOpenedAt: oldDate
        )
        finishedState.updatedAt = oldDate

        var newerUnfinishedState = BookProgressState.pdf(
            bookID: "merge-finished",
            pageIndex: 1,
            pageCount: 10,
            lastOpenedAt: newDate
        )
        newerUnfinishedState.updatedAt = newDate

        let merged = ProgressStore.mergeStates(local: finishedState, remote: newerUnfinishedState)

        XCTAssertFalse(merged.isFinished)
        XCTAssertEqual(merged.pdfPageIndex, 1)
        XCTAssertEqual(merged.lastOpenedAt, newDate)
        XCTAssertEqual(merged.updatedAt, newDate)
    }

    func testSamePositionToleratesRestoreJitterOnly() {
        let pdf = BookProgressState.pdf(bookID: "b", pageIndex: 4, pageCount: 10, pageOffsetY: 0.30, lastOpenedAt: oldDate)
        XCTAssertTrue(pdf.hasSamePosition(as: .pdf(bookID: "b", pageIndex: 4, pageCount: 10, pageOffsetY: 0.302, lastOpenedAt: newDate)))
        XCTAssertFalse(pdf.hasSamePosition(as: .pdf(bookID: "b", pageIndex: 4, pageCount: 10, pageOffsetY: 0.35, lastOpenedAt: newDate)))
        XCTAssertFalse(pdf.hasSamePosition(as: .pdf(bookID: "b", pageIndex: 5, pageCount: 10, pageOffsetY: 0.30, lastOpenedAt: newDate)))

        let epub = BookProgressState.epub(
            bookID: "e", chapterIndex: 2, chapterPath: "c", chapterProgress: 0.5, overallProgress: 0.4, lastOpenedAt: oldDate)
        XCTAssertTrue(
            epub.hasSamePosition(
                as: .epub(bookID: "e", chapterIndex: 2, chapterPath: "c", chapterProgress: 0.5005, overallProgress: 0.4, lastOpenedAt: newDate)))
        XCTAssertFalse(
            epub.hasSamePosition(
                as: .epub(bookID: "e", chapterIndex: 2, chapterPath: "c", chapterProgress: 0.53, overallProgress: 0.4, lastOpenedAt: newDate)))
        XCTAssertFalse(
            epub.hasSamePosition(
                as: .epub(bookID: "e", chapterIndex: 3, chapterPath: "d", chapterProgress: 0.5, overallProgress: 0.6, lastOpenedAt: newDate)))

        // A record without a position has nothing to compare with.
        XCTAssertFalse(BookProgressState.initial(bookID: "b").hasSamePosition(as: pdf))
    }

    func testCanonicalProgressStateFileNameFilter() {
        let validLower = String(repeating: "a", count: 64) + ".json"
        let validUpper = String(repeating: "B", count: 64) + ".json"
        let syncConflict = String(repeating: "c", count: 64) + ".sync-conflict-20260428-192614-XL4MEVC.json"
        let wrongExt = String(repeating: "d", count: 64) + ".txt"
        let wrongLength = String(repeating: "e", count: 63) + ".json"

        XCTAssertTrue(ProgressStore.isCanonicalProgressStateFileName(validLower))
        XCTAssertTrue(ProgressStore.isCanonicalProgressStateFileName(validUpper))
        XCTAssertFalse(ProgressStore.isCanonicalProgressStateFileName(syncConflict))
        XCTAssertFalse(ProgressStore.isCanonicalProgressStateFileName(wrongExt))
        XCTAssertFalse(ProgressStore.isCanonicalProgressStateFileName(wrongLength))
    }

    func testTrackingDirectoryContainmentUsesPathComponents() {
        let trackingDirectory = URL(fileURLWithPath: "/tmp/Books")
        let bookInsideTrackingDirectory = URL(fileURLWithPath: "/tmp/Books/books/example.pdf")
        let bookInSiblingDirectory = URL(fileURLWithPath: "/tmp/BooksExtra/books/example.pdf")

        XCTAssertTrue(TrackingLayout.isFileURL(bookInsideTrackingDirectory, containedInDirectory: trackingDirectory))
        XCTAssertFalse(TrackingLayout.isFileURL(bookInSiblingDirectory, containedInDirectory: trackingDirectory))
    }
}
