import PDFKit
import XCTest
@testable import Booklight

@MainActor
final class PDFPositionTests: XCTestCase {
    /// A PDF view in an on-screen window whose top safe-area inset stands in for
    /// the Mac title bar the reader scrolls under.
    private func makeVisiblePDFView(pages: Int, topInset: CGFloat) async throws -> (PDFView, UIWindow) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let controller = UIViewController()
        controller.additionalSafeAreaInsets = UIEdgeInsets(top: topInset, left: 0, bottom: 0, right: 0)
        let pdfView = PDFView(frame: controller.view.bounds)
        pdfView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.document = PDFDocument(data: PDFSearchTests.makePDF(pages: (0..<pages).map { "Page \($0)" }))
        controller.view.addSubview(pdfView)
        window.rootViewController = controller
        window.isHidden = false
        addTeardownBlock { @MainActor in window.isHidden = true }
        // Let PDFKit lay out and scale the pages.
        try await Task.sleep(for: .milliseconds(300))
        return (pdfView, window)
    }

    /// A saved position must come back exactly, or every reopen drifts (it used
    /// to land a few lines early when the view had a top inset).
    func testPositionsRoundTripUnderATopInset() async throws {
        let (pdfView, window) = try await makeVisiblePDFView(pages: 6, topInset: 41)

        for (page, offset) in [(0, 0.3), (2, 0.0), (3, 0.62), (1, 0.05)] {
            pdfView.go(toPageIndex: page, offsetY: offset)
            let position = try XCTUnwrap(pdfView.readingPosition())
            XCTAssertEqual(position.pageIndex, page, "page for \(page)/\(offset)")
            XCTAssertEqual(position.pageOffsetY, offset, accuracy: 0.002, "offset for \(page)/\(offset)")
        }
        withExtendedLifetime(window) {}
    }

    func testScrolledToTheEndCountsAsTheEndOfTheBook() async throws {
        let (pdfView, window) = try await makeVisiblePDFView(pages: 3, topInset: 0)
        let scrollView = try XCTUnwrap(pdfView.documentScrollView)

        scrollView.setContentOffset(
            CGPoint(x: 0, y: scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height),
            animated: false)

        let position = try XCTUnwrap(pdfView.readingPosition())
        XCTAssertEqual(position.pageIndex, 2)
        XCTAssertEqual(position.progress, 1)
        withExtendedLifetime(window) {}
    }
}
