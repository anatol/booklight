import XCTest
@testable import Booklight

final class BookSortingTests: XCTestCase {
    private let baseDate = Date(timeIntervalSince1970: 10_000)

    func testSortOtherBooksByModificationTimeNewestFirst() {
        let older = makeBook(
            id: "older",
            title: "Older",
            modifiedAt: baseDate.addingTimeInterval(-1_000)
        )
        let newer = makeBook(
            id: "newer",
            title: "Newer",
            modifiedAt: baseDate
        )

        let sorted = LibrarySearch.sortOtherBooks([older, newer], using: .modifiedAt)

        XCTAssertEqual(sorted.map(\.id), ["newer", "older"])
    }

    func testSortOtherBooksByDateAddedNewestFirst() {
        // Added recently, though the file itself is old (e.g. copied from a backup).
        let justAdded = makeBook(id: "just-added", title: "B", modifiedAt: baseDate.addingTimeInterval(-90_000), addedAt: baseDate)
        let addedLongAgo = makeBook(id: "long-ago", title: "A", modifiedAt: baseDate, addedAt: baseDate.addingTimeInterval(-5_000))

        let sorted = LibrarySearch.sortOtherBooks([addedLongAgo, justAdded], using: .addedAt)

        XCTAssertEqual(sorted.map(\.id), ["just-added", "long-ago"])
    }

    func testSortOtherBooksKeepsSearchRelevanceAheadOfSelectedSort() {
        let betterMatch = makeBook(
            id: "best-match",
            title: "Alpha",
            modifiedAt: baseDate.addingTimeInterval(-10_000)
        )
        let newerButWorseMatch = makeBook(
            id: "worse-match",
            title: "The Alpha Handbook",
            modifiedAt: baseDate
        )

        let sorted = LibrarySearch.sortOtherBooks(
            [newerButWorseMatch, betterMatch],
            using: .modifiedAt,
            query: "alp"
        )

        XCTAssertEqual(sorted.map(\.id), ["best-match", "worse-match"])
    }

    private func makeBook(
        id: String,
        title: String,
        modifiedAt: Date,
        addedAt: Date? = nil,
        lastOpenedAt: Date? = nil
    ) -> Book {
        Book(
            id: id,
            title: title,
            fileURL: URL(fileURLWithPath: "/tmp/\(id).pdf"),
            format: .pdf,
            fileSize: 1_024,
            addedAt: addedAt ?? modifiedAt,
            modifiedAt: modifiedAt,
            progressState: lastOpenedAt.map {
                BookProgressState.pdf(
                    bookID: id,
                    pageIndex: 0,
                    pageCount: 10,
                    lastOpenedAt: $0
                )
            }
        )
    }
}
