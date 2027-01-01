import SwiftUI

/// Tells libraries that hold only ebooks from the ones with something to listen to. Bookshelf servers say so
/// themselves; for other servers the answer is learned from the books a library returns and kept for the next launch.
@MainActor final class LibraryKinds: ObservableObject {
    static let shared = LibraryKinds()
    private static let key = "previewReadingLibraries"
    private let defaults: UserDefaults
    @Published private var learned: [String: Bool]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        learned = defaults.dictionary(forKey: Self.key) as? [String: Bool] ?? [:]
    }

    func reads(_ library: Library) -> Bool {
        guard library.mediaType == "book" else { return false }
        if let kinds = library.mediaKinds, !kinds.isEmpty { return kinds == ["ebook"] }
        return learned[library.id] ?? false
    }

    func learn(_ library: Library, from items: [LibraryItem]) {
        guard library.mediaType == "book", library.mediaKinds == nil, !items.isEmpty else { return }
        let reads = items.allSatisfy(\.media.readsOnly)
        guard learned[library.id] != reads else { return }
        learned[library.id] = reads
        defaults.set(learned, forKey: Self.key)
    }

    func symbol(_ library: Library) -> String {
        if library.mediaType == "podcast" { return "mic" }
        return reads(library) ? "book" : "headphones"
    }

    func summary(_ library: Library) -> String {
        if library.mediaType == "podcast" { return "Podcasts" }
        if reads(library) { return "Ebooks" }
        return library.mediaKinds == ["audio"] ? "Audiobooks" : "Audiobooks & reading"
    }
}
