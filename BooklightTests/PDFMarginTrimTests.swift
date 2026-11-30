import PDFKit
import XCTest
@testable import Booklight

@MainActor
final class PDFMarginTrimTests: XCTestCase {
    private let pageRect = CGRect(x: 0, y: 0, width: 300, height: 400)

    /// A three-page document with the given strings drawn at the given points
    /// (UIKit coordinates: origin top-left) on every page.
    private func document(_ texts: [(String, CGPoint)]) -> PDFDocument {
        let data = UIGraphicsPDFRenderer(bounds: pageRect).pdfData { context in
            for _ in 0..<3 {
                context.beginPage()
                for (text, point) in texts {
                    (text as NSString).draw(at: point, withAttributes: [.font: UIFont.systemFont(ofSize: 10)])
                }
            }
        }
        return PDFDocument(data: data)!
    }

    private func trim(_ document: PDFDocument) -> CGRect {
        PDFReaderRepresentable.Coordinator.trimSideMargins(of: document)
        return document.page(at: 1)!.bounds(for: .cropBox)
    }

    /// A narrow column of text in the middle of a wide page.
    private let column: [(String, CGPoint)] = [
        ("Column text line one", CGPoint(x: 110, y: 60)),
        ("Column text line two", CGPoint(x: 110, y: 200)),
    ]

    func testWideMarginsAreTrimmedToTheText() {
        let crop = trim(document(column))

        XCTAssertGreaterThan(crop.minX, 90)
        XCTAssertLessThan(crop.maxX, 230)
        // Only the sides change, so saved positions within a page stay valid.
        XCTAssertEqual(crop.minY, 0)
        XCTAssertEqual(crop.height, 400)
    }

    func testNarrowMarginsAreLeftAlone() {
        let crop = trim(document([("Left", CGPoint(x: 6, y: 60)), ("Right", CGPoint(x: 268, y: 60))]))

        XCTAssertEqual(crop, pageRect)
    }

    func testExistingCropBoxIsNarrowedNotReplaced() {
        // Printer's slug text in the bleed area, below the crop box.
        let doc = document(column + [("SLUG job 1234 page 1 printed 2026-11-30", CGPoint(x: 2, y: 384))])
        let printCrop = CGRect(x: 20, y: 30, width: 260, height: 340)
        for index in 0..<doc.pageCount {
            doc.page(at: index)!.setBounds(printCrop, for: .cropBox)
        }

        let crop = trim(doc)

        XCTAssertEqual(crop.minY, printCrop.minY)
        XCTAssertEqual(crop.height, printCrop.height)
        XCTAssertGreaterThanOrEqual(crop.minX, printCrop.minX)
        XCTAssertLessThanOrEqual(crop.maxX, printCrop.maxX)
        XCTAssertGreaterThan(crop.minX, 90, "trimmed to the column, ignoring the slug outside the crop box")
    }

    func testPagesWithoutTextOrRotatedAreUntouched() {
        XCTAssertEqual(trim(document([])), pageRect)

        let rotated = document(column)
        for index in 0..<rotated.pageCount {
            rotated.page(at: index)!.rotation = 90
        }
        XCTAssertEqual(trim(rotated), pageRect)
    }
}
