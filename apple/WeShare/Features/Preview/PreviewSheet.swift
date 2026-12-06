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
                DownloadProgressIndicator(path: entry.path)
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

/// Shows how far the download of the previewed file is. A view of its own so
/// that progress updates redraw only this, not the photo or video player.
private struct DownloadProgressIndicator: View {
    @Environment(TransferManager.self) private var transfers
    let path: String

    var body: some View {
        let progress = transfers.downloadFraction(of: path)
        VStack(spacing: 12) {
            ProgressView(value: progress)
                .frame(maxWidth: 200)
            Text(progress.map { "\(Int($0 * 100))%" } ?? "Loading…")
                .foregroundStyle(.secondary)
        }
        .tint(.white)
    }
}

// MARK: - Zoomable image

/// Fits `size` inside `bounds`, preserving aspect ratio.
private func aspectFit(_ size: CGSize, in bounds: CGSize) -> CGSize {
    guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
    let ratio = min(bounds.width / size.width, bounds.height / size.height)
    return CGSize(width: size.width * ratio, height: size.height * ratio)
}

private let maxZoom: CGFloat = 6
private let doubleTapZoom: CGFloat = 2.5

#if os(iOS)
/// Pinch-to-zoom photo view backed by UIScrollView. The native scroll view
/// handles pinch, pan and bounce; a SwiftUI gesture on top of a ScrollView
/// never gets the touches. Panning is only allowed while zoomed in so the
/// parent's swipe-between-photos gesture keeps working at 1x.
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView()
        view.image = image
        return view
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        if view.image !== image { view.image = image }
    }
}

final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var layoutSize: CGSize = .zero

    var image: UIImage? {
        didSet {
            imageView.image = image
            layoutSize = .zero
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        backgroundColor = .clear
        minimumZoomScale = 1
        maximumZoomScale = maxZoom
        bouncesZoom = true
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != layoutSize, bounds.size != .zero {
            layoutSize = bounds.size
            zoomScale = 1
            let fitted = aspectFit(image?.size ?? .zero, in: bounds.size)
            imageView.frame = CGRect(origin: .zero, size: fitted)
            contentSize = fitted
            centerImage()
        }
    }

    /// Keeps the image centered when it is smaller than the viewport.
    private func centerImage() {
        let dx = max((bounds.width - contentSize.width) / 2, 0)
        let dy = max((bounds.height - contentSize.height) / 2, 0)
        imageView.center = CGPoint(x: contentSize.width / 2 + dx, y: contentSize.height / 2 + dy)
    }

    private var isZoomedIn: Bool { zoomScale > minimumZoomScale + 0.001 }

    /// Let the parent's swipe gesture win at 1x; pan the image once zoomed in.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, !isZoomedIn { return false }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if isZoomedIn {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: bounds.width / doubleTapZoom, height: bounds.height / doubleTapZoom)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }
}

#else
/// Pinch-to-zoom photo view backed by NSScrollView magnification (trackpad
/// pinch, double-click to toggle zoom, drag/scroll to pan when zoomed in).
private struct ZoomableImage: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView()
        view.image = image
        return view
    }

    func updateNSView(_ view: ZoomScrollView, context: Context) {
        if view.image !== image { view.image = image }
    }
}

/// Clip view that centers a document view smaller than the viewport.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let doc = documentView?.frame else { return rect }
        if rect.width > doc.width { rect.origin.x = doc.minX - (rect.width - doc.width) / 2 }
        if rect.height > doc.height { rect.origin.y = doc.minY - (rect.height - doc.height) / 2 }
        return rect
    }
}

final class ZoomScrollView: NSScrollView {
    private let imageView = NSImageView()

    var image: NSImage? {
        didSet {
            imageView.image = image
            fitDocument()
        }
    }

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = maxZoom
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        contentView = CenteringClipView()
        documentView = imageView

        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(handleDoubleClick(_:)))
        doubleClick.numberOfClicksRequired = 2
        addGestureRecognizer(doubleClick)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitDocument()
    }

    /// Size the document to the image fitted inside the viewport at 1x.
    private func fitDocument() {
        guard contentSize.width > 0, contentSize.height > 0 else { return }
        magnification = 1
        let fitted = aspectFit(image?.size ?? .zero, in: contentSize)
        imageView.frame = NSRect(origin: .zero, size: fitted)
        contentView.scroll(to: .zero)
    }

    @objc private func handleDoubleClick(_ gesture: NSClickGestureRecognizer) {
        let target: CGFloat = magnification > minMagnification + 0.001 ? minMagnification : doubleTapZoom
        let point = gesture.location(in: contentView)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            animator().setMagnification(target, centeredAt: point)
        }
    }
}
#endif
