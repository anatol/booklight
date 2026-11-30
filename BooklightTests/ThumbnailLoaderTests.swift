import XCTest
@testable import Booklight

@MainActor
final class ThumbnailLoaderTests: XCTestCase {
    func testCoversAreSmallJPEGsServedFromMemoryAfterwards() async throws {
        let url = try TestSupport.makeTempDirectory().appending(path: "Cover.pdf")
        try PDFSearchTests.makePDF(pages: ["Cover page"]).write(to: url)
        let id = "test-\(UUID().uuidString)"
        addTeardownBlock {
            for fileExtension in ["jpg", "png"] {
                try? FileManager.default.removeItem(at: ThumbnailLoader.directory.appending(path: "\(id).\(fileExtension)"))
            }
        }

        let first = await ThumbnailLoader.thumbnail(bookID: id, fileURL: url, scale: 2)
        try XCTSkipIf(first == nil, "QuickLook made no thumbnail in this environment")
        let image = try XCTUnwrap(first)

        // At most the requested size: they used to be generated three times larger.
        XCTAssertLessThanOrEqual(image.size.width * image.scale, ThumbnailLoader.size.width * 2 + 1)
        XCTAssertLessThanOrEqual(image.size.height * image.scale, ThumbnailLoader.size.height * 2 + 1)
        let stored = try Data(contentsOf: ThumbnailLoader.directory.appending(path: "\(id).jpg"))
        XCTAssertEqual(Array(stored.prefix(2)), [0xFF, 0xD8], "stored as JPEG")

        let second = await ThumbnailLoader.thumbnail(bookID: id, fileURL: url, scale: 2)
        XCTAssertTrue(second === image, "served from the memory cache")
    }

    /// A file QuickLook can't render gets its file icon, which has transparency
    /// that JPEG would turn black.
    func testFileIconsAreStoredAsPNG() async throws {
        let url = try TestSupport.makeTempDirectory().appending(path: "Notes.unknownformat")
        try Data("not a book".utf8).write(to: url)
        let id = "test-\(UUID().uuidString)"
        addTeardownBlock {
            for fileExtension in ["jpg", "png"] {
                try? FileManager.default.removeItem(at: ThumbnailLoader.directory.appending(path: "\(id).\(fileExtension)"))
            }
        }

        let icon = await ThumbnailLoader.thumbnail(bookID: id, fileURL: url, scale: 2)
        try XCTSkipIf(icon == nil, "QuickLook made no icon in this environment")

        let stored = try Data(contentsOf: ThumbnailLoader.directory.appending(path: "\(id).png"))
        XCTAssertEqual(Array(stored.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "stored as PNG")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ThumbnailLoader.directory.appending(path: "\(id).jpg").path(percentEncoded: false)))
    }
}
