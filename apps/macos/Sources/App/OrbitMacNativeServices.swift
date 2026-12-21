import AppKit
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

    private final class TimestampFormatterBox: @unchecked Sendable {
        let formatter: ISO8601DateFormatter

        init() {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.formatter = fmt
        }
    }

    private static let timestampFormatterLock = OSAllocatedUnfairLock<TimestampFormatterBox>(
        initialState: TimestampFormatterBox()
    )

    private static func formatTimestampOnWriteQueue(_ date: Date) -> String {
        timestampFormatterLock.withLock { box in
            box.formatter.string(from: date)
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

    public static func editorId(for ffiKind: FfiExternalEditorKind) -> String {
        switch ffiKind {
        case .cursor: return "cursor"
        case .vsCode: return "vscode"
        case .zed: return "zed"
        case .terminal: return "terminal"
        case .fileManager: return "finder"
        }
    }

    /// Maps an editor identifier to an SSH-capable `FfiExternalEditorKind` without falsely mapping
    /// non-Cursor editors (Xcode, Antigravity, Sublime, Ghostty, iTerm2, Warp) to `.cursor`.
    public static func resolveRemoteSshEditorKind(preferredEditorId: String?) -> FfiExternalEditorKind {
        let raw = (preferredEditorId ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch raw {
        case "cursor":
            return .cursor
        case "vscode", "code", "vs_code":
            return .vsCode
        case "zed":
            return .zed
        case "terminal", "ghostty", "iterm2", "warp":
            return .terminal
        default:
            let installedIds = Set(detectInstalledEditors().map(\.id))
            if installedIds.contains("vscode") { return .vsCode }
            if installedIds.contains("cursor") { return .cursor }
            if installedIds.contains("zed") { return .zed }
            return .terminal
        }
    }

    /// Unified local + SSH remote workspace/file launcher shared across Toolbar `···`, Main Menu (`⌘⇧O`),
    /// Command Palette, and Sidebar context menus.
    @MainActor
    public static func openWorkspaceOrFile(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences? = nil,
        pathOrCwd: String,
        line: Int? = nil,
        explicitIsLocalHost: Bool? = nil,
        explicitSshAlias: String?? = nil,
        explicitEditorId: String? = nil,
        explicitFfiKind: FfiExternalEditorKind? = nil,
        showSuccessToastLabel: String? = nil
    ) {
        let trimmed = pathOrCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            store.showToast(OrbitL10n.tr("No active workspace directory"), style: .info)
            return
        }

        let isLocal = explicitIsLocalHost ?? store.isActiveHostLocal
        let preferredPref = preferences?.preferredExternalEditor ?? store.windowPreferences?.preferredExternalEditor
        let cleanPref = (preferredPref?.isEmpty == true) ? nil : preferredPref

        if isLocal {
            let resolvedLocalPath: String = {
                if trimmed.hasPrefix("~") {
                    return (trimmed as NSString).expandingTildeInPath
                }
                if trimmed.hasPrefix("/") {
                    return trimmed
                }
                let base = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !base.isEmpty else { return trimmed }
                let expandedBase = base.hasPrefix("~") ? (base as NSString).expandingTildeInPath : base
                return (expandedBase as NSString).appendingPathComponent(trimmed)
            }()
            let resolvedId = explicitEditorId ?? explicitFfiKind.map(editorId(for:)) ?? cleanPref
            if open(path: resolvedLocalPath, line: line, preferredEditorId: resolvedId) {
                if let label = showSuccessToastLabel, !label.isEmpty {
                    store.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
                }
            } else if let label = showSuccessToastLabel, !label.isEmpty {
                store.showToast(OrbitL10n.fmt("%@ is not installed on this Mac", label), style: .warning)
            } else {
                store.showToast(OrbitL10n.tr("No external editor found"), style: .warning)
            }
            return
        }

        guard let desktop = store.session?.desktop else {
            store.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        let sshTarget: String? = {
            if let explicitSshAlias {
                return explicitSshAlias
            }
            return store.fleet.activeHost?.sshAlias
        }()
        let remotePath: String = {
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
                return trimmed
            }
            let base = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !base.isEmpty else { return trimmed }
            let cleanBase = base.hasSuffix("/") ? String(base.dropLast()) : base
            return "\(cleanBase)/\(trimmed)"
        }()
        let chosenKind = explicitFfiKind ?? resolveRemoteSshEditorKind(preferredEditorId: explicitEditorId ?? cleanPref)

        Task { @MainActor [weak store] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openInEditor(editor: chosenKind, cwd: remotePath, sshTarget: sshTarget)
                }
                if let label = showSuccessToastLabel, !label.isEmpty {
                    store?.showToast(OrbitL10n.fmt("Opened in %@", label), style: .success)
                }
            } catch {
                store?.lastActionError = error.localizedDescription
                store?.showToast(error.localizedDescription, style: .error)
            }
        }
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
