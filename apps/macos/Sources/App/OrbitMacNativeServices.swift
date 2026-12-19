import AppKit
import Carbon
import Foundation
import os

// MARK: - 1. Structured OSLog + Rotating File Logger (`SHL-01`, `~/.orbit/logs/macos.log`)

/// Thread-safe structured logger bridging Apple's Unified Logging (`os.Logger`) with a
/// size-rotated `~/.orbit/logs/macos.log` (5 MB max + `.1` backup) for `orbit doctor`
/// diagnostics and bug reports. Never blocks `@MainActor` on disk I/O.
public final class OrbitMacLogger: @unchecked Sendable {
    public enum Level: String, CaseIterable, Equatable, Sendable {
        case debug = "DEBUG"
        case info = "INFO"
        case notice = "NOTICE"
        case warning = "WARN"
        case error = "ERROR"

        var osLogType: OSLogType {
            switch self {
            case .debug: return .debug
            case .info: return .info
            case .notice: return .default
            case .warning: return .error
            case .error: return .fault
            }
        }
    }

    public static let shared = OrbitMacLogger()
    public static let defaultMaxLogBytes: UInt64 = 5 * 1024 * 1024

    public let logFileURL: URL
    public let backupLogFileURL: URL

    private let maxBytes: UInt64
    private let subsystem: String
    private let writeQueue = DispatchQueue(label: "dev.orbit.macos.logger", qos: .utility)
    private let loggerCacheLock = OSAllocatedUnfairLock<[String: Logger]>(initialState: [:])

    public init(
        logDirectoryURL: URL? = nil,
        maxBytes: UInt64 = OrbitMacLogger.defaultMaxLogBytes,
        subsystem: String = "dev.orbit.desktop"
    ) {
        let dirURL = logDirectoryURL ?? Self.defaultLogsDirectoryURL()
        self.logFileURL = dirURL.appendingPathComponent("macos.log", isDirectory: false)
        self.backupLogFileURL = dirURL.appendingPathComponent("macos.log.1", isDirectory: false)
        self.maxBytes = max(1024, maxBytes)
        self.subsystem = subsystem
    }

    public static func defaultLogsDirectoryURL() -> URL {
        if let explicitHome = ProcessInfo.processInfo.environment["ORBIT_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitHome.isEmpty {
            return URL(fileURLWithPath: explicitHome, isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".orbit", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
    }

    /// Emits a structured log record to both `os.Logger` and the rotating `~/.orbit/logs/macos.log`.
    public func log(category: String, level: Level = .info, message: String) {
        let cleanCategory = category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "general"
            : category.trimmingCharacters(in: .whitespacesAndNewlines)
        let osLogger = cachedOSLogger(for: cleanCategory)
        osLogger.log(level: level.osLogType, "\(message, privacy: .public)")

        let now = Date()
        let singleLine = message
            .replacingOccurrences(of: "\r\n", with: " \\n ")
            .replacingOccurrences(of: "\n", with: " \\n ")
            .replacingOccurrences(of: "\r", with: " ")

        writeQueue.async { [fileURL = logFileURL, backupURL = backupLogFileURL, maxBytes = maxBytes] in
            let timestamp = Self.formatTimestampOnWriteQueue(now)
            let formattedLine = "\(timestamp) [\(level.rawValue)] [\(cleanCategory)] \(singleLine)\n"
            guard let lineData = formattedLine.data(using: .utf8) else { return }
            Self.appendWithRotation(
                data: lineData,
                fileURL: fileURL,
                backupURL: backupURL,
                maxBytes: maxBytes
            )
        }
    }

    /// Synchronously drains pending disk writes (used on app termination and in unit tests).
    public func flush() {
        writeQueue.sync {}
    }

    /// Reveals `~/.orbit/logs/macos.log` (or the logs directory) in Finder without blocking `@MainActor`.
    @MainActor
    public func revealLogsInFinder() {
        let fileURL = logFileURL
        let dirURL = fileURL.deletingLastPathComponent()
        writeQueue.async { [weak self] in
            let fm = FileManager.default
            if !fm.fileExists(atPath: dirURL.path) {
                do {
                    try fm.createDirectory(
                        at: dirURL,
                        withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700]
                    )
                } catch {
                    self?.log(category: "logger", level: .warning, message: "Failed to create logs directory: \(error.localizedDescription)")
                }
            }
            let hasLogFile = fm.fileExists(atPath: fileURL.path)
            Task { @MainActor in
                if hasLogFile {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } else {
                    NSWorkspace.shared.open(dirURL)
                }
            }
        }
    }

    /// Reads up to the trailing `maxBytes` of `macos.log` without loading multi-megabyte logs into RAM.
    public func readRecentTail(maxBytes limit: Int = 65_536) -> String {
        let clampedLimit = max(0, limit)
        guard clampedLimit > 0 else { return "" }
        return writeQueue.sync {
            Self.readTailSync(from: logFileURL, maxBytes: clampedLimit)
        }
    }

    // MARK: - Private Helpers

    private func cachedOSLogger(for category: String) -> Logger {
        if let existing = loggerCacheLock.withLock({ $0[category] }) {
            return existing
        }
        let created = Logger(subsystem: subsystem, category: category)
        loggerCacheLock.withLock { cache in
            if cache.count >= 64 {
                cache.removeAll(keepingCapacity: true)
            }
            cache[category] = created
        }
        return created
    }

    private static let timestampFormatterLock = OSAllocatedUnfairLock<ISO8601DateFormatter>(initialState: {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }())

    private static func formatTimestampOnWriteQueue(_ date: Date) -> String {
        timestampFormatterLock.withLock { formatter in
            formatter.string(from: date)
        }
    }

    private static func appendWithRotation(
        data: Data,
        fileURL: URL,
        backupURL: URL,
        maxBytes: UInt64
    ) {
        let fm = FileManager.default
        let dirURL = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dirURL.path) {
            do {
                try fm.createDirectory(
                    at: dirURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                return
            }
        }

        if fm.fileExists(atPath: fileURL.path),
           let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
           let currentSize = attrs[.size] as? UInt64,
           currentSize + UInt64(data.count) > maxBytes {
            if fm.fileExists(atPath: backupURL.path) {
                try? fm.removeItem(at: backupURL)
            }
            do {
                try fm.moveItem(at: fileURL, to: backupURL)
            } catch {
                // If rotation fails (e.g. concurrent external hold), truncate best-effort so disk never grows unbounded.
                try? Data().write(to: fileURL, options: .atomic)
            }
        }

        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(
                atPath: fileURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
            return
        }

        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Fallback best-effort write if file was unlinked concurrently.
            fm.createFile(
                atPath: fileURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
        }
    }

    private static func readTailSync(from fileURL: URL, maxBytes: Int) -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return ""
        }
        defer { try? handle.close() }

        do {
            let fileSize = try handle.seekToEnd()
            let readLen = min(fileSize, UInt64(maxBytes))
            let startOffset = fileSize - readLen
            try handle.seek(toOffset: startOffset)
            guard let chunk = try handle.read(upToCount: Int(readLen)), !chunk.isEmpty else {
                return ""
            }
            var text = String(decoding: chunk, as: UTF8.self)
            // If we started mid-file, drop the potentially truncated leading partial line cleanly.
            if startOffset > 0, let newlineIdx = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newlineIdx)...])
            }
            return text
        } catch {
            return ""
        }
    }
}

// MARK: - 2. External Editor & Terminal Discovery / Launch Service (`IPC-03`, `IPC-04`, `CMD-06`)

public struct OrbitExternalEditorInfo: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let bundleIdentifier: String
    public let appURL: URL
    public let isTerminal: Bool
    public let supportsLineJump: Bool
    public let systemSymbolName: String

    public init(
        id: String,
        name: String,
        bundleIdentifier: String,
        appURL: URL,
        isTerminal: Bool,
        supportsLineJump: Bool,
        systemSymbolName: String
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.appURL = appURL
        self.isTerminal = isTerminal
        self.supportsLineJump = supportsLineJump
        self.systemSymbolName = systemSymbolName
    }
}

/// Native macOS editor, Finder, and terminal launcher backed by LaunchServices
/// (`NSWorkspace.shared.urlForApplication(withBundleIdentifier:)`) with zero shell interpolation.
public enum OrbitExternalEditorService {
    private struct Descriptor: Sendable {
        let id: String
        let name: String
        let bundleIdentifiers: [String]
        let cliBinaryNames: [String]
        let bundledCliRelativePaths: [String]
        let urlScheme: String?
        let isTerminal: Bool
        let supportsLineJump: Bool
        let systemSymbolName: String
    }

    private struct EditorCacheState {
        var editors: [OrbitExternalEditorInfo] = []
        var updatedAt: Date? = nil
        var isRefreshing: Bool = false
    }

    private static let editorCacheTTL: TimeInterval = 60
    private static let editorCacheLock = OSAllocatedUnfairLock<EditorCacheState>(initialState: EditorCacheState())
    private static let editorDiscoveryQueue = DispatchQueue(label: "dev.orbit.macos.editor-discovery", qos: .userInitiated)

    private static let descriptors: [Descriptor] = [
        Descriptor(
            id: "cursor",
            name: "Cursor",
            bundleIdentifiers: ["com.todesktop.230313mzl4w4u92"],
            cliBinaryNames: ["cursor"],
            bundledCliRelativePaths: ["Contents/Resources/app/bin/cursor"],
            urlScheme: "cursor",
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "chevron.left.forwardslash.chevron.right"
        ),
        Descriptor(
            id: "vscode",
            name: "VS Code",
            bundleIdentifiers: ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders"],
            cliBinaryNames: ["code"],
            bundledCliRelativePaths: ["Contents/Resources/app/bin/code"],
            urlScheme: "vscode",
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "chevron.left.forwardslash.chevron.right"
        ),
        Descriptor(
            id: "zed",
            name: "Zed",
            bundleIdentifiers: ["dev.zed.Zed", "dev.zed.Zed-Preview"],
            cliBinaryNames: ["zed"],
            bundledCliRelativePaths: ["Contents/MacOS/cli"],
            urlScheme: "zed",
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "bolt.horizontal.fill"
        ),
        Descriptor(
            id: "antigravity",
            name: "Antigravity",
            bundleIdentifiers: ["com.google.antigravity", "com.antigravity.ide", "dev.antigravity.app"],
            cliBinaryNames: ["antigravity", "agy"],
            bundledCliRelativePaths: ["Contents/Resources/app/bin/antigravity", "Contents/Resources/app/bin/agy"],
            urlScheme: "antigravity",
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "sparkles"
        ),
        Descriptor(
            id: "xcode",
            name: "Xcode",
            bundleIdentifiers: ["com.apple.dt.Xcode"],
            cliBinaryNames: ["xed"],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "hammer"
        ),
        Descriptor(
            id: "sublime",
            name: "Sublime Text",
            bundleIdentifiers: ["com.sublimetext.4", "com.sublimetext.3"],
            cliBinaryNames: ["subl"],
            bundledCliRelativePaths: ["Contents/SharedSupport/bin/subl"],
            urlScheme: nil,
            isTerminal: false,
            supportsLineJump: true,
            systemSymbolName: "doc.text"
        ),
        Descriptor(
            id: "finder",
            name: "Finder",
            bundleIdentifiers: ["com.apple.finder"],
            cliBinaryNames: [],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: false,
            supportsLineJump: false,
            systemSymbolName: "folder"
        ),
        Descriptor(
            id: "ghostty",
            name: "Ghostty",
            bundleIdentifiers: ["com.mitchellh.ghostty"],
            cliBinaryNames: [],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: true,
            supportsLineJump: false,
            systemSymbolName: "terminal"
        ),
        Descriptor(
            id: "iterm2",
            name: "iTerm2",
            bundleIdentifiers: ["com.googlecode.iterm2"],
            cliBinaryNames: [],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: true,
            supportsLineJump: false,
            systemSymbolName: "terminal"
        ),
        Descriptor(
            id: "warp",
            name: "Warp",
            bundleIdentifiers: ["dev.warp.Warp-Stable", "dev.warp.Warp-Preview"],
            cliBinaryNames: [],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: true,
            supportsLineJump: false,
            systemSymbolName: "terminal"
        ),
        Descriptor(
            id: "terminal",
            name: "Terminal",
            bundleIdentifiers: ["com.apple.Terminal"],
            cliBinaryNames: [],
            bundledCliRelativePaths: [],
            urlScheme: nil,
            isTerminal: true,
            supportsLineJump: false,
            systemSymbolName: "terminal"
        ),
    ]

    /// Discovers installed editors, Finder, and terminal emulators via LaunchServices,
    /// backed by a 60s TTL cache with non-blocking background refresh when stale.
    public static func detectInstalledEditors() -> [OrbitExternalEditorInfo] {
        let now = Date()
        let cacheResult: (editors: [OrbitExternalEditorInfo]?, shouldRefreshAsync: Bool) = editorCacheLock.withLock { state in
            guard let updatedAt = state.updatedAt else {
                return (nil, false)
            }
            let isStale = now.timeIntervalSince(updatedAt) >= editorCacheTTL
            if isStale && !state.isRefreshing {
                state.isRefreshing = true
                return (state.editors, true)
            }
            return (state.editors, false)
        }

        if let cached = cacheResult.editors {
            if cacheResult.shouldRefreshAsync {
                editorDiscoveryQueue.async {
                    let refreshed = scanInstalledEditorsUncached()
                    editorCacheLock.withLock { state in
                        state.editors = refreshed
                        state.updatedAt = Date()
                        state.isRefreshing = false
                    }
                }
            }
            return cached
        }

        let scanned = scanInstalledEditorsUncached()
        editorCacheLock.withLock { state in
            state.editors = scanned
            state.updatedAt = Date()
            state.isRefreshing = false
        }
        return scanned
    }

    /// Asynchronously discovers installed editors off `@MainActor` using the 60s TTL cache
    /// so UI surfaces (such as Settings) never block the main thread on LaunchServices IPC.
    public static func detectInstalledEditorsAsync(forceRefresh: Bool = false) async -> [OrbitExternalEditorInfo] {
        if !forceRefresh {
            let now = Date()
            if let fresh = editorCacheLock.withLock({ state -> [OrbitExternalEditorInfo]? in
                guard let updatedAt = state.updatedAt,
                      now.timeIntervalSince(updatedAt) < editorCacheTTL else {
                    return nil
                }
                return state.editors
            }) {
                return fresh
            }
        }

        return await withCheckedContinuation { continuation in
            editorDiscoveryQueue.async {
                let scanned = scanInstalledEditorsUncached()
                editorCacheLock.withLock { state in
                    state.editors = scanned
                    state.updatedAt = Date()
                    state.isRefreshing = false
                }
                continuation.resume(returning: scanned)
            }
        }
    }

    private static func scanInstalledEditorsUncached() -> [OrbitExternalEditorInfo] {
        let workspace = NSWorkspace.shared
        var installed: [OrbitExternalEditorInfo] = []
        installed.reserveCapacity(descriptors.count)
        for desc in descriptors {
            for bundleId in desc.bundleIdentifiers {
                if let appURL = workspace.urlForApplication(withBundleIdentifier: bundleId) {
                    installed.append(
                        OrbitExternalEditorInfo(
                            id: desc.id,
                            name: desc.name,
                            bundleIdentifier: bundleId,
                            appURL: appURL,
                            isTerminal: desc.isTerminal,
                            supportsLineJump: desc.supportsLineJump,
                            systemSymbolName: desc.systemSymbolName
                        )
                    )
                    break
                }
            }
        }
        return installed
    }

    /// Opens `path` (optionally jumping to 1-based `line`) in `preferredEditorId` or the best installed editor.
    @MainActor
    @discardableResult
    public static func open(
        path: String,
        line: Int? = nil,
        preferredEditorId: String? = nil
    ) -> Bool {
        let canonicalPath = canonicalizeLocalPath(path)
        guard !canonicalPath.isEmpty else {
            OrbitMacLogger.shared.log(category: "editor", level: .warning, message: "Refused to open empty path")
            return false
        }

        let installed = detectInstalledEditors()
        guard let target = resolveTargetEditor(preferredEditorId: preferredEditorId, installed: installed) else {
            OrbitMacLogger.shared.log(category: "editor", level: .warning, message: "No installed external editor found for \(canonicalPath)")
            return false
        }

        if target.id == "finder" {
            return revealOrOpenInFinder(canonicalPath)
        }
        if target.isTerminal {
            return openTerminalApp(at: canonicalPath, preferredTerminalId: target.id)
        }

        let clampedLine = line.flatMap { $0 > 0 ? $0 : nil }
        if let clampedLine, target.supportsLineJump {
            launchEditorWithLine(target: target, path: canonicalPath, line: clampedLine)
            return true
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.fileExists(atPath: canonicalPath) else {
                OrbitMacLogger.shared.log(
                    category: "editor",
                    level: .warning,
                    message: "Refused to open non-existent path in \(target.name): \(canonicalPath)"
                )
                return
            }
            Task { @MainActor in
                Self.openViaWorkspace(target: target, canonicalPath: canonicalPath)
            }
        }
        return true
    }

    /// Opens an installed terminal emulator at `cwd` (preferring `preferredTerminalId`, then Ghostty, iTerm2, Warp, Terminal).
    @MainActor
    @discardableResult
    public static func openTerminalApp(at cwd: String, preferredTerminalId: String? = nil) -> Bool {
        let canonicalPath = canonicalizeLocalPath(cwd)
        let terminals = detectInstalledEditors().filter(\.isTerminal)
        let preferredNorm = preferredTerminalId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let chosen = terminals.first(where: {
            !preferredNorm.isEmpty && ($0.id == preferredNorm || $0.bundleIdentifier.lowercased() == preferredNorm)
        }) ?? terminals.first

        guard let terminal = chosen else {
            OrbitMacLogger.shared.log(category: "editor", level: .warning, message: "No macOS terminal app detected")
            return false
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let targetDir: String
            var isDir: ObjCBool = false
            if !canonicalPath.isEmpty, FileManager.default.fileExists(atPath: canonicalPath, isDirectory: &isDir) {
                targetDir = isDir.boolValue
                    ? canonicalPath
                    : URL(fileURLWithPath: canonicalPath).deletingLastPathComponent().path
            } else {
                targetDir = FileManager.default.homeDirectoryForCurrentUser.path
            }
            let dirURL = URL(fileURLWithPath: targetDir, isDirectory: true)
            Task { @MainActor in
                let config = NSWorkspace.OpenConfiguration()
                config.activates = true
                NSWorkspace.shared.open([dirURL], withApplicationAt: terminal.appURL, configuration: config) { _, error in
                    if let error {
                        OrbitMacLogger.shared.log(
                            category: "editor",
                            level: .error,
                            message: "Failed to open terminal \(terminal.name) at \(targetDir): \(error.localizedDescription)"
                        )
                    }
                }
                OrbitMacLogger.shared.log(
                    category: "editor",
                    level: .info,
                    message: "Opened \(terminal.name) at \(targetDir)"
                )
            }
        }
        return true
    }

    /// Opens a local file or directory in its default macOS application (`IPC-04`).
    @MainActor
    @discardableResult
    public static func openLocalFileExternally(_ path: String) -> Bool {
        let canonical = canonicalizeLocalPath(path)
        guard !canonical.isEmpty, FileManager.default.fileExists(atPath: canonical) else {
            OrbitMacLogger.shared.log(category: "editor", level: .warning, message: "Local file not found: \(path)")
            return false
        }
        let url = URL(fileURLWithPath: canonical)
        let ok = NSWorkspace.shared.open(url)
        if !ok {
            OrbitMacLogger.shared.log(category: "editor", level: .error, message: "NSWorkspace failed to open \(canonical)")
        }
        return ok
    }

    /// Reveals a local file or directory in Finder (`IPC-04`).
    @MainActor
    @discardableResult
    public static func revealInFinder(_ path: String) -> Bool {
        let canonical = canonicalizeLocalPath(path)
        guard !canonical.isEmpty else { return false }
        return revealOrOpenInFinder(canonical)
    }

    // MARK: - Private Editor Helpers

    private static func normalizeLocalPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "~" {
            return FileManager.default.homeDirectoryForCurrentUser.path
        }
        if trimmed.hasPrefix("~/") {
            return (trimmed as NSString).expandingTildeInPath
        }
        return trimmed
    }

    /// Canonicalizes any local path to an absolute standardized POSIX path guaranteed to start
    /// with `/`, neutralizing `-`-prefixed CLI flag injection and `..` traversal.
    private static func canonicalizeLocalPath(_ raw: String) -> String {
        let expandedPath = normalizeLocalPath(raw)
        guard !expandedPath.isEmpty else { return "" }
        let canonical = URL(fileURLWithPath: expandedPath).standardizedFileURL.path
        guard canonical.hasPrefix("/") else { return "" }
        return canonical
    }

    @MainActor
    private static func openViaWorkspace(target: OrbitExternalEditorInfo, canonicalPath: String) {
        let fileURL = URL(fileURLWithPath: canonicalPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([fileURL], withApplicationAt: target.appURL, configuration: config) { _, error in
            if let error {
                OrbitMacLogger.shared.log(
                    category: "editor",
                    level: .error,
                    message: "Failed to open \(canonicalPath) in \(target.name): \(error.localizedDescription)"
                )
            }
        }
        OrbitMacLogger.shared.log(
            category: "editor",
            level: .info,
            message: "Opened \(canonicalPath) in \(target.name)"
        )
    }

    private static func resolveTargetEditor(
        preferredEditorId: String?,
        installed: [OrbitExternalEditorInfo]
    ) -> OrbitExternalEditorInfo? {
        let normPref = preferredEditorId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if !normPref.isEmpty,
           let matched = installed.first(where: {
               $0.id == normPref || $0.bundleIdentifier.lowercased() == normPref || $0.name.lowercased() == normPref
           }) {
            return matched
        }
        if let firstCodeEditor = installed.first(where: { !$0.isTerminal && $0.id != "finder" }) {
            return firstCodeEditor
        }
        return installed.first(where: { $0.id == "finder" }) ?? installed.first
    }

    @MainActor
    private static func revealOrOpenInFinder(_ expandedPath: String) -> Bool {
        let canonicalPath = canonicalizeLocalPath(expandedPath)
        guard !canonicalPath.isEmpty else { return false }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonicalPath, isDirectory: &isDir) else {
            OrbitMacLogger.shared.log(category: "editor", level: .warning, message: "Path does not exist for Finder reveal: \(canonicalPath)")
            return false
        }
        let url = URL(fileURLWithPath: canonicalPath, isDirectory: isDir.boolValue)
        if isDir.boolValue {
            return NSWorkspace.shared.open(url)
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return true
    }

    private static func launchEditorWithLine(
        target: OrbitExternalEditorInfo,
        path: String,
        line: Int
    ) {
        let canonicalPath = canonicalizeLocalPath(path)
        guard !canonicalPath.isEmpty,
              let desc = descriptors.first(where: { $0.id == target.id }) else {
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            guard FileManager.default.fileExists(atPath: canonicalPath) else {
                OrbitMacLogger.shared.log(
                    category: "editor",
                    level: .warning,
                    message: "Refused to open non-existent path in \(target.name): \(canonicalPath)"
                )
                return
            }

            if let cliURL = resolveCliBinaryURL(for: target, descriptor: desc) {
                let args: [String]
                switch target.id {
                case "cursor", "vscode", "antigravity":
                    args = ["--goto", "\(canonicalPath):\(line)"]
                case "xcode":
                    args = ["--line", "\(line)", canonicalPath]
                default:
                    args = ["\(canonicalPath):\(line)"]
                }

                let proc = Process()
                proc.executableURL = cliURL
                proc.arguments = args
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    OrbitMacLogger.shared.log(
                        category: "editor",
                        level: .info,
                        message: "Launched \(target.name) CLI at \(canonicalPath):\(line)"
                    )
                    return
                } catch {
                    OrbitMacLogger.shared.log(
                        category: "editor",
                        level: .warning,
                        message: "CLI launch failed for \(target.name) (\(error.localizedDescription)); trying URL/App fallback"
                    )
                }
            }

            Task { @MainActor in
                if let scheme = desc.urlScheme {
                    var components = URLComponents()
                    components.scheme = scheme
                    components.host = "file"
                    components.path = "\(canonicalPath):\(line)"
                    if let schemeURL = components.url, NSWorkspace.shared.open(schemeURL) {
                        OrbitMacLogger.shared.log(
                            category: "editor",
                            level: .info,
                            message: "Opened \(target.name) via URL scheme at \(canonicalPath):\(line)"
                        )
                        return
                    }
                }
                Self.openViaWorkspace(target: target, canonicalPath: canonicalPath)
            }
        }
    }

    private static func resolveCliBinaryURL(
        for editor: OrbitExternalEditorInfo,
        descriptor: Descriptor
    ) -> URL? {
        let fm = FileManager.default
        for relPath in descriptor.bundledCliRelativePaths {
            let candidate = editor.appURL.appendingPathComponent(relPath, isDirectory: false)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        let searchDirs = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path,
        ]
        for bin in descriptor.cliBinaryNames {
            for dir in searchDirs {
                let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(bin)
                if fm.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}

// MARK: - 3. Local Keyboard Shortcut Router (`KEY-02..11`, `SHL-11`, `ZOM-02`)

public enum OrbitMacShortcutDispatch: Equatable, Sendable {
    case action(OrbitShortcutActionId)
    case selectSidebarThread(index: Int)
    case undoArchive
    case zoomIn
    case zoomOut
    case resetZoom
    case doubleEscapeInterrupt
    case closeActiveInspectorTab
    case prevInspectorTab
    case nextInspectorTab
    case focusInspectorFind
    case reloadInspectorBrowser
    case saveActiveEditorFile
}

/// Centralized `@MainActor` AppKit `NSEvent` keyboard shortcut controller supporting all 26
/// canonical `OrbitShortcutActionId` bindings (customizable & synced), `⌘1`–`⌘9`, `⌘Z` archive undo,
/// `⌘=`/`⌘-`/`⌘0` zoom, and `<420ms` Double-Escape interrupt — with strict IME, text input,
/// Ghostty terminal, code editor, and modal sheet suppression guards.
@MainActor
public final class OrbitMacShortcutController {
    public static let doubleEscapeWindowSeconds: TimeInterval = 0.42

    private weak var store: OrbitMacAppStore?
    private let onDispatch: (OrbitMacShortcutDispatch) -> Bool
    private var monitorToken: Any?
    private var lastEscapeTimestamp: TimeInterval = 0

    /// Set to `true` while Settings -> Shortcuts is actively capturing a new user key chord.
    public var isRecordingShortcut: Bool = false

    public init(
        store: OrbitMacAppStore,
        onDispatch: @escaping (OrbitMacShortcutDispatch) -> Bool
    ) {
        self.store = store
        self.onDispatch = onDispatch
    }

    private struct EventMonitorCleanupBox: @unchecked Sendable {
        let token: Any
    }

    deinit {
        if let token = monitorToken {
            let box = EventMonitorCleanupBox(token: token)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.token)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(box.token)
                }
            }
        }
    }

    public func install() {
        guard monitorToken == nil else { return }
        monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        OrbitMacLogger.shared.log(category: "shortcuts", level: .debug, message: "Installed local keyDown shortcut monitor")
    }

    public func uninstall() {
        if let token = monitorToken {
            NSEvent.removeMonitor(token)
            monitorToken = nil
            OrbitMacLogger.shared.log(category: "shortcuts", level: .debug, message: "Removed local keyDown shortcut monitor")
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let store else { return event }
        guard !(isRecordingShortcut || store.shortcuts.isRecordingShortcut) else { return event }

        let firstResponder = event.window?.firstResponder
        if Self.shouldSuppressShortcut(for: event, firstResponder: firstResponder) {
            return event
        }

        // Handle Double-Escape (`< 420ms`) interrupt safely without consuming single Escape.
        if event.keyCode == UInt16(kVK_Escape),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty,
           !event.isARepeat {
            if let window = event.window, (window.attachedSheet != nil || window.sheetParent != nil) {
                lastEscapeTimestamp = 0
                return event
            }
            let now = event.timestamp
            if lastEscapeTimestamp > 0, (now - lastEscapeTimestamp) < Self.doubleEscapeWindowSeconds {
                lastEscapeTimestamp = 0
                if store.activeAgentBusy || store.activeAgent?.isAwaitingPermission == true {
                    if onDispatch(.doubleEscapeInterrupt) {
                        return nil
                    }
                }
            } else {
                lastEscapeTimestamp = now
            }
            return event
        }

        let activeTabKind: OrbitSidePanelTabKind? = {
            if store.workbench.focusedInspectorSlot == 1,
               let splitTab = store.sidePanel.splitSecondaryTab {
                return splitTab.kind
            }
            return store.sidePanel.activeTab?.kind
        }()
        let isLaunchpadActive: Bool = {
            guard let scope = store.activeInspectorScope else { return false }
            return store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        }()

        guard let dispatch = Self.resolveDispatch(
            for: event,
            shortcuts: store.shortcuts,
            firstResponder: firstResponder,
            hasPendingArchiveUndo: store.ui.lastArchivedUndo != nil,
            isInspectorOpen: store.sidePanel.isActiveScopeOpen,
            activeInspectorTabKind: activeTabKind,
            openInspectorTabCount: store.sidePanel.tabs.count,
            isResponderInInspector: Self.isResponderInsideInspector(firstResponder, window: event.window),
            isInspectorFocused: store.workbench.isInspectorFocused,
            isLaunchpadActive: isLaunchpadActive
        ) else {
            return event
        }

        if event.isARepeat && !Self.allowsAutoRepeat(dispatch) {
            return nil
        }

        return onDispatch(dispatch) ? nil : event
    }

    // MARK: - Strict Suppression Guards (Pure & Unit-Testable)

    /// Returns `true` when `event` MUST pass through untouched to non-workspace windows/panels,
    /// tray mode (`event.window == nil`), active Media Lightbox, IME, text editing, terminal PTY,
    /// code editor, or an attached modal sheet.
    public static func shouldSuppressShortcut(for event: NSEvent, firstResponder: NSResponder?) -> Bool {
        // 0. Tray mode (`event.window == nil`), non-workspace window / floating panel, or active in-window
        // Media Lightbox guard: never intercept shortcuts (including zoom, approvals, `⌘1–⌘9`, `⌘⇧E`,
        // or Double-Escape) unless an unobstructed `MainWorkspaceWindowController` window owns the event.
        guard let window = event.window,
              !(window is NSPanel),
              let workspaceController = window.windowController as? MainWorkspaceWindowController,
              !workspaceController.isMediaLightboxPresented else {
            return true
        }

        // 1. IME composition (`hasMarkedText()`): NEVER intercept while CJK / dead-key composition is active.
        if let inputClient = firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
            return true
        }

        let mods = relevantModifiers(from: event)
        let isEscape = event.keyCode == UInt16(kVK_Escape) && mods.isEmpty

        // 2. Modal sheet guard (`window.attachedSheet != nil` or focused inside an active sheet):
        // return `true` so events pass untouched to AppKit and sheets dismiss cleanly on `Esc` / `⌘W`.
        if window.attachedSheet != nil || window.sheetParent != nil {
            return true
        }

        // 3. Ghostty / PTY terminal guard: pass raw shell keys AND terminal-local chords
        // (`⌘K`, `⌘F`, `⌘=`/`⌘-`/`⌘0` font zoom, `⌘⇧D`/`⌘⌥D` splits, `⌘↑`/`⌘↓` OSC 133 jump,
        // `⌘G`/`⌘⇧G` find nav) straight through to the terminal view while permitting `⌃\`` & global nav.
        if isResponderInsideTerminal(firstResponder) {
            let isCtrlBacktick = mods == [.control] && event.keyCode == UInt16(kVK_ANSI_Grave)
            if isCtrlBacktick {
                return false
            }
            if !mods.contains(.command) {
                return true
            }
            let code = event.keyCode
            if mods == [.command] {
                if code == UInt16(kVK_ANSI_K)
                    || code == UInt16(kVK_ANSI_F)
                    || code == UInt16(kVK_ANSI_Equal)
                    || code == UInt16(kVK_ANSI_KeypadPlus)
                    || code == UInt16(kVK_ANSI_Minus)
                    || code == UInt16(kVK_ANSI_KeypadMinus)
                    || code == UInt16(kVK_ANSI_0)
                    || code == UInt16(kVK_ANSI_Keypad0)
                    || code == UInt16(kVK_UpArrow)
                    || code == UInt16(kVK_DownArrow)
                    || code == UInt16(kVK_ANSI_G) {
                    return true
                }
            } else if mods == [.command, .shift] {
                if code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_ANSI_G)
                    || code == UInt16(kVK_ANSI_Equal) {
                    return true
                }
            } else if mods == [.command, .option] {
                if code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_LeftArrow)
                    || code == UInt16(kVK_RightArrow)
                    || code == UInt16(kVK_UpArrow)
                    || code == UInt16(kVK_DownArrow) {
                    return true
                }
            }
            return false
        }

        // 4. Code editor guard: yield editor-local shortcuts (`⌘S` save, `⌘E` toggle view/edit,
        // `⌘⇧E` inline AI edit, `⌘I` hover, `⌘.` quick fix, `⌘/` toggle comment, `⌘K`/`⌘D`/`⌘F`,
        // `⌃G` go-to-line, `⌘⇧O` symbol outline, and non-Command keys) to `OrbitCodeEditorTextView`.
        if isResponderInsideCodeEditor(firstResponder) {
            if mods == [.control] && event.keyCode == UInt16(kVK_ANSI_G) {
                return true
            }
            if !mods.contains(.command) {
                return true
            }
            let code = event.keyCode
            if mods == [.command] {
                if code == UInt16(kVK_ANSI_K)
                    || code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_ANSI_F)
                    || code == UInt16(kVK_ANSI_S)
                    || code == UInt16(kVK_ANSI_E)
                    || code == UInt16(kVK_ANSI_I)
                    || code == UInt16(kVK_ANSI_Period)
                    || code == UInt16(kVK_ANSI_Slash) {
                    return true
                }
            } else if mods == [.command, .shift] {
                if code == UInt16(kVK_ANSI_E) || code == UInt16(kVK_ANSI_O) {
                    return true
                }
            }
        }

        // 5. Editable text input (`NSTextView` / `NSTextField`):
        // suppress bare typing & standard macOS text editing chords while allowing global `⌘`-chords
        // and composer `Shift+Tab` mode cycling.
        if isEditableTextResponder(firstResponder) {
            // Composer `Shift+Tab` cycles session mode (`KEY-10`).
            if event.keyCode == UInt16(kVK_Tab) && mods == [.shift] && isMainComposerResponder(firstResponder) {
                return false
            }
            // Allow Double-Escape check to observe Escape without suppressing it here (single Esc still passes through).
            if isEscape {
                return false
            }
            // Never steal non-Command typing/cursor/Emacs bindings inside text inputs.
            if !mods.contains(.command) {
                return true
            }
            // Never steal standard macOS text editing chords inside text inputs.
            if isStandardTextEditingCommand(event: event, mods: mods, firstResponder: firstResponder) {
                return true
            }
        }

        return false
    }

    // MARK: - Event -> OrbitKeyChord Conversion & Action Matching

    /// Converts an AppKit `NSEvent` into a canonical `OrbitKeyChord` (handling physical keyCodes,
    /// `Shift+Tab` backtab, Option-dead-key characters, and Keypad zoom keys cleanly).
    public static func chord(from event: NSEvent) -> OrbitKeyChord? {
        let flags = relevantModifiers(from: event)
        var orbitMods: OrbitKeyModifiers = []
        if flags.contains(.command) { orbitMods.insert(.mod) }
        if flags.contains(.control) { orbitMods.insert(.control) }
        if flags.contains(.option) { orbitMods.insert(.option) }
        if flags.contains(.shift) { orbitMods.insert(.shift) }

        guard let baseKey = normalizedBaseKey(from: event) else {
            return nil
        }
        return OrbitKeyChord(key: baseKey, modifiers: orbitMods)
    }

    public static func keyChord(from event: NSEvent) -> OrbitKeyChord? {
        chord(from: event)
    }

    /// Resolves a non-suppressed `NSEvent` into its semantic `OrbitMacShortcutDispatch`.
    public static func resolveDispatch(
        for event: NSEvent,
        shortcuts: OrbitMacShortcutStore,
        firstResponder: NSResponder?,
        hasPendingArchiveUndo: Bool,
        isInspectorOpen: Bool = false,
        activeInspectorTabKind: OrbitSidePanelTabKind? = nil,
        openInspectorTabCount: Int = 0,
        isResponderInInspector: Bool = false,
        isInspectorFocused: Bool = false,
        isLaunchpadActive: Bool = false
    ) -> OrbitMacShortcutDispatch? {
        let flags = relevantModifiers(from: event)
        let inspectorActive = isResponderInInspector || isInspectorFocused

        // 0. Context-aware Inspector shortcuts when Inspector is open (`⌘W`, `⌘⇧[`, `⌘⇧]`, `⌘F`, `⌘R`, `⌘S`).
        if isInspectorOpen {
            if flags == [.command, .shift] && openInspectorTabCount > 1 {
                if event.keyCode == UInt16(kVK_ANSI_LeftBracket) {
                    return .prevInspectorTab
                }
                if event.keyCode == UInt16(kVK_ANSI_RightBracket) {
                    return .nextInspectorTab
                }
            }
            if inspectorActive {
                if flags == [.command]
                    && event.keyCode == UInt16(kVK_ANSI_W)
                    && (openInspectorTabCount > 0 || isLaunchpadActive) {
                    return .closeActiveInspectorTab
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_R) && activeInspectorTabKind == .browser {
                    return .reloadInspectorBrowser
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_S) && activeInspectorTabKind == .fileViewer {
                    return .saveActiveEditorFile
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_F),
                   let kind = activeInspectorTabKind,
                   (kind == .review || kind == .files || kind == .fileViewer || kind == .terminal) {
                    return .focusInspectorFind
                }
            }
        }

        // 1. OS-reserved Window Zoom (`⌘=`, `⌘⇧=`, `⌘+`, `⌘-`, `⌘0` + Keypad equivalents)
        if flags == [.command] || flags == [.command, .shift] {
            if isZoomInEvent(event, flags: flags) {
                return .zoomIn
            }
        }
        if flags == [.command] {
            if isZoomOutEvent(event) {
                return .zoomOut
            }
            if isZoomResetEvent(event) {
                return .resetZoom
            }
        }

        // 2. Archive Undo (`⌘Z`) strictly outside editable text inputs when an undo record is active
        if flags == [.command],
           (event.keyCode == UInt16(kVK_ANSI_Z) || event.charactersIgnoringModifiers?.lowercased() == "z"),
           hasPendingArchiveUndo,
           !isEditableTextResponder(firstResponder) {
            return .undoArchive
        }

        // 3. Direct thread jump (`⌘1`–`⌘9`)
        if flags == [.command], let digitIndex = oneBasedDigitIndex(from: event) {
            return .selectSidebarThread(index: digitIndex)
        }

        // 4. Match all 26 canonical `OrbitShortcutActionId` bindings (custom override or default + altDefault)
        guard let pressedChord = chord(from: event) else { return nil }
        for def in OrbitShortcutRegistryLogic.actions {
            let effective = shortcuts.effectiveChord(for: def.id)
            if pressedChord == effective {
                return .action(def.id)
            }
            if shortcuts.customBindings[def.id.rawValue] == nil,
               let alt = def.altDefaultChord,
               pressedChord == alt {
                return .action(def.id)
            }
        }

        return nil
    }

    // MARK: - Private Classification Helpers

    private static func allowsAutoRepeat(_ dispatch: OrbitMacShortcutDispatch) -> Bool {
        switch dispatch {
        case .zoomIn, .zoomOut:
            return true
        case let .action(actionId):
            switch actionId {
            case .prevWorkspaceSession, .nextWorkspaceSession, .approvalPrev, .approvalNext:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func relevantModifiers(from event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
    }

    private static func isResponderInsideInspector(_ responder: NSResponder?, window: NSWindow?) -> Bool {
        if let controller = window?.windowController as? MainWorkspaceWindowController {
            return controller.isResponderInsideInspector(responder)
        }
        return false
    }

    private static func isResponderInsideTerminal(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let node = current {
            if node is OrbitTerminalHostNSView {
                return true
            }
            let className = NSStringFromClass(type(of: node))
            if className.contains("OrbitTerminalHostNSView")
                || className.contains("OrbitPtyFallbackTextView")
                || className.contains("Ghostty") {
                return true
            }
            if let view = node as? NSView {
                current = view.superview
            } else {
                break
            }
        }
        return false
    }

    private static func isResponderInsideCodeEditor(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let node = current {
            let className = NSStringFromClass(type(of: node))
            if className.contains("OrbitCodeEditor") {
                return true
            }
            if let view = node as? NSView {
                current = view.superview
            } else {
                break
            }
        }
        return false
    }

    private static func isMainComposerResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is OrbitMacComposerTextView {
            return true
        }
        return NSStringFromClass(type(of: responder)).contains("OrbitMacComposerTextView")
    }

    private static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        if let text = responder as? NSText {
            return text.isEditable
        }
        return false
    }

    private static func isStandardTextEditingCommand(
        event: NSEvent,
        mods: NSEvent.ModifierFlags,
        firstResponder: NSResponder?
    ) -> Bool {
        let code = event.keyCode
        // Standard copy/paste/cut/select-all/undo/redo/arrow selection chords
        if mods == [.command] {
            switch code {
            case UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_V), UInt16(kVK_ANSI_X),
                 UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_Z),
                 UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow),
                 UInt16(kVK_UpArrow), UInt16(kVK_DownArrow):
                return true
            case UInt16(kVK_Delete):
                // Preserve `⌘⌫` (delete-to-line-start) whenever the text editor has text;
                // allow `⌘⌫` approval deny when the composer/input is empty.
                if let text = firstResponder as? NSText, !text.string.isEmpty {
                    return true
                }
                if let field = firstResponder as? NSTextField, !field.stringValue.isEmpty {
                    return true
                }
                return false
            default:
                return false
            }
        }
        if mods == [.command, .shift] {
            switch code {
            case UInt16(kVK_ANSI_Z),
                 UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow),
                 UInt16(kVK_UpArrow), UInt16(kVK_DownArrow):
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func isZoomInEvent(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_Equal) || event.keyCode == UInt16(kVK_ANSI_KeypadPlus) {
            return true
        }
        let ch = event.charactersIgnoringModifiers ?? ""
        if flags == [.command] && (ch == "=" || ch == "+") {
            return true
        }
        if flags == [.command, .shift] && (ch == "+" || ch == "=") {
            return true
        }
        return false
    }

    private static func isZoomOutEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_Minus) || event.keyCode == UInt16(kVK_ANSI_KeypadMinus) {
            return true
        }
        return event.charactersIgnoringModifiers == "-"
    }

    private static func isZoomResetEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_0) || event.keyCode == UInt16(kVK_ANSI_Keypad0) {
            return true
        }
        return event.charactersIgnoringModifiers == "0"
    }

    private static func oneBasedDigitIndex(from event: NSEvent) -> Int? {
        switch event.keyCode {
        case UInt16(kVK_ANSI_1): return 1
        case UInt16(kVK_ANSI_2): return 2
        case UInt16(kVK_ANSI_3): return 3
        case UInt16(kVK_ANSI_4): return 4
        case UInt16(kVK_ANSI_5): return 5
        case UInt16(kVK_ANSI_6): return 6
        case UInt16(kVK_ANSI_7): return 7
        case UInt16(kVK_ANSI_8): return 8
        case UInt16(kVK_ANSI_9): return 9
        default:
            if let ch = event.charactersIgnoringModifiers, ch.count == 1,
               let num = Int(ch), (1...9).contains(num) {
                return num
            }
            return nil
        }
    }

    private static func normalizedBaseKey(from event: NSEvent) -> String? {
        // 1. Physical special keys first (immune to Shift+Tab backtab `\u{19}` & Option diacritics).
        switch event.keyCode {
        case UInt16(kVK_Escape): return "Escape"
        case UInt16(kVK_Tab): return "Tab"
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter): return "Enter"
        case UInt16(kVK_Delete): return "Backspace"
        case UInt16(kVK_ForwardDelete): return "Delete"
        case UInt16(kVK_Space): return "Space"
        case UInt16(kVK_LeftArrow): return "ArrowLeft"
        case UInt16(kVK_RightArrow): return "ArrowRight"
        case UInt16(kVK_DownArrow): return "ArrowDown"
        case UInt16(kVK_UpArrow): return "ArrowUp"
        case UInt16(kVK_F1): return "F1"
        case UInt16(kVK_F2): return "F2"
        case UInt16(kVK_F3): return "F3"
        case UInt16(kVK_F4): return "F4"
        case UInt16(kVK_F5): return "F5"
        case UInt16(kVK_F6): return "F6"
        case UInt16(kVK_F7): return "F7"
        case UInt16(kVK_F8): return "F8"
        case UInt16(kVK_F9): return "F9"
        case UInt16(kVK_F10): return "F10"
        case UInt16(kVK_F11): return "F11"
        case UInt16(kVK_F12): return "F12"
        default: break
        }

        // 2. Unmodified character (respects non-QWERTY layouts like AZERTY/Dvorak for letters/punctuation).
        if let raw = event.charactersIgnoringModifiers, raw.count == 1, let ch = raw.first {
            if ch.isASCII && ch.isLetter {
                return String(ch).uppercased()
            }
            if ch.isASCII && ch.isNumber {
                return String(ch)
            }
            let punctuation: Set<Character> = ["\\", "[", "]", ";", ",", ".", "/", "`", "-", "=", "'"]
            if punctuation.contains(ch) {
                return String(ch)
            }
        }

        // 3. Physical ANSI keyCode fallback when Option/Shift produces non-ASCII glyphs (e.g. `⌥O` -> `ø`).
        switch event.keyCode {
        case UInt16(kVK_ANSI_Grave): return "`"
        case UInt16(kVK_ANSI_Minus): return "-"
        case UInt16(kVK_ANSI_Equal): return "="
        case UInt16(kVK_ANSI_LeftBracket): return "["
        case UInt16(kVK_ANSI_RightBracket): return "]"
        case UInt16(kVK_ANSI_Backslash): return "\\"
        case UInt16(kVK_ANSI_Semicolon): return ";"
        case UInt16(kVK_ANSI_Quote): return "'"
        case UInt16(kVK_ANSI_Comma): return ","
        case UInt16(kVK_ANSI_Period): return "."
        case UInt16(kVK_ANSI_Slash): return "/"
        case UInt16(kVK_ANSI_0): return "0"
        case UInt16(kVK_ANSI_1): return "1"
        case UInt16(kVK_ANSI_2): return "2"
        case UInt16(kVK_ANSI_3): return "3"
        case UInt16(kVK_ANSI_4): return "4"
        case UInt16(kVK_ANSI_5): return "5"
        case UInt16(kVK_ANSI_6): return "6"
        case UInt16(kVK_ANSI_7): return "7"
        case UInt16(kVK_ANSI_8): return "8"
        case UInt16(kVK_ANSI_9): return "9"
        case UInt16(kVK_ANSI_A): return "A"
        case UInt16(kVK_ANSI_B): return "B"
        case UInt16(kVK_ANSI_C): return "C"
        case UInt16(kVK_ANSI_D): return "D"
        case UInt16(kVK_ANSI_E): return "E"
        case UInt16(kVK_ANSI_F): return "F"
        case UInt16(kVK_ANSI_G): return "G"
        case UInt16(kVK_ANSI_H): return "H"
        case UInt16(kVK_ANSI_I): return "I"
        case UInt16(kVK_ANSI_J): return "J"
        case UInt16(kVK_ANSI_K): return "K"
        case UInt16(kVK_ANSI_L): return "L"
        case UInt16(kVK_ANSI_M): return "M"
        case UInt16(kVK_ANSI_N): return "N"
        case UInt16(kVK_ANSI_O): return "O"
        case UInt16(kVK_ANSI_P): return "P"
        case UInt16(kVK_ANSI_Q): return "Q"
        case UInt16(kVK_ANSI_R): return "R"
        case UInt16(kVK_ANSI_S): return "S"
        case UInt16(kVK_ANSI_T): return "T"
        case UInt16(kVK_ANSI_U): return "U"
        case UInt16(kVK_ANSI_V): return "V"
        case UInt16(kVK_ANSI_W): return "W"
        case UInt16(kVK_ANSI_X): return "X"
        case UInt16(kVK_ANSI_Y): return "Y"
        case UInt16(kVK_ANSI_Z): return "Z"
        default:
            return nil
        }
    }
}
