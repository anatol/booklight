import XCTest
@testable import Booklight

final class FuzzyScoreTests: XCTestCase {
    private func score(_ query: String, _ title: String) -> Int? {
        LibrarySearch.fuzzyScore(query: LibrarySearch.normalized(query), candidate: title)
    }

    func testNormalizationFoldsCaseDiacriticsAndPunctuation() {
        XCTAssertEqual(LibrarySearch.normalized("  Café—Déjà Vu!! "), "cafe deja vu")
    }

    func testNormalizationKeepsLettersOfEveryScript() {
        // "й" folds to "и" like any other diacritic.
        XCTAssertEqual(LibrarySearch.normalized("Война и мир"), "воина и мир")
        XCTAssertEqual(LibrarySearch.normalized("Οδύσσεια!"), "οδυσσεια")
        XCTAssertEqual(LibrarySearch.normalized("三体 (2008)"), "三体 2008")
    }

    func testNonLatinTitlesMatch() {
        XCTAssertNotNil(score("мир", "Война и мир"))
        XCTAssertNotNil(score("Война", "Война и мир"))
        XCTAssertNotNil(score("三", "三体"))
        XCTAssertNil(score("толстой", "Война и мир"))
    }

    /// A query in another script used to normalize to "" and match every book.
    func testNonLatinQueryFiltersTheLibrary() {
        func book(_ title: String) -> Book {
            Book(
                id: title, title: title, fileURL: URL(fileURLWithPath: "/tmp/\(title).epub"), format: .epub, fileSize: 1,
                addedAt: .distantPast, modifiedAt: .distantPast, progressState: nil)
        }
        let sections = LibrarySearch.sections(of: [book("Война и мир"), book("Anna Karenina")], query: "война", sort: .title)

        XCTAssertEqual(sections.other.map(\.title), ["Война и мир"])
    }

    func testEmptyQueryMatchesEverythingAndNothingMatchesEmptyCandidates() {
        XCTAssertEqual(LibrarySearch.fuzzyScore(query: "", searchKey: "anything"), 0)
        XCTAssertEqual(LibrarySearch.fuzzyScore(query: "", searchKey: ""), 0)
        XCTAssertNil(LibrarySearch.fuzzyScore(query: "a", searchKey: ""))
    }

    func testSubstringBeatsSubsequenceAndEarlierBeatsLater() {
        let prefix = score("swift", "Swift Programming")
        let later = score("swift", "Learning Swift")
        let subsequence = score("swpr", "Swift Programming")

        XCTAssertNotNil(prefix)
        XCTAssertNotNil(later)
        XCTAssertNotNil(subsequence)
        XCTAssertGreaterThan(prefix!, later!)
        XCTAssertGreaterThan(later!, subsequence!)
    }

    func testCharactersMustAppearInOrder() {
        XCTAssertNotNil(score("abc", "a big cat"))
        XCTAssertNil(score("cba", "abc"))
        XCTAssertNil(score("xyz", "Swift Programming"))
    }

    func testTighterSubsequenceScoresHigher() {
        let tight = score("fcv", "Foundations of Computer Vision")
        let loose = score("fcv", "Fundamental Principles Of Machine Learning And Statistical Computing")
        XCTAssertNotNil(tight)
        if let loose { XCTAssertGreaterThan(tight!, loose) }
    }
}
