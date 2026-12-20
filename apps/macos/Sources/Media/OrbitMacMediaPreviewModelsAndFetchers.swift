import AppKit
import Foundation
import os

// MARK: - Native Media Classification & URL Variant Helpers (`AVKit` / `PDFKit` / Image)

public enum OrbitMacMediaModality: String, Equatable, Sendable {
    case image
    case pdf
    case video
    case audio
    case unknown

    public static func classify(mediaKind: String, mimeType: String, pathOrUrl: String) -> OrbitMacMediaModality {
        let kind = mediaKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedPath: String = {
            let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if let qIdx = trimmed.firstIndex(of: "?") {
                return String(trimmed[..<qIdx])
            }
            if let hIdx = trimmed.firstIndex(of: "#") {
                return String(trimmed[..<hIdx])
            }
            return trimmed
        }()
        let ext = URL(string: cleanedPath)?.pathExtension.lowercased()
            ?? URL(fileURLWithPath: cleanedPath).pathExtension.lowercased()

        if kind == "pdf" || mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        if kind == "image" || mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "svg", "avif"].contains(ext) {
            return .image
        }
        if kind == "video" || mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
            return .video
        }
        if kind == "audio" || mime.hasPrefix("audio/")
            || ["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus"].contains(ext) {
            return .audio
        }
        return .unknown
    }

    public var badgeLabel: String {
        switch self {
        case .image: return "IMG"
        case .pdf: return "PDF"
        case .video: return "VIDEO"
        case .audio: return "AUDIO"
        case .unknown: return "MEDIA"
        }
    }

    public var symbolName: String {
        switch self {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .video: return "film"
        case .audio: return "waveform"
        case .unknown: return "paperclip"
        }
    }
}

/// Shared URL variant & local-file resolution helpers for Orbit's zero-Base64 loopback `/m/` HTTP Range server.
public enum OrbitMacMediaURLHelper {
    private static let unsafeExecutableExtensions: Set<String> = [
        "app", "command", "sh", "zsh", "bash", "tool", "workflow", "action", "pkg", "mpkg", "dmg", "terminal",
    ]

    public static func isLoopbackMediaURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost",
              url.port != nil else {
            return false
        }
        return url.path.hasPrefix("/m/")
    }

    /// Derives a fast server-side resized image preview URL (`?preview=1&w=...&q=...`) for Orbit loopback media.
    /// Returns `nil` for non-loopback URLs so external images aren't fetched twice.
    public static func imagePreviewURL(from url: URL, maxEdge: Int = 1280, quality: Int = 82) -> URL? {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let stripped = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "preview" && name != "poster" && name != "stream"
                && name != "w" && name != "max_edge" && name != "q" && name != "quality" && name != "download"
        }
        comps.queryItems = stripped + [
            URLQueryItem(name: "preview", value: "1"),
            URLQueryItem(name: "w", value: String(max(128, min(2560, maxEdge)))),
            URLQueryItem(name: "q", value: String(max(50, min(92, quality)))),
        ]
        return comps.url
    }

    /// Derives a video poster frame URL (`?poster=1&w=...`) for Orbit loopback media.
    public static func videoPosterURL(from url: URL, maxEdge: Int = 960) -> URL? {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let stripped = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "preview" && name != "poster" && name != "stream"
                && name != "w" && name != "max_edge" && name != "q" && name != "quality" && name != "download"
        }
        comps.queryItems = stripped + [
            URLQueryItem(name: "poster", value: "1"),
            URLQueryItem(name: "w", value: String(max(160, min(1600, maxEdge)))),
        ]
        return comps.url
    }

    /// Toggles Orbit loopback video stream quality (`Fast` -> `?stream=preview` vs `Original` -> raw stream).
    public static func videoStreamURL(from url: URL, fast: Bool) -> URL {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "stream" && name != "quality" && name != "preview"
                && name != "poster" && name != "download"
        }
        if fast {
            items.append(URLQueryItem(name: "stream", value: "preview"))
        }
        comps.queryItems = items.isEmpty ? nil : items
        return comps.url ?? url
    }

    /// Resolves the underlying local filesystem `file://` URL when `item` originates from a local workspace,
    /// even if Orbit serves its stream over loopback `http://127.0.0.1:<port>/m/...`.
    public static func resolveLocalWorkspaceFileURL(
        for item: OrbitMacMediaPreviewItem,
        isLocalHost: Bool
    ) -> URL? {
        if item.resolvedURL.isFileURL {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: item.resolvedURL.path, isDirectory: &isDir), !isDir.boolValue {
                return item.resolvedURL
            }
            return nil
        }

        guard isLocalHost else { return nil }
        let raw = item.sourcePathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("data:") {
            return nil
        }

        let candidatePath: String
        if lower.hasPrefix("file://"), let parsedURL = URL(string: raw), parsedURL.isFileURL {
            candidatePath = parsedURL.path
        } else {
            var cleaned = raw
            if let hashIdx = cleaned.firstIndex(of: "#") {
                let prefix = String(cleaned[..<hashIdx])
                if FileManager.default.fileExists(atPath: (prefix as NSString).expandingTildeInPath) {
                    cleaned = prefix
                }
            }
            if let qIdx = cleaned.firstIndex(of: "?") {
                let prefix = String(cleaned[..<qIdx])
                if FileManager.default.fileExists(atPath: (prefix as NSString).expandingTildeInPath) {
                    cleaned = prefix
                }
            }
            if cleaned.hasPrefix("/") || cleaned.hasPrefix("~") {
                candidatePath = (cleaned as NSString).expandingTildeInPath
            } else if let cwd = item.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
                let expandedCwd = (cwd as NSString).expandingTildeInPath
                candidatePath = (expandedCwd as NSString).appendingPathComponent(cleaned)
            } else {
                return nil
            }
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidatePath, isDirectory: &isDir),
              !isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: candidatePath)
    }

    /// Opens or reveals a media item externally:
    /// - For local workspace files (even if served via loopback HTTP), opens safe media files directly
    ///   in macOS Preview / QuickTime Player (`file://`) and reveals unknown/executable files in Finder.
    /// - For remote / external HTTP(S) URLs, opens in the user's default browser.
    @MainActor
    public static func openItemExternally(_ item: OrbitMacMediaPreviewItem) {
        let isLocalHost: Bool = {
            if item.resolvedURL.isFileURL { return true }
            if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                if let hostId = item.hostId, !hostId.isEmpty {
                    return store.isHostLocal(hostId)
                }
                return store.isActiveHostLocal
            }
            return item.hostId == nil
        }()

        if let localFileURL = resolveLocalWorkspaceFileURL(for: item, isLocalHost: isLocalHost) {
            let ext = localFileURL.pathExtension.lowercased()
            let isSafeMediaModality = item.modality == .image
                || item.modality == .pdf
                || item.modality == .video
                || item.modality == .audio
            if isSafeMediaModality && !unsafeExecutableExtensions.contains(ext) {
                NSWorkspace.shared.open(localFileURL)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([localFileURL])
            }
            return
        }

        let scheme = item.resolvedURL.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(item.resolvedURL)
        } else if item.resolvedURL.isFileURL {
            NSWorkspace.shared.activateFileViewerSelecting([item.resolvedURL])
        }
    }

    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func formatTimestampCitation(path: String, seconds: Double) -> String {
        let base = OrbitPathLogic.basename(path)
        let name = base.isEmpty ? path : base
        return "\(name) @ \(formatDuration(seconds))"
    }
}

public struct OrbitMacMediaPreviewItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourcePathOrUrl: String
    public let resolvedURL: URL
    public let displayTitle: String
    public let modality: OrbitMacMediaModality
    public let mimeType: String
    public let hostId: String?
    public let cwd: String?
    public let previewURL: URL?
    public let inMemoryImageData: Data?
    public let galleryItems: [OrbitMacMediaPreviewItem]
    public let initialIndex: Int

    public init(
        id: String = UUID().uuidString,
        sourcePathOrUrl: String,
        resolvedURL: URL,
        displayTitle: String,
        modality: OrbitMacMediaModality,
        mimeType: String,
        hostId: String?,
        cwd: String?,
        previewURL: URL? = nil,
        inMemoryImageData: Data? = nil,
        galleryItems: [OrbitMacMediaPreviewItem] = [],
        initialIndex: Int = 0
    ) {
        self.id = id
        self.sourcePathOrUrl = sourcePathOrUrl
        self.resolvedURL = resolvedURL
        self.displayTitle = displayTitle
        self.modality = modality
        self.mimeType = mimeType
        self.hostId = hostId
        self.cwd = cwd
        self.previewURL = previewURL
        self.inMemoryImageData = inMemoryImageData
        self.galleryItems = galleryItems
        self.initialIndex = initialIndex
    }

    public var effectiveGalleryItems: [OrbitMacMediaPreviewItem] {
        galleryItems.isEmpty ? [self] : galleryItems
    }

    public var clampedInitialIndex: Int {
        let items = effectiveGalleryItems
        guard !items.isEmpty else { return 0 }
        return min(max(0, initialIndex), items.count - 1)
    }
}

// MARK: - Preview Key Command Bus & Shared Controller State

@MainActor
@Observable
final class OrbitMacMediaPreviewControllerState {
    var gallery: [OrbitMacMediaPreviewItem] = []
    var currentIndex: Int = 0
    var keyCommandNonce: UInt64 = 0
    var lastKeyCommand: KeyCommand? = nil

    enum KeyCommand: Equatable {
        case previousItem
        case nextItem
        case zoomIn
        case zoomOut
        case resetZoom
        case togglePlayPause
        case copyImage
        case saveAs
    }

    var activeItem: OrbitMacMediaPreviewItem? {
        guard !gallery.isEmpty else { return nil }
        let idx = min(max(0, currentIndex), gallery.count - 1)
        return gallery[idx]
    }

    func send(_ command: KeyCommand) {
        lastKeyCommand = command
        keyCommandNonce &+= 1
    }
}

// MARK: - Bounded Filmstrip Thumbnail Cache

@MainActor
final class OrbitMediaThumbnailCache {
    static let shared = OrbitMediaThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    func image(for key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

// MARK: - Shared Single-URLSession Bounded HTTP Data Fetcher

enum OrbitMediaPreviewLimitError: LocalizedError {
    case exceedsLimit
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .exceedsLimit:
            return "Preview exceeds 50 MB safety limit"
        case let .httpStatus(code):
            return "HTTP \(code)"
        }
    }
}

struct OrbitMediaSendableTransferBox<T>: @unchecked Sendable {
    let value: T
}

/// Shared persistent `URLSession` + `OperationQueue` pooling all bounded media and thumbnail downloads
/// across Orbit (eliminating per-thumbnail `URLSession` + `OperationQueue` allocation and reusing loopback keep-alive).
private final class OrbitSharedBoundedHTTPSession: NSObject, @unchecked Sendable {
    static let shared = OrbitSharedBoundedHTTPSession()

    private struct TaskEntry {
        let maxBytes: Int
        var buffer: Data
        var customError: Error?
        var continuation: CheckedContinuation<Data, Error>?
    }

    private final class DelegateProxy: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        weak var owner: OrbitSharedBoundedHTTPSession?

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            owner?.handleResponse(dataTask: dataTask, response: response, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            owner?.handleData(dataTask: dataTask, data: data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            owner?.handleComplete(task: task, error: error)
        }
    }

    private let lock = OSAllocatedUnfairLock<[Int: TaskEntry]>(initialState: [:])
    private let delegateQueue: OperationQueue
    private let delegateProxy: DelegateProxy
    private let session: URLSession

    private override init() {
        let queue = OperationQueue()
        queue.name = "com.orbit.macos.media-http-fetcher"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 6
        self.delegateQueue = queue

        let proxy = DelegateProxy()
        self.delegateProxy = proxy

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        self.session = URLSession(configuration: config, delegate: proxy, delegateQueue: queue)

        super.init()
        proxy.owner = self
    }

    func fetch(url: URL, maxBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        let taskBox = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                let task = self.session.dataTask(with: url)
                let taskId = task.taskIdentifier

                self.lock.withLock { entries in
                    entries[taskId] = TaskEntry(
                        maxBytes: maxBytes,
                        buffer: Data(),
                        customError: nil,
                        continuation: continuation
                    )
                }

                let shouldCancelImmediately = taskBox.withLock { storedTask -> Bool in
                    if Task.isCancelled {
                        return true
                    }
                    storedTask = task
                    return false
                }

                if shouldCancelImmediately {
                    let removed = self.lock.withLock { entries -> CheckedContinuation<Data, Error>? in
                        let c = entries[taskId]?.continuation
                        entries.removeValue(forKey: taskId)
                        return c
                    }
                    task.cancel()
                    removed?.resume(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            if let task = taskBox.withLock({ $0 }) {
                let taskId = task.taskIdentifier
                let removed = self.lock.withLock { entries -> CheckedContinuation<Data, Error>? in
                    let c = entries[taskId]?.continuation
                    entries.removeValue(forKey: taskId)
                    return c
                }
                task.cancel()
                removed?.resume(throwing: CancellationError())
            }
        }
    }

    private func handleResponse(
        dataTask: URLSessionDataTask,
        response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let taskId = dataTask.taskIdentifier
        let disposition: URLSession.ResponseDisposition = lock.withLock { entries in
            guard var entry = entries[taskId] else { return .cancel }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                entry.customError = OrbitMediaPreviewLimitError.httpStatus(http.statusCode)
                entries[taskId] = entry
                return .cancel
            }
            if response.expectedContentLength > Int64(entry.maxBytes) {
                entry.customError = OrbitMediaPreviewLimitError.exceedsLimit
                entries[taskId] = entry
                return .cancel
            }
            if response.expectedContentLength > 0 {
                entry.buffer.reserveCapacity(min(Int(response.expectedContentLength), entry.maxBytes))
                entries[taskId] = entry
            }
            return .allow
        }
        completionHandler(disposition)
    }

    private func handleData(dataTask: URLSessionDataTask, data: Data) {
        let taskId = dataTask.taskIdentifier
        let shouldCancel = lock.withLock { entries -> Bool in
            guard var entry = entries[taskId] else { return true }
            if entry.buffer.count + data.count > entry.maxBytes {
                entry.customError = OrbitMediaPreviewLimitError.exceedsLimit
                entries[taskId] = entry
                return true
            }
            entry.buffer.append(data)
            entries[taskId] = entry
            return false
        }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    private func handleComplete(task: URLSessionTask, error: Error?) {
        let taskId = task.taskIdentifier
        let completed = lock.withLock { entries -> TaskEntry? in
            entries.removeValue(forKey: taskId)
        }
        guard let completed, let continuation = completed.continuation else { return }
        if let customError = completed.customError {
            continuation.resume(throwing: customError)
            return
        }
        if let error {
            continuation.resume(throwing: error)
            return
        }
        continuation.resume(returning: completed.buffer)
    }
}

/// Chunked off-main HTTP downloader backed by `OrbitSharedBoundedHTTPSession`.
enum OrbitBoundedHTTPDataFetcher {
    static func fetch(url: URL, maxBytes: Int) async throws -> Data {
        try await OrbitSharedBoundedHTTPSession.shared.fetch(url: url, maxBytes: maxBytes)
    }
}
