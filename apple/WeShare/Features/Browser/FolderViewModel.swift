import Foundation
import Observation
import WeShareKit

@MainActor
@Observable
final class FolderViewModel {
    let path: String
    private let client: APIClient

    private(set) var entries: [FileEntry] = []
    private(set) var canWrite = false
    private(set) var loading = false
    private(set) var loadedOnce = false
    var error: UserError?

    init(path: String, client: APIClient, canWriteHint: Bool?) {
        self.path = path
        self.client = client
        if let hint = canWriteHint { canWrite = hint }
    }

    var title: String {
        path == "/" ? "All files" : (path as NSString).lastPathComponent
    }

    var folders: [FileEntry] { entries.filter(\.isDirectory) }
    var files: [FileEntry] { entries.filter { !$0.isDirectory } }

    func load() async {
        if loading { return }
        loading = true
        defer { loading = false; loadedOnce = true }
        do {
            let listing = try await client.list(path: path)
            entries = listing.entries.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            canWrite = listing.canWrite
        } catch {
            if (error as? APIError) != .notAuthenticated { self.error = UserError(error) }
        }
    }

    func childPath(_ name: String) -> String {
        path == "/" ? "/\(name)" : "\(path)/\(name)"
    }

    static func parent(of logical: String) -> String {
        let trimmed = logical.hasSuffix("/") ? String(logical.dropLast()) : logical
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let p = String(trimmed[..<slash])
        return p.isEmpty ? "/" : p
    }

    // MARK: - Mutations

    func createFolder(named raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespaces)
        if let v = FilenameRules.validate(name) { error = UserError(v); return }
        do {
            _ = try await client.mkdir(path: childPath(name))
            await load()
        } catch { self.error = UserError(error) }
    }

    func rename(_ entry: FileEntry, to raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespaces)
        guard name != entry.name else { return }
        if let v = FilenameRules.validate(name) { error = UserError(v); return }
        do {
            _ = try await client.move(src: entry.path, dst: childPath(name))
            await load()
        } catch { self.error = UserError(error) }
    }

    func move(_ entry: FileEntry, toFolder destination: String) async {
        let dst = destination == "/" ? "/\(entry.name)" : "\(destination)/\(entry.name)"
        guard dst != entry.path else { return }
        do {
            _ = try await client.move(src: entry.path, dst: dst)
            await load()
            notifyFolderChanged(destination)
        } catch { self.error = UserError(error) }
    }

    func delete(_ entry: FileEntry) async {
        do {
            try await client.delete(path: entry.path)
            entries.removeAll { $0.id == entry.id }
        } catch { self.error = UserError(error) }
    }
}
