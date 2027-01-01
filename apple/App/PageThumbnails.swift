import SwiftUI

/// The pages of a PDF or comic as pictures, opened at the current one.
struct PageThumbnails: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.presentationMode) private var presentation
    let count: Int
    /// The open page, counted from 0.
    let page: Int
    /// What a page is called, where that is more than its number.
    var name: ((Int) -> String)?
    /// Width over height, for a page whose picture is still to come.
    var ratio: (Int) -> CGFloat = { _ in 0.7 }
    let picture: (Int) async -> UIImage?
    let pick: (Int) -> Void
    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 16, alignment: .bottom)], spacing: 20) {
                    ForEach(0..<count, id: \.self) { index in
                        let here = index == page
                        Button { pick(index); presentation.wrappedValue.dismiss() } label: {
                            VStack(spacing: 6) {
                                PageThumbnail(ratio: ratio(index)) { await picture(index) }
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(here ? ShelfStyle.accent : Color(UIColor.separator), lineWidth: here ? 3 : 0.5))
                                Text(String(index + 1)).font(.caption.monospacedDigit().weight(here ? .bold : .regular)).foregroundColor(here ? ShelfStyle.accent : ShelfStyle.secondaryText)
                            }
                        }.buttonStyle(PlainButtonStyle()).accessibilityElement(children: .ignore).accessibilityLabel(name?(index) ?? l10n("Page {0} of {1}", index + 1, count))
                            .accessibilityAddTraits(here ? [.isButton, .isSelected] : .isButton).id(index)
                    }
                }.padding(20)
            }.onAppear { scroll.scrollTo(page, anchor: .center) }
        }
    }
}

private struct PageThumbnail: View {
    let ratio: CGFloat
    let load: () async -> UIImage?
    @State private var image: UIImage?
    @State private var task: Task<Void, Never>?
    private var shape: CGFloat { image.map { $0.size.width / max($0.size.height, 1) } ?? ratio }
    var body: some View {
        ZStack { Color(UIColor.tertiarySystemFill); if let image { Image(uiImage: image).resizable() } }
            .aspectRatio(max(0.2, min(4, shape)), contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 4))
            .onAppear {
                guard image == nil else { return }
                task = Task { let loaded = await load(); if !Task.isCancelled { image = loaded } }
            }
            .onDisappear { task?.cancel() }
    }
}
