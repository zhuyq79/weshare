import SwiftUI
import WeShareKit

#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
extension Image {
    init(platformImage: PlatformImage) { self.init(uiImage: platformImage) }
}
#else
import AppKit
typealias PlatformImage = NSImage
extension Image {
    init(platformImage: PlatformImage) { self.init(nsImage: platformImage) }
}
#endif

/// Server-rendered thumbnail for an image entry, with a placeholder while
/// loading and a generic icon on failure.
struct ThumbnailView: View {
    @Environment(AppModel.self) private var model
    let entry: FileEntry
    var size: Int

    @State private var image: PlatformImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle().fill(.quaternary)
                Image(systemName: failed ? EntryIcon.name(for: entry) : "photo")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .opacity(failed ? 1 : 0.5)
            }
        }
        .clipped()
        // Lazy grids keep every cell that has ever been shown. Drop the decoded
        // bitmap when a cell scrolls away; it comes back from the memory/disk
        // cache the moment the cell reappears. Without this, scrolling through
        // a folder of thousands of photos grows memory without bound.
        .onDisappear { image = nil }
        .task(id: ThumbnailCache.key(for: entry, size: size)) {
            guard entry.type == .image, let cache = model.thumbnails else {
                failed = true
                return
            }
            do {
                let data = try await cache.thumbnail(for: entry, size: size)
                if let img = PlatformImage(data: data) {
                    image = img
                } else {
                    failed = true
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

enum EntryIcon {
    static func name(for entry: FileEntry) -> String {
        switch entry.type {
        case .directory: return "folder.fill"
        case .image: return "photo"
        case .video: return "film"
        case .file:
            switch (entry.name as NSString).pathExtension.lowercased() {
            case "pdf": return "doc.richtext"
            case "zip", "7z", "rar": return "doc.zipper"
            case "txt", "md", "log": return "doc.text"
            case "mp3", "m4a", "wav", "flac": return "music.note"
            default: return "doc"
            }
        }
    }
}
