import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Sheet-Anchored Non-Blocking File & Save Panels

enum OrbitSettingsFilePanel {
    @MainActor
    private static var anchorWindow: NSWindow? {
        if let key = NSApp?.keyWindow, key.isVisible {
            return key
        }
        if let main = NSApp?.mainWindow, main.isVisible {
            return main
        }
        return NSApp?.windows.first(where: \.isVisible)
    }

    @MainActor
    static func chooseOpenPath(
        canChooseDirectories: Bool,
        canChooseFiles: Bool,
        title: String? = nil
    ) async -> String? {
        let panel = NSOpenPanel()
        if let title { panel.title = title }
        panel.canChooseDirectories = canChooseDirectories
        panel.canChooseFiles = canChooseFiles
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        if let window = anchorWindow {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.url?.path : nil
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    @MainActor
    static func chooseSaveDestination(
        title: String,
        defaultFilename: String,
        allowedContentTypes: [UTType] = []
    ) async -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultFilename
        if !allowedContentTypes.isEmpty {
            panel.allowedContentTypes = allowedContentTypes
        }
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }

        if let window = anchorWindow {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.url : nil
        }
        return panel.runModal() == .OK ? panel.url : nil
    }
}

// MARK: - Pasteboard, Private 0o600 Atomic Export & URL Guard

enum OrbitSettingsPasteboard {
    private static let redactRelayPatterns: [(regex: NSRegularExpression, replacement: String)] = [
        (#"([?&])ft=[^&#]*"#, "$1ft=***"),
        (#"([?&])token=[^&#]*"#, "$1token=***"),
    ].compactMap { pattern, replacement in
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        return (regex, replacement)
    }

    @MainActor
    static func copy(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    @MainActor
    static func copySecret(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }

    static func redactRelayURL(_ raw: String) -> String {
        var result = raw
        for item in redactRelayPatterns {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = item.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: item.replacement
            )
        }
        return result
    }
}

enum OrbitSettingsSecureExport {
    /// Atomically writes sensitive export payloads off the main thread with strict `0o600` POSIX permissions
    /// from creation (never creating an intermediate world-readable `0o644` file).
    static func writePrivateFile(data: Data, to destinationURL: URL) async throws {
        try await Task.detached(priority: .utility) {
            guard destinationURL.isFileURL else {
                throw CocoaError(.fileWriteUnsupportedScheme)
            }
            let fm = FileManager.default
            let parentDir = destinationURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            let tempURL = parentDir.appendingPathComponent(
                ".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp"
            )
            var movedToDestination = false
            defer {
                if !movedToDestination {
                    try? fm.removeItem(at: tempURL)
                }
            }

            let created = fm.createFile(
                atPath: tempURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
            guard created else {
                throw NSError(
                    domain: NSCocoaErrorDomain,
                    code: NSFileWriteUnknownError,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Failed to create private export file at \(destinationURL.lastPathComponent)."
                    ]
                )
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)

            let destinationExists = fm.fileExists(atPath: destinationURL.path)
                || ((try? fm.attributesOfItem(atPath: destinationURL.path)) != nil)
            if destinationExists {
                do {
                    _ = try fm.replaceItemAt(
                        destinationURL,
                        withItemAt: tempURL,
                        backupItemName: nil,
                        options: [.usingNewMetadataOnly]
                    )
                } catch {
                    try fm.removeItem(at: destinationURL)
                    try fm.moveItem(at: tempURL, to: destinationURL)
                }
            } else {
                try fm.moveItem(at: tempURL, to: destinationURL)
            }
            movedToDestination = true
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destinationURL.path)
        }.value
    }
}

enum OrbitSettingsURLGuard {
    /// Strictly allows only `http`/`https` web URLs with a non-empty host and no embedded credentials,
    /// blocking `file://`, `javascript:`, and arbitrary custom OS URL schemes before `NSWorkspace.shared.open`.
    static func validatedWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              let url = components.url else {
            return nil
        }
        return url
    }
}
