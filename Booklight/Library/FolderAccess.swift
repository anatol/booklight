import Foundation

/// A folder the user picked. `url` is nil while its bookmark can't be resolved,
/// e.g. because the drive is unplugged or the network share isn't mounted.
struct LibraryFolder: Identifiable, Hashable, Sendable {
    /// Where the folder was when it was last seen; shown while it's unavailable.
    let path: String
    let url: URL?

    var id: String { path }
    var isAvailable: Bool { url != nil }

    /// The path for display, with the home directory shown as "~".
    var displayPath: String { Self.displayPath(path) }

    static func displayPath(_ path: String) -> String {
        var path = path
        if path.hasSuffix("/") && path.count > 1 { path.removeLast() }
        let home = NSHomeDirectory()
        if path == home {
            return "~"
        } else if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

/// Persists the user-picked folders (tracking directory and local libraries) as
/// bookmarks and keeps their security scope open while the app runs.
///
/// A bookmark that can't be resolved (an unplugged drive, a share that isn't
/// mounted) is kept and retried, never dropped: dropping it would silently
/// forget the folder, or send the user back to first-run setup.
@MainActor
final class FolderAccess {
    private struct Entry {
        var bookmark: Data
        var path: String
        /// The URL bookmark resolution returned, whose security scope we hold;
        /// `stopAccessingSecurityScopedResource()` must be called on this object.
        var scopedURL: URL?
        /// Whether `startAccessingSecurityScopedResource()` succeeded.
        var isAccessing = false
        /// Debug launch-argument folders have no bookmark and aren't persisted.
        var isTransient = false

        /// The standardized URL the rest of the app works with.
        var url: URL? { scopedURL?.standardizedFileURL }
        var folder: LibraryFolder { LibraryFolder(path: path, url: url) }
    }

    private var tracking: Entry?
    private var libraries: [Entry] = []

    private let defaults: UserDefaults
    private let trackingBookmarkKey = "Booklight.trackingDirectoryBookmark"
    private let localLibrariesKey = "Booklight.localLibrariesBookmarks"

    #if targetEnvironment(macCatalyst)
        private let bookmarkCreationOptions: URL.BookmarkCreationOptions = [.withSecurityScope]
        private let bookmarkResolutionOptions: URL.BookmarkResolutionOptions = [.withSecurityScope]
    #else
        private let bookmarkCreationOptions: URL.BookmarkCreationOptions = []
        private let bookmarkResolutionOptions: URL.BookmarkResolutionOptions = []
    #endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        restore()
    }

    deinit {
        ([tracking].compactMap { $0 } + libraries).forEach { entry in
            if entry.isAccessing { entry.scopedURL?.stopAccessingSecurityScopedResource() }
        }
    }

    var trackingDirectoryURL: URL? { tracking?.url }

    /// The tracking directory's last known path while it can't be reached.
    var unavailableTrackingDirectoryPath: String? {
        guard let tracking, tracking.url == nil else { return nil }
        return tracking.path
    }

    var localLibraries: [LibraryFolder] { libraries.map(\.folder) }

    func selectTrackingDirectory(at url: URL) throws {
        let entry = try makeEntry(for: url)
        release(tracking)
        tracking = entry
        persist()
    }

    func addLocalLibrary(at url: URL) throws {
        let entry = try makeEntry(for: url)
        guard !libraries.contains(where: { $0.path == entry.path }) else {
            release(entry)
            throw LibraryError.alreadyAdded
        }
        libraries.append(entry)
        persist()
    }

    func removeLocalLibrary(at index: Int) {
        guard libraries.indices.contains(index) else { return }
        release(libraries.remove(at: index))
        persist()
    }

    /// Re-resolves folders that were unavailable and marks folders that can no
    /// longer be reached as unavailable. Returns whether anything changed.
    @discardableResult
    func updateAvailability() -> Bool {
        var changed = false
        func update(_ entry: inout Entry) {
            if entry.scopedURL == nil {
                changed = resolve(&entry) || changed
            } else if !entry.isTransient, let url = entry.url, !Self.isReachable(url) {
                release(entry)
                entry.scopedURL = nil
                entry.isAccessing = false
                changed = true
            }
        }
        if var entry = tracking {
            update(&entry)
            tracking = entry
        }
        for index in libraries.indices {
            update(&libraries[index])
        }
        if changed {
            persist()
        }
        return changed
    }

    private func restore() {
        #if DEBUG
            // Test hook: `-BooklightTrackingDir <path> [-BooklightLibraryDir <path>]`
            // launch arguments select folders directly, skipping the picker and
            // bookmarks, so the app can be driven from scripts and screenshots.
            if let path = defaults.string(forKey: "BooklightTrackingDir") {
                tracking = Self.transientEntry(path: path)
                if let libraryPath = defaults.string(forKey: "BooklightLibraryDir") {
                    libraries = [Self.transientEntry(path: libraryPath)]
                }
                return
            }
        #endif

        if let data = defaults.data(forKey: trackingBookmarkKey) {
            tracking = makeEntry(bookmark: data)
        }
        if let datas = defaults.array(forKey: localLibrariesKey) as? [Data] {
            libraries = datas.map { makeEntry(bookmark: $0) }
        }
        // Store bookmarks that were refreshed because they had gone stale.
        persist()
    }

    private static func transientEntry(path: String) -> Entry {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return Entry(bookmark: Data(), path: url.path(percentEncoded: false), scopedURL: url, isTransient: true)
    }

    /// An entry for a saved bookmark, available or not.
    private func makeEntry(bookmark: Data) -> Entry {
        // Read the path from the bookmark itself: resolving fails while the
        // folder is unavailable, but the user still needs to see which it is.
        let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path ?? ""
        var entry = Entry(bookmark: bookmark, path: path)
        resolve(&entry)
        return entry
    }

    /// An entry for a folder the user just picked. Round-trips through bookmark
    /// resolution right away so we keep the scoped URL variant the system
    /// actually granted access to.
    private func makeEntry(for url: URL) throws -> Entry {
        let bookmark = try url.bookmarkData(options: bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil)
        var entry = Entry(bookmark: bookmark, path: url.standardizedFileURL.path(percentEncoded: false))
        try resolveOrThrow(&entry)
        return entry
    }

    /// Resolves the entry's bookmark and opens its security scope. Returns
    /// whether the folder is available now.
    @discardableResult
    private func resolve(_ entry: inout Entry) -> Bool {
        (try? resolveOrThrow(&entry)) != nil
    }

    private func resolveOrThrow(_ entry: inout Entry) throws {
        var isStale = false
        let resolved = try URL(
            resolvingBookmarkData: entry.bookmark,
            options: bookmarkResolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )

        // `start…` returns false for folders that aren't security-scoped (such as
        // ones inside the app's own container) even though they are accessible,
        // so reachability is what decides; a scope that was opened is balanced.
        let isAccessing = resolved.startAccessingSecurityScopedResource()
        guard Self.isReachable(resolved) else {
            if isAccessing { resolved.stopAccessingSecurityScopedResource() }
            throw LibraryError.accessDenied
        }

        if isStale, let refreshed = try? resolved.bookmarkData(options: bookmarkCreationOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            entry.bookmark = refreshed
        }
        entry.scopedURL = resolved
        entry.isAccessing = isAccessing
        entry.path = resolved.standardizedFileURL.path(percentEncoded: false)
    }

    private func release(_ entry: Entry?) {
        guard let entry, entry.isAccessing else { return }
        entry.scopedURL?.stopAccessingSecurityScopedResource()
    }

    private func persist() {
        if let tracking, !tracking.isTransient {
            defaults.set(tracking.bookmark, forKey: trackingBookmarkKey)
        }
        defaults.set(libraries.filter { !$0.isTransient }.map(\.bookmark), forKey: localLibrariesKey)
    }

    private static func isReachable(_ url: URL) -> Bool {
        (try? url.checkResourceIsReachable()) == true
    }
}

enum LibraryError: LocalizedError {
    case accessDenied
    case alreadyAdded
    case noTrackingDirectory

    var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "The selected folder could not be opened with read and write access."
        case .alreadyAdded:
            return "This folder is already one of your local libraries."
        case .noTrackingDirectory:
            return "Choose a tracking directory first."
        }
    }
}
