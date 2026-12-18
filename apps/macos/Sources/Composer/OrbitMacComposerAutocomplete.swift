import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - `/` Slash Command & `@` Workspace/Agent Autocomplete Engine

public enum OrbitComposerCompletionTrigger: Equatable, Sendable {
    case slash
    case at
}

public struct OrbitComposerActiveToken: Equatable, Sendable {
    public let trigger: OrbitComposerCompletionTrigger
    public let query: String
    /// UTF-16 range covering the trigger character + query to replace upon acceptance.
    public let replaceRange: NSRange

    public init(trigger: OrbitComposerCompletionTrigger, query: String, replaceRange: NSRange) {
        self.trigger = trigger
        self.query = query
        self.replaceRange = replaceRange
    }
}

public struct OrbitComposerCompletionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let trigger: OrbitComposerCompletionTrigger
    public let title: String
    public let subtitle: String
    public let badge: String?
    public let iconName: String
    /// Raw text inserted (e.g., `/plan` or `@Sources/App/OrbitMacApp.swift`).
    public let insertionText: String

    public init(
        id: String,
        trigger: OrbitComposerCompletionTrigger,
        title: String,
        subtitle: String,
        badge: String? = nil,
        iconName: String,
        insertionText: String
    ) {
        self.id = id
        self.trigger = trigger
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.iconName = iconName
        self.insertionText = insertionText
    }
}

public enum OrbitComposerCompletionParser {
    /// Detects an active `/` or `@` completion token immediately preceding `cursorUtf16Offset`.
    /// Rejects mid-word triggers (e.g. `user@domain.com`, `https://foo/bar`) and whitespace-broken tokens.
    public static func activeToken(in text: String, cursorUtf16Offset: Int) -> OrbitComposerActiveToken? {
        let ns = text as NSString
        let length = ns.length
        let clampedCursor = min(max(0, cursorUtf16Offset), length)
        guard clampedCursor > 0 else { return nil }

        // Walk backward to the nearest whitespace or newline boundary.
        var scan = clampedCursor
        while scan > 0 {
            let unit = ns.character(at: scan - 1)
            if isWhitespaceUtf16(unit) {
                break
            }
            scan -= 1
        }
        guard scan < clampedCursor else { return nil }

        let firstUnit = ns.character(at: scan)
        let trigger: OrbitComposerCompletionTrigger
        if firstUnit == 0x2F /* '/' */ {
            // Slash commands trigger only at line start (or message start) so file paths like `a/b` never pop.
            if scan > 0 {
                let before = ns.character(at: scan - 1)
                if before != 0x0A /* '\n' */ && before != 0x0D /* '\r' */ {
                    return nil
                }
            }
            trigger = .slash
        } else if firstUnit == 0x40 /* '@' */ {
            trigger = .at
        } else {
            return nil
        }

        let tokenRange = NSRange(location: scan, length: clampedCursor - scan)
        let queryRange = NSRange(location: scan + 1, length: max(0, clampedCursor - scan - 1))
        let query = ns.substring(with: queryRange)
        return OrbitComposerActiveToken(trigger: trigger, query: query, replaceRange: tokenRange)
    }

    /// Replaces `token.replaceRange` with `item.insertionText` (quoting `@` paths containing spaces)
    /// plus a trailing space, returning the updated string and new UTF-16 cursor offset.
    public static func apply(
        item: OrbitComposerCompletionItem,
        replacing token: OrbitComposerActiveToken,
        in text: String
    ) -> (text: String, cursorUtf16Offset: Int) {
        let ns = text as NSString
        let safeLoc = min(max(0, token.replaceRange.location), ns.length)
        let safeLen = min(max(0, token.replaceRange.length), max(0, ns.length - safeLoc))
        let safeRange = NSRange(location: safeLoc, length: safeLen)

        let formattedInsertion: String = {
            if item.trigger == .at && item.insertionText.hasPrefix("@") {
                let payload = String(item.insertionText.dropFirst())
                if payload.contains(" ") && !(payload.hasPrefix("\"") && payload.hasSuffix("\"")) {
                    return "@\"\(payload)\" "
                }
            }
            return item.insertionText.hasSuffix(" ") ? item.insertionText : "\(item.insertionText) "
        }()

        let updated = ns.replacingCharacters(in: safeRange, with: formattedInsertion)
        let nextCursor = safeLoc + (formattedInsertion as NSString).length
        return (updated, nextCursor)
    }

    private static func isWhitespaceUtf16(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x0C
    }
}

public enum OrbitComposerCompletionRanker {
    public static func rank(
        trigger: OrbitComposerCompletionTrigger,
        query: String,
        slashCommands: [FfiSlashCommand],
        workspaceFiles: [String],
        agentHandles: [(handle: String, title: String, hostName: String)],
        limit: Int = 10
    ) -> [OrbitComposerCompletionItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch trigger {
        case .slash:
            let sourceCommands: [OrbitComposerCompletionItem] = {
                if !slashCommands.isEmpty {
                    return slashCommands.map { cmd in
                        let normalized = cmd.command.hasPrefix("/") ? cmd.command : "/\(cmd.command)"
                        return OrbitComposerCompletionItem(
                            id: "slash:\(cmd.id)",
                            trigger: .slash,
                            title: normalized,
                            subtitle: cmd.description.isEmpty ? cmd.label : cmd.description,
                            badge: cmd.shortcutKey,
                            iconName: "command",
                            insertionText: normalized
                        )
                    }
                }
                return Self.fallbackSlashCommands
            }()

            return scoreAndSort(items: sourceCommands, query: q, limit: limit)

        case .at:
            var pool: [OrbitComposerCompletionItem] = []
            pool.reserveCapacity(workspaceFiles.count + agentHandles.count)

            for peer in agentHandles {
                let cleanHandle = peer.handle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleanHandle.isEmpty else { continue }
                pool.append(
                    OrbitComposerCompletionItem(
                        id: "agent:\(cleanHandle):\(peer.hostName)",
                        trigger: .at,
                        title: "@\(cleanHandle)",
                        subtitle: peer.title.isEmpty ? peer.hostName : "\(peer.title) · \(peer.hostName)",
                        badge: "Agent",
                        iconName: "sparkles",
                        insertionText: "@\(cleanHandle)"
                    )
                )
            }

            for file in workspaceFiles {
                let clean = file.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let filename = (clean as NSString).lastPathComponent
                let dir = (clean as NSString).deletingLastPathComponent
                pool.append(
                    OrbitComposerCompletionItem(
                        id: "file:\(clean)",
                        trigger: .at,
                        title: filename.isEmpty ? clean : filename,
                        subtitle: dir.isEmpty || dir == "." ? clean : dir,
                        badge: "File",
                        iconName: "doc.text",
                        insertionText: "@\(clean)"
                    )
                )
            }

            return scoreAndSort(items: pool, query: q, limit: limit)
        }
    }

    private static func scoreAndSort(
        items: [OrbitComposerCompletionItem],
        query: String,
        limit: Int
    ) -> [OrbitComposerCompletionItem] {
        guard !query.isEmpty else {
            return Array(items.prefix(limit))
        }
        var scored: [(score: Int, item: OrbitComposerCompletionItem)] = []
        scored.reserveCapacity(items.count)

        for item in items {
            let titleLower = item.title.lowercased()
            let strippedTitle = titleLower.trimmingCharacters(in: CharacterSet(charactersIn: "/@"))
            let insertLower = item.insertionText.lowercased()
            let subLower = item.subtitle.lowercased()

            let score: Int?
            if strippedTitle == query || titleLower == query {
                score = 100
            } else if strippedTitle.hasPrefix(query) || titleLower.hasPrefix(query) {
                score = 80
            } else if insertLower.contains("/\(query)") || insertLower.contains("-\(query)") || insertLower.contains("_\(query)") {
                score = 65
            } else if strippedTitle.contains(query) || insertLower.contains(query) {
                score = 50
            } else if subLower.contains(query) {
                score = 30
            } else {
                score = nil
            }
            if let score {
                scored.append((score, item))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.item.title.count != rhs.item.title.count { return lhs.item.title.count < rhs.item.title.count }
            return lhs.item.title < rhs.item.title
        }
        return scored.prefix(limit).map(\.item)
    }

    private static let fallbackSlashCommands: [OrbitComposerCompletionItem] = [
        OrbitComposerCompletionItem(id: "builtin:btw", trigger: .slash, title: "/btw", subtitle: "Ask a side question without derailing the active turn", badge: "Side", iconName: "bubble.left.and.text.bubble.right", insertionText: "/btw"),
        OrbitComposerCompletionItem(id: "builtin:plan", trigger: .slash, title: "/plan", subtitle: "Design an implementation plan before editing", badge: "Mode", iconName: "list.bullet.clipboard", insertionText: "/plan"),
        OrbitComposerCompletionItem(id: "builtin:review", trigger: .slash, title: "/review", subtitle: "Review current working tree diff and findings", badge: "Git", iconName: "doc.text.magnifyingglass", insertionText: "/review"),
        OrbitComposerCompletionItem(id: "builtin:compact", trigger: .slash, title: "/compact", subtitle: "Compact long conversation context", badge: "Ctx", iconName: "arrow.down.right.and.arrow.up.left", insertionText: "/compact"),
        OrbitComposerCompletionItem(id: "builtin:clear", trigger: .slash, title: "/clear", subtitle: "Start a clean turn context", badge: "Reset", iconName: "eraser", insertionText: "/clear"),
    ]
}

// MARK: - Opt-In macOS Context Capture (Latest Screenshot + Active Windows List)

public enum OrbitMacContextCaptureService {
    /// Finds the newest macOS screenshot saved within the last 24 hours in the user's configured
    /// `com.apple.screencapture` directory (defaults to `~/Desktop`). Never prompts for Screen Recording!
    public static func latestScreenshotURL(maxAgeSeconds: TimeInterval = 86_400) -> URL? {
        let fm = FileManager.default
        let configuredDir = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        let searchDir: URL = {
            if let configuredDir, !configuredDir.isEmpty {
                return URL(fileURLWithPath: (configuredDir as NSString).expandingTildeInPath, isDirectory: true)
            }
            return fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
        }()

        guard let contents = try? fm.contentsOfDirectory(
            at: searchDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)
        let allowedExts: Set<String> = ["png", "jpg", "jpeg", "heic"]
        var newest: (url: URL, date: Date)?

        for url in contents {
            let ext = url.pathExtension.lowercased()
            guard allowedExts.contains(ext) else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  vals.isRegularFile == true,
                  let modified = vals.contentModificationDate,
                  modified >= cutoff else {
                continue
            }
            if let current = newest {
                if modified > current.date {
                    newest = (url, modified)
                }
            } else {
                newest = (url, modified)
            }
        }
        return newest?.url
    }

    /// Reads visible non-Orbit desktop application titles via `CGWindowListCopyWindowInfo` strictly
    /// on explicit user click so users can share active macOS context with their agent.
    public static func activeVisibleWindowSummaries(limit: Int = 6) -> [String] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        var seen: Set<String> = []
        var summaries: [String] = []

        for entry in list {
            if let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid == myPID {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            let owner = (entry[kCGWindowOwnerName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !owner.isEmpty, owner != "Window Server", owner != "Dock" else { continue }
            let title = (entry[kCGWindowName as String] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let line = title.isEmpty ? owner : "\(owner) — \(title)"
            if seen.insert(line).inserted {
                summaries.append(line)
                if summaries.count >= limit { break }
            }
        }
        return summaries
    }
}

// MARK: - Raycast-Style Floating Glass Autocomplete Strip (Non-Activating)

struct OrbitMacComposerAutocompleteStrip: View {
    let items: [OrbitComposerCompletionItem]
    let selectedIndex: Int
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSelect: (OrbitComposerCompletionItem) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    let isSelected = idx == selectedIndex
                    Button {
                        onSelect(item)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.iconName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isSelected ? palette.accentSky : palette.fgMuted)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title)
                                    .font(.system(size: 12, weight: .semibold, design: item.trigger == .slash ? .monospaced : .default))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                if !item.subtitle.isEmpty {
                                    Text(item.subtitle)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            if let badge = item.badge, !badge.isEmpty {
                                Text(badge)
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(palette.subtleFill, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? palette.accentSky.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(5)
        }
        .shadow(color: Color.black.opacity(0.32), radius: 16, y: 8)
    }
}
