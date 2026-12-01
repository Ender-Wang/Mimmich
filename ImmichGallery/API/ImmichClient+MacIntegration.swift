import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Preview files remain leased until the panel closes. Drag promises expire after ten minutes.
enum MacTransferCache {
    private struct State {
        var folders: Set<String> = []
        var discardedRoots: Set<String> = []
    }
    private static let state = Mutex(State())
    static let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacIntegration", isDirectory: true)
    /// Locked Folder files, outside `root` so pruning never races them. Removed on lock and at launch.
    static let lockedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("LockedFolder", isDirectory: true)

    static func create(preview: Bool, root: URL = MacTransferCache.root) throws -> URL {
        let folder = root.appendingPathComponent(preview ? "Previews" : "Drags", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try state.withLock { state in
            guard !state.discardedRoots.contains(root.standardizedFileURL.path) else { throw CancellationError() }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            state.folders.insert(folder.standardizedFileURL.path)
        }
        return folder
    }

    static func release(_ folder: URL, remove: Bool) {
        state.withLock { state in
            if remove { try? FileManager.default.removeItem(at: folder) }
            _ = state.folders.remove(folder.standardizedFileURL.path)
        }
    }

    /// Prevent a completed download from recreating a Locked Folder directory after locking.
    static func discard(root: URL) {
        state.withLock { state in
            let path = root.standardizedFileURL.path
            state.discardedRoots.insert(path)
            state.folders = state.folders.filter { !$0.hasPrefix(path + "/") }
            try? FileManager.default.removeItem(at: root)
        }
    }

    static func prune(root: URL = MacTransferCache.root, now: Date = Date()) {
        state.withLock { state in
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey]) else { return }
            for case let folder as URL in enumerator {
                guard let values = try? folder.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey]), values.isDirectory == true else { continue }
                if folder.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path && ["Drags", "Previews"].contains(folder.lastPathComponent) { continue }
                enumerator.skipDescendants()
                guard !state.folders.contains(folder.standardizedFileURL.path), let date = values.creationDate,
                      date < now.addingTimeInterval(-600) else { continue }
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }
}

struct ProxiedVideoRange {
    static let maximumLength = 2 * 1024 * 1024

    let data: Data
    let totalLength: Int64
    let contentType: String

    static func metadata(_ response: HTTPURLResponse, offset: Int64, length: Int) throws
        -> (length: Int, totalLength: Int64, contentType: String) {
        let range = response.value(forHTTPHeaderField: "Content-Range") ?? ""
        let fields = range.split(separator: " ", maxSplits: 1)
        let span = fields.last?.split(separator: "/", maxSplits: 1) ?? []
        let bounds = span.first?.split(separator: "-", maxSplits: 1) ?? []
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        guard response.statusCode == 206, encoding == "identity",
              fields.count == 2, fields[0].lowercased() == "bytes", span.count == 2, bounds.count == 2,
              let first = Int64(bounds[0]), first == offset, first >= 0,
              let last = Int64(bounds[1]), last >= first,
              let total = Int64(span[1]), last < total,
              last - first + 1 == min(Int64(length), total - first) else { throw URLError(.badServerResponse) }
        guard let mime = response.mimeType, let type = UTType(mimeType: mime), type.conforms(to: .movie) else {
            throw URLError(.cannotDecodeContentData)
        }
        return (Int(last - first + 1), total, type.identifier)
    }
}

extension ImmichClient {
    func videoRange(_ id: String, offset: Int64, length: Int, session: URLSession) async throws -> ProxiedVideoRange {
        guard offset >= 0, (1...ProxiedVideoRange.maximumLength).contains(length) else { throw URLError(.badURL) }
        let (last, overflow) = offset.addingReportingOverflow(Int64(length - 1))
        guard !overflow else { throw URLError(.badURL) }
        var request = try request("assets/\(id)/video/playback")
        request.setValue("bytes=\(offset)-\(last)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let progress = VideoRangeLimit(length: length)
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await download(for: request, delegate: progress, session: session)
        } catch {
            if progress.exceeded.withLock({ $0 }) { throw URLError(.badServerResponse) }
            throw error
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 401 { throw ImmichError.unauthorized(nil) }
        if http.statusCode == 407, proxy?.transport == .httpConnect { throw ImmichError.proxyAuthentication }
        let metadata = try ProxiedVideoRange.metadata(http, offset: offset, length: length)
        guard try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize == metadata.length else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        let data = try Data(contentsOf: temporary)
        return ProxiedVideoRange(data: data, totalLength: metadata.totalLength, contentType: metadata.contentType)
    }

    func macIntegrationOriginal(_ id: String, preview: Bool = false) async throws -> URL {
        let (temporary, response) = try await download(for: originalRequest(id))
        defer { try? FileManager.default.removeItem(at: temporary) }
        if (response as? HTTPURLResponse)?.statusCode == 401 { throw ImmichError.unauthorized(nil) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ImmichError.http((response as? HTTPURLResponse)?.statusCode ?? 0, nil)
        }
        try Task.checkCancellation()
        let folder = try MacTransferCache.create(preview: preview, root: transferRoot ?? MacTransferCache.root)
        do {
            // Content-Disposition supplies the original filename without a second asset-details request.
            let name = ((response.suggestedFilename ?? id) as NSString).lastPathComponent
            let destination = folder.appendingPathComponent(name.isEmpty || name == "." || name == ".." ? id : name)
            try FileManager.default.moveItem(at: temporary, to: destination)
            if !preview { MacTransferCache.release(folder, remove: false) }
            return destination
        } catch {
            MacTransferCache.release(folder, remove: true)
            throw error
        }
    }
}

private final class VideoRangeLimit: NSObject, URLSessionDownloadDelegate, Sendable {
    private let maximumLength: Int64
    let exceeded = Mutex(false)

    init(length: Int) { maximumLength = Int64(length) }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > maximumLength {
            exceeded.withLock { $0 = true }
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
