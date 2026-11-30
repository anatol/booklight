import XCTest
@testable import Booklight

final class EPUBCombinerTests: XCTestCase {
    func testSelfClosingNonVoidTagsAreExpanded() {
        let html = #"<div class="a"/><span/><a id="x"/><br/><img src="p.png"/><p>kept</p>"#
        let result = EPUBCombiner.expandSelfClosingTags(in: html)

        XCTAssertEqual(
            result, #"<div class="a"></div><span></span><a id="x"></a><br/><img src="p.png"/><p>kept</p>"#)
    }

    func testExtractBodyReturnsInnerContent() {
        let html = "<html><head><title>t</title></head><BODY class='x'><p>hi</p></BODY></html>"
        XCTAssertEqual(EPUBCombiner.extractBody(from: html).trimmingCharacters(in: .whitespacesAndNewlines), "<p>hi</p>")
        XCTAssertEqual(EPUBCombiner.extractBody(from: "<p>no body</p>"), "<p>no body</p>")
    }

    func testRewriteResourcePathsMakesPathsRootRelative() {
        let html = ##"<img src="../images/a.png"><a href="ch2.xhtml#s">x</a><a href='http://example.com/x'>y</a><a href="#local">z</a>"##
        let result = EPUBCombiner.rewriteResourcePaths(in: html, chapterDir: "OEBPS/text/")

        // `..` is left for the web view to resolve.
        XCTAssertTrue(result.contains(#"src="OEBPS/text/../images/a.png""#), result)
        XCTAssertTrue(result.contains(#"href="OEBPS/text/ch2.xhtml#s""#), result)
        // External links and in-page fragments are left alone.
        XCTAssertTrue(result.contains("http://example.com/x"), result)
        XCTAssertTrue(result.contains(##"href="#local""##), result)
    }

    func testRewriteLeavesEveryURLSchemeAlone() {
        let html = #"<a href="mailto:a@b.org">m</a><a href="tel:+1555">t</a><a href="HTTPS://x.org">h</a><img src="data:image/png;base64,AA=="><img src="httpdocs/a.png">"#
        let result = EPUBCombiner.rewriteResourcePaths(in: html, chapterDir: "OEBPS/text/")

        XCTAssertTrue(result.contains(#"href="mailto:a@b.org""#), result)
        XCTAssertTrue(result.contains(#"href="tel:+1555""#), result)
        XCTAssertTrue(result.contains(#"href="HTTPS://x.org""#), result)
        XCTAssertTrue(result.contains(#"src="data:image/png;base64,AA==""#), result)
        // A relative path that merely starts with "http" is still rewritten.
        XCTAssertTrue(result.contains(#"src="OEBPS/text/httpdocs/a.png""#), result)
    }

    func testOnlyAttributesInsideTagsAreRewritten() {
        let html = #"""
            <p>Write href="index.html" in your link.</p><pre>&lt;img src="logo.png"&gt;</pre>
            <img alt="a > b" src="x.png"/><img data-src="lazy.png"/>
            <svg><image xlink:href="../img/c.jpg"/></svg><a
              href='it"s.xhtml'>q</a>
            """#
        let result = EPUBCombiner.rewriteResourcePaths(in: html, chapterDir: "OEBPS/text/")

        XCTAssertTrue(result.contains(#"Write href="index.html" in"#), result)
        XCTAssertTrue(result.contains(#"&lt;img src="logo.png"&gt;"#), result)
        XCTAssertTrue(result.contains(#"<img alt="a > b" src="OEBPS/text/x.png"/>"#), result)
        XCTAssertTrue(result.contains(#"data-src="lazy.png""#), result)
        XCTAssertTrue(result.contains(#"xlink:href="OEBPS/text/../img/c.jpg""#), result)
        XCTAssertTrue(result.contains(#"href='OEBPS/text/it"s.xhtml'"#), result)
    }

    func testChapterDecodingFallsBackFromUTF8() {
        XCTAssertEqual(EPUBCombiner.decodeChapter(Data("<p>déjà</p>".utf8)), "<p>déjà</p>")

        // Declared Latin-1.
        let declared = #"<?xml version="1.0" encoding="ISO-8859-1"?><p>Café</p>"#.data(using: .isoLatin1)!
        XCTAssertTrue(EPUBCombiner.decodeChapter(declared).hasSuffix("<p>Café</p>"))

        // Undeclared Windows-1252, including its curly quotes (0x93/0x94).
        let undeclared = Data([0x3C, 0x70, 0x3E, 0x93, 0x63, 0x61, 0x66, 0xE9, 0x94, 0x3C, 0x2F, 0x70, 0x3E])
        XCTAssertEqual(EPUBCombiner.decodeChapter(undeclared), "<p>“café”</p>")

        // UTF-16 with a byte order mark.
        let utf16 = "<p>Ωmega</p>".data(using: .utf16)!
        XCTAssertEqual(EPUBCombiner.decodeChapter(utf16), "<p>Ωmega</p>")
    }

    func testPathComponentsAreEncodedForURLReferences() {
        XCTAssertEqual(EPUBCombiner.encodePathComponent("ch 2#3?.xhtml"), "ch%202%233%3F.xhtml")
        XCTAssertEqual(EPUBCombiner.encodePathComponent("100%.xhtml"), "100%25.xhtml")
        XCTAssertEqual(EPUBCombiner.encodePathComponent("chapter-1_a.xhtml"), "chapter-1_a.xhtml")
    }

    func testRewriteIsANoOpForChaptersAtTheRoot() {
        let html = #"<img src="a.png">"#
        XCTAssertEqual(EPUBCombiner.rewriteResourcePaths(in: html, chapterDir: ""), html)
    }

    func testStylesheetsAreCollectedOnceInOrder() {
        var paths: [String] = []
        EPUBCombiner.collectStylesheets(
            from: #"<link rel="stylesheet" href="../css/a.css"/><link href='b.css' rel='stylesheet' type='text/css'><link rel="icon" href="i.png">"#,
            chapterDir: "OEBPS/text/", into: &paths)
        EPUBCombiner.collectStylesheets(
            from: #"<link rel="stylesheet" href="../css/a.css"/>"#, chapterDir: "OEBPS/text/", into: &paths)

        XCTAssertEqual(paths, ["OEBPS/text/../css/a.css", "OEBPS/text/b.css"])
    }

    func testImagesGetLazyLoadingUnlessAlreadySet() {
        let result = EPUBCombiner.addLazyLoading(to: #"<img src="a.png"><img src="b.png" loading="eager">"#)

        XCTAssertTrue(result.contains(#"<img loading="lazy" src="a.png">"#) || result.contains("loading=\"lazy\""), result)
        XCTAssertEqual(result.components(separatedBy: "loading=").count - 1, 2, result)
        XCTAssertTrue(result.contains(#"loading="eager""#))
    }

    func testAttributeEscaping() {
        XCTAssertEqual(EPUBCombiner.escapeHTMLAttribute(#"a&b"<c>"#), "a&amp;b&quot;&lt;c&gt;")
    }
}
