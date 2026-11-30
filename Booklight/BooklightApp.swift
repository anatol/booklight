import SwiftUI

@main
struct BooklightApp: App {
    /// One library for the whole app. Each window (iPad multitasking, Mac
    /// Catalyst File > New Window) shares it, so there is a single poller and a
    /// single progress write queue per tracking directory.
    @State private var library = LibraryModel()

    init() {
        // Housekeeping of caches that can be regenerated, off the main thread.
        Task.detached(priority: .background) {
            ThumbnailLoader.removeLegacyThumbnails()
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(library)
        }
    }
}
