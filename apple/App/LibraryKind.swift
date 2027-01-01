import SwiftUI

/// Tells libraries that hold only ebooks from the ones with something to listen to. Bookshelf servers say so
/// themselves; for other servers the answer is learned from the books a library returns and kept for the next launch.
@MainActor final class LibraryKinds: ObservableObject {
    static let shared = LibraryKinds()
    private static let key = "previewReadingLibraries"
    private let defaults: UserDefaults
    @Published private var learned: [String: Bool]
    /// What the server last said, which can be newer than the `Library` a screen was opened with.
    @Published private var declared: [String: [String]] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        learned = defaults.dictionary(forKey: Self.key) as? [String: Bool] ?? [:]
    }

    func declare(_ libraries: [Library]) {
        var next = declared
        for library in libraries { next[library.id] = library.mediaKinds }
        if next != declared { declared = next }
    }

    private func kinds(_ library: Library) -> [String] { declared[library.id] ?? library.mediaKinds ?? [] }

    func reads(_ library: Library) -> Bool {
        guard library.mediaType == "book" else { return false }
        let kinds = kinds(library)
        return kinds.isEmpty ? learned[library.id] ?? false : kinds == ["ebook"]
    }

    /// One title to listen to settles the question; only the `complete` library can show that there is none.
    func learn(_ library: Library, from items: [LibraryItem], complete: Bool) {
        guard library.mediaType == "book", kinds(library).isEmpty, !items.isEmpty else { return }
        let reads = items.allSatisfy(\.media.readsOnly)
        guard learned[library.id] != reads, complete || !reads else { return }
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
        return kinds(library) == ["audio"] ? "Audiobooks" : "Audiobooks & reading"
    }
}
