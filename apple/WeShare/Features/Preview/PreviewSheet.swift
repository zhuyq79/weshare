import AVKit
import SwiftUI
import WeShareKit

/// Full-size image or video preview. The original is downloaded through the
/// pinned session into the cache (AVPlayer cannot use our URLSession), then
/// shown from the local file. Swipe/arrow between media siblings.
struct PreviewSheet: View {
    @Environment(TransferManager.self) private var transfers
    @Environment(\.dismiss) private var dismiss

    let siblings: [FileEntry]
    @State private var index: Int
    @State private var saver = SaveCoordinator()

    init(entry: FileEntry, siblings: [FileEntry]) {
        let list = siblings.isEmpty ? [entry] : siblings
        self.siblings = list
        _index = State(initialValue: list.firstIndex(of: entry) ?? 0)
    }

    private var entry: FileEntry { siblings[index] }

    var body: some View {
        NavigationStack {
            MediaPage(entry: entry)
                .id(entry.id)
                .navigationTitle(entry.name)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(.visible, for: .navigationBar)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        if siblings.count > 1 {
                            Button { index = max(0, index - 1) } label: { Image(systemName: "chevron.left") }
                                .disabled(index == 0)
                                .keyboardShortcut(.leftArrow, modifiers: [])
                            Button { index = min(siblings.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }
                                .disabled(index == siblings.count - 1)
                                .keyboardShortcut(.rightArrow, modifiers: [])
                        }
                        Button { saver.save(entry, transfers: transfers) } label: {
                            Label("Save to Photos", systemImage: "square.and.arrow.down")
                        }
                    }
                }
                .savePresenters(saver)
                .errorAlert($saver.error)
                #if os(iOS)
                .gesture(
                    DragGesture(minimumDistance: 40).onEnded { v in
                        if v.translation.width < -40, index < siblings.count - 1 { index += 1 }
                        if v.translation.width > 40, index > 0 { index -= 1 }
                    }
                )
                #endif
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 520)
        #endif
    }
}

private struct MediaPage: View {
    @Environment(TransferManager.self) private var transfers
    let entry: FileEntry

    @State private var localURL: URL?
    @State private var image: PlatformImage?
    @State private var error: String?
    @State private var progress: Double?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                ZoomableImage(image: image)
            } else if let localURL, entry.type == .video {
                VideoPlayer(player: AVPlayer(url: localURL))
            } else if let error {
                ContentUnavailableView("Could not load", systemImage: "exclamationmark.triangle", description: Text(error))
                    .foregroundStyle(.white)
            } else {
                VStack(spacing: 12) {
                    ProgressView(value: progress)
                        .frame(maxWidth: 200)
                    Text(progress.map { "\(Int($0 * 100))%" } ?? "Loading…")
                        .foregroundStyle(.secondary)
                }
                .tint(.white)
            }
        }
        .task { await load() }
    }

    private func load() async {
        do {
            let url = try await transfers.download(entry)
            localURL = url
            if entry.type == .image {
                let data = try Data(contentsOf: url)
                if let img = PlatformImage(data: data) {
                    image = img
                } else {
                    error = "This image format cannot be displayed here, but it can still be saved."
                }
            }
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }
}

private struct ZoomableImage: View {
    let image: PlatformImage
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical], showsIndicators: false) {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width * scale, height: geo.size.height * scale)
            }
            .defaultScrollAnchor(.center)
            .gesture(
                MagnifyGesture()
                    .onChanged { v in scale = min(6, max(1, lastScale * v.magnification)) }
                    .onEnded { _ in lastScale = scale }
            )
            .onTapGesture(count: 2) {
                withAnimation { scale = scale > 1 ? 1 : 2.5; lastScale = scale }
            }
        }
    }
}
