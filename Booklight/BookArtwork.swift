import QuickLookThumbnailing
import SwiftUI
import os

struct BooklightIconView: View {
    var size: CGFloat

    var body: some View {
        Image("BooklightIcon")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct BookThumbnailView: View {
    @Environment(\.displayScale) private var displayScale

    let bookID: String
    let fileURL: URL?
    let format: BookFormat

    @State private var image: UIImage?
    private let defaultAspectRatio: CGFloat = 0.72

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(uiColor: .secondarySystemBackground), Color(uiColor: .tertiarySystemBackground)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                placeholder
            }
        }
        .aspectRatio(thumbnailAspectRatio, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.14))
        }
        .task(id: fileURL?.path()) {
            await loadThumbnail()
        }
    }

    private var thumbnailAspectRatio: CGFloat {
        guard let image, image.size.height > 0 else {
            return defaultAspectRatio
        }
        return image.size.width / image.size.height
    }

    private var placeholder: some View {
        VStack(spacing: 12) {
            Image(systemName: format.symbolName)
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(.secondary)

            Text(format == .pdf ? "PDF" : "EPUB")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private func loadThumbnail() async {
        guard let fileURL else {
            image = nil
            return
        }

        let loaded = await ThumbnailLoader.thumbnail(bookID: bookID, fileURL: fileURL, scale: displayScale)
        guard !Task.isCancelled else { return }
        image = loaded
    }
}

/// Produces book cover thumbnails: memory cache, then the on-disk cache, then
/// QuickLook generation. Runs off the main actor so disk reads, image decoding
/// and encoding don't stall scrolling.
enum ThumbnailLoader {
    /// Decoded covers, bounded by their size in bytes (NSCache also gives memory
    /// back under pressure). NSCache is thread-safe; it's only unchecked because
    /// it isn't annotated.
    private nonisolated(unsafe) static let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()

    /// Books QuickLook couldn't make anything for during this run, so scrolling
    /// past their cards doesn't ask again every time a card is recreated.
    private static let failedBookIDs = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Cards are 240 pt tall, so this leaves headroom without generating covers
    /// several times larger than they are ever drawn.
    static let size = CGSize(width: 240, height: 360)

    /// Bumped (from "thumbnails") when covers became smaller and mostly JPEG.
    static var directory: URL {
        AppPaths.cacheDirectory.appending(path: "thumbnails-v2", directoryHint: .isDirectory)
    }

    nonisolated static func thumbnail(bookID: String, fileURL: URL, scale: CGFloat) async -> UIImage? {
        let cacheKey = bookID as NSString
        if let cached = memoryCache.object(forKey: cacheKey) {
            return cached
        }
        guard !failedBookIDs.withLock({ $0.contains(bookID) }) else { return nil }

        // Decode now (not lazily at first draw on the main thread).
        for fileExtension in ["jpg", "png"] {
            let diskURL = directory.appending(path: "\(bookID).\(fileExtension)")
            if let data = try? Data(contentsOf: diskURL), let decoded = UIImage(data: data)?.preparingForDisplay() {
                remember(decoded, for: cacheKey)
                return decoded
            }
        }

        let request = QLThumbnailGenerator.Request(fileAt: fileURL, size: size, scale: scale, representationTypes: .all)
        request.iconMode = false
        request.minimumDimension = size.width / 2

        guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else {
            failedBookIDs.withLock { _ = $0.insert(bookID) }
            return nil
        }
        let generated = representation.uiImage
        // Covers are opaque, and as JPEG take a fraction of the space. A file
        // icon (for a book without a cover) has transparency, which JPEG lacks.
        let encoded =
            representation.type == .icon
            ? generated.pngData().map { ($0, "png") }
            : generated.jpegData(compressionQuality: 0.85).map { ($0, "jpg") }
        if let (data, fileExtension) = encoded {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appending(path: "\(bookID).\(fileExtension)"), options: .atomic)
        }
        remember(generated, for: cacheKey)
        return generated
    }

    private static func remember(_ image: UIImage, for key: NSString) {
        let bytes = image.size.width * image.scale * image.size.height * image.scale * 4
        memoryCache.setObject(image, forKey: key, cost: Int(bytes))
    }

    /// Deletes the covers cached before `directory` was introduced, which were
    /// three times larger and stored as PNG.
    static func removeLegacyThumbnails() {
        try? FileManager.default.removeItem(at: AppPaths.cacheDirectory.appending(path: "thumbnails", directoryHint: .isDirectory))
    }
}
