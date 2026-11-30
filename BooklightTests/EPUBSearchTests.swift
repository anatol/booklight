import WebKit
import XCTest
@testable import Booklight

@MainActor
final class EPUBSearchTests: XCTestCase {
    /// A web view whose page has a stand-in for the reader's search script that
    /// takes `delay` milliseconds to find 7 matches.
    private func makeWebView(searchDelay delay: Int) async throws -> WKWebView {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        webView.loadHTMLString("<html><body><p>alpha</p></body></html>", baseURL: nil)
        let deadline = Date().addingTimeInterval(10)
        while webView.isLoading || webView.url == nil {
            guard Date() < deadline else { throw XCTSkip("web view did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await webView.evaluateJavaScript(
            """
            window._bookSearch = {
              search: function(q) { var end = Date.now() + \(delay); while (Date.now() < end) {} return { count: 7 }; },
              clear: function() { return { count: 0 }; },
              goTo: function(i) {}
            };
            true;
            """)
        return webView
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(800))
    }

    func testSearchReportsMatches() async throws {
        // The proxy only holds the web view weakly, like the real view hierarchy.
        let webView = try await makeWebView(searchDelay: 0)
        let proxy = EPUBScrollProxy()
        proxy.webView = webView

        proxy.search(for: "alpha")
        try await settle()

        XCTAssertEqual(proxy.searchMatchCount, 7)
        XCTAssertFalse(proxy.isSearchInProgress)
        withExtendedLifetime(webView) {}
    }

    /// Escape during a slow search used to bring back "1 of 7" with no
    /// highlights, and Enter could then never re-run the search.
    func testClearingDuringASlowSearchDropsItsResult() async throws {
        let webView = try await makeWebView(searchDelay: 300)
        let proxy = EPUBScrollProxy()
        proxy.webView = webView

        proxy.search(for: "alpha")
        proxy.clearSearch()
        try await settle()

        XCTAssertEqual(proxy.searchMatchCount, 0)
        XCTAssertFalse(proxy.isSearchInProgress)
        XCTAssertEqual(proxy.lastSearchText, "alpha", "kept to pre-fill the next search")
        withExtendedLifetime(webView) {}
    }
}
