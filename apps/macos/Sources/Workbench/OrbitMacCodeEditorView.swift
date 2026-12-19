import AppKit
import AVFoundation
import AVKit
import Foundation
import Observation
import PDFKit
import SwiftUI

// MARK: - Public Code Editor, LSP, FIM & Modality Data Models

public enum OrbitFileViewerModality: String, Equatable, Hashable, Sendable {
    case code
    case markdown
    case image
    case pdf
    case video
    case audio
    case ansiLog
    case binary
}

public enum OrbitLineEnding: String, Equatable, Hashable, Sendable {
    case lf = "LF"
    case crlf = "CRLF"
}

public enum OrbitGutterGitMarker: String, Equatable, Hashable, Sendable {
    case added
    case modified
    case deleted
}

public struct OrbitEditorDiagnostic: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let line: Int
    public let col: Int
    public let endLine: Int
    public let endCol: Int
    public let severity: String
    public let message: String
    public let source: String?
    public let code: String?

    public init(
        id: String = UUID().uuidString,
        line: Int,
        severity: String,
        message: String,
        col: Int = 1,
        endLine: Int? = nil,
        endCol: Int? = nil,
        source: String? = nil,
        code: String? = nil
    ) {
        self.id = id
        self.line = line
        self.col = max(1, col)
        self.endLine = max(line, endLine ?? line)
        self.endCol = max(1, endCol ?? (col + 1))
        self.severity = severity
        self.message = message
        self.source = source
        self.code = code
    }

    public var isError: Bool {
        severity.lowercased().contains("err")
    }

    public var isWarning: Bool {
        severity.lowercased().contains("warn")
    }

    /// Parses diagnostics from either Rust `Vec<LspDiagnostic>` (1-based `line`/`col`/`end_line`/`end_col`)
    /// or 0-based JSON-RPC `{"diagnostics":[{"line":4,"severity":"error","message":"..."}]}`.
    public static func parse(fromLspJson json: String) -> [OrbitEditorDiagnostic] {
        guard let data = json.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        let isTopLevelArray: Bool
        if let arr = raw as? [[String: Any]] {
            items = arr
            isTopLevelArray = true
        } else if let dict = raw as? [String: Any], let arr = dict["diagnostics"] as? [[String: Any]] {
            items = arr
            isTopLevelArray = false
        } else {
            return []
        }

        return items.enumerated().compactMap { idx, entry in
            let msg = (entry["message"] as? String) ?? ""
            guard !msg.isEmpty else { return nil }

            let hasRustOneBasedShape = isTopLevelArray && (entry["end_line"] != nil || entry["col"] != nil || entry["path"] != nil)
            let rangeDict = entry["range"] as? [String: Any]
            let startDict = rangeDict?["start"] as? [String: Any]
            let endDict = rangeDict?["end"] as? [String: Any]

            let line: Int
            let col: Int
            let endLine: Int
            let endCol: Int

            if hasRustOneBasedShape {
                line = max(1, (entry["line"] as? Int) ?? 1)
                col = max(1, (entry["col"] as? Int) ?? 1)
                endLine = max(line, (entry["end_line"] as? Int) ?? line)
                endCol = max(1, (entry["end_col"] as? Int) ?? (col + 1))
            } else if let startLine = startDict?["line"] as? Int {
                line = max(1, startLine + 1)
                col = max(1, ((startDict?["character"] as? Int) ?? 0) + 1)
                endLine = max(line, ((endDict?["line"] as? Int) ?? startLine) + 1)
                endCol = max(1, ((endDict?["character"] as? Int) ?? 0) + 1)
            } else {
                let rawLine = (entry["line"] as? Int) ?? 0
                line = max(1, rawLine + 1)
                col = max(1, ((entry["col"] as? Int) ?? (entry["character"] as? Int) ?? 0) + 1)
                endLine = line
                endCol = col + 1
            }

            let sev: String
            if let s = entry["severity"] as? String {
                sev = s.lowercased()
            } else if let num = entry["severity"] as? Int {
                switch num {
                case 1: sev = "error"
                case 2: sev = "warning"
                case 3: sev = "info"
                default: sev = "hint"
                }
            } else {
                sev = "warning"
            }

            let source = entry["source"] as? String
            let code: String? = (entry["code"] as? String) ?? (entry["code"] as? Int).map(String.init)
            return OrbitEditorDiagnostic(
                id: "diag-\(idx)-\(line)-\(col)",
                line: line,
                severity: sev,
                message: msg,
                col: col,
                endLine: endLine,
                endCol: endCol,
                source: source,
                code: code
            )
        }
    }
}

public struct OrbitFimTelemetry: Equatable, Sendable {
    public let completion: String
    public let latencyMs: Int?
    public let source: String?

    public init(completion: String, latencyMs: Int? = nil, source: String? = nil) {
        self.completion = completion
        self.latencyMs = latencyMs
        self.source = source
    }
}

public enum OrbitFimResponseParser {
    public static func extractCompletionText(fromJson json: String) -> String? {
        guard let data = json.data(using: .utf8) else { return nil }
        let obj: [String: Any]
        do {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            obj = parsed
        } catch {
            return nil
        }
        for key in ["completion", "insertText", "text", "suggestion", "replacement"] {
            if let s = obj[key] as? String, !s.isEmpty {
                return s
            }
        }
        return nil
    }

    /// Resolves either a JSON response payload or a raw completion string returned by the store bridge.
    public static func extractTelemetry(fromRaw raw: String) -> OrbitFimTelemetry? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) {
            do {
                if let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    guard let text = extractCompletionText(fromJson: trimmed), !text.isEmpty else {
                        return nil
                    }
                    let latency = (obj["latency_ms"] as? Int) ?? (obj["latencyMs"] as? Int)
                    let source = obj["source"] as? String
                    return OrbitFimTelemetry(completion: text, latencyMs: latency, source: source)
                }
            } catch {
                // Raw code completion that happens to start with '{' (e.g., block body)
            }
        }
        return OrbitFimTelemetry(completion: raw)
    }
}

public struct OrbitLspHoverResult: Equatable, Sendable {
    public let contents: String
    public let format: String

    public init(contents: String, format: String = "markdown") {
        self.contents = contents
        self.format = format
    }

    public static func parse(fromJson json: String) -> OrbitLspHoverResult? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else {
            return nil
        }
        do {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            if let text = obj["contents"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let fmt = (obj["format"] as? String) ?? "markdown"
                return OrbitLspHoverResult(contents: text, format: fmt)
            }
            if let nested = obj["contents"] as? [String: Any], let val = nested["value"] as? String,
               !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let fmt = (nested["kind"] as? String) ?? "markdown"
                return OrbitLspHoverResult(contents: val, format: fmt)
            }
            if let arr = obj["contents"] as? [Any] {
                let joined = arr.compactMap { item -> String? in
                    if let s = item as? String { return s }
                    if let d = item as? [String: Any], let v = d["value"] as? String { return v }
                    return nil
                }.joined(separator: "\n\n")
                if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return OrbitLspHoverResult(contents: joined, format: "markdown")
                }
            }
        } catch {
            return nil
        }
        return nil
    }
}

public struct OrbitLspLocationResult: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let line: Int
    public let col: Int
    public let endLine: Int
    public let preview: String?

    public init(
        id: String = UUID().uuidString,
        path: String,
        line: Int,
        col: Int = 1,
        endLine: Int? = nil,
        preview: String? = nil
    ) {
        self.id = id
        self.path = path
        self.line = max(1, line)
        self.col = max(1, col)
        self.endLine = max(max(1, line), endLine ?? line)
        self.preview = preview
    }

    public static func parseLocations(fromJson json: String) -> [OrbitLspLocationResult] {
        guard let data = json.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let dict = raw as? [String: Any] {
            if let arr = dict["locations"] as? [[String: Any]] {
                items = arr
            } else if let arr = dict["references"] as? [[String: Any]] {
                items = arr
            } else if dict["path"] != nil || dict["uri"] != nil {
                items = [dict]
            } else {
                items = []
            }
        } else {
            items = []
        }

        return items.enumerated().compactMap { idx, entry in
            let rawPath: String
            if let p = entry["path"] as? String, !p.isEmpty {
                rawPath = p
            } else if let uri = entry["uri"] as? String, !uri.isEmpty {
                rawPath = uri.hasPrefix("file://") ? (URL(string: uri)?.path ?? uri) : uri
            } else {
                return nil
            }
            let line: Int
            let col: Int
            let endLine: Int
            if let l = entry["line"] as? Int {
                line = max(1, l)
                col = max(1, (entry["col"] as? Int) ?? (entry["character"] as? Int) ?? 1)
                endLine = max(line, (entry["end_line"] as? Int) ?? (entry["endLine"] as? Int) ?? line)
            } else if let range = entry["range"] as? [String: Any],
                      let start = range["start"] as? [String: Any],
                      let zeroLine = start["line"] as? Int {
                line = max(1, zeroLine + 1)
                col = max(1, ((start["character"] as? Int) ?? 0) + 1)
                let end = range["end"] as? [String: Any]
                endLine = max(line, ((end?["line"] as? Int) ?? zeroLine) + 1)
            } else {
                line = 1
                col = 1
                endLine = 1
            }
            let preview = (entry["preview_line"] as? String)
                ?? (entry["preview"] as? String)
            return OrbitLspLocationResult(
                id: "loc-\(idx)-\(rawPath)-\(line)-\(col)",
                path: rawPath,
                line: line,
                col: col,
                endLine: endLine,
                preview: preview?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}

public struct OrbitLspCompletionResult: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let kind: String
    public let detail: String?
    public let documentation: String?
    public let insertText: String

    public init(
        id: String = UUID().uuidString,
        label: String,
        kind: String = "",
        detail: String? = nil,
        documentation: String? = nil,
        insertText: String? = nil
    ) {
        self.id = id
        self.label = label
        self.kind = kind
        self.detail = detail
        self.documentation = documentation
        self.insertText = (insertText?.isEmpty == false ? insertText : nil) ?? label
    }

    public var kindAbbreviation: String {
        let lower = kind.lowercased()
        if lower.contains("func") || lower.contains("method") { return "fn" }
        if lower.contains("struct") || lower.contains("class") { return "T" }
        if lower.contains("enum") { return "E" }
        if lower.contains("interface") || lower.contains("trait") || lower.contains("protocol") { return "P" }
        if lower.contains("field") || lower.contains("prop") { return "p" }
        if lower.contains("var") || lower.contains("const") { return "v" }
        if lower.contains("mod") || lower.contains("pack") { return "m" }
        if lower.contains("key") { return "kw" }
        if lower.contains("snip") { return "sn" }
        return "•"
    }

    public static func parse(fromJson json: String) -> [OrbitLspCompletionResult] {
        guard let data = json.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let dict = raw as? [String: Any], let arr = dict["items"] as? [[String: Any]] {
            items = arr
        } else {
            items = []
        }

        return items.prefix(60).enumerated().compactMap { idx, entry in
            guard let label = entry["label"] as? String, !label.isEmpty else { return nil }
            let kind = (entry["kind"] as? String) ?? ""
            let detail = entry["detail"] as? String
            let doc: String? = {
                if let s = entry["documentation"] as? String { return s }
                if let d = entry["documentation"] as? [String: Any] { return d["value"] as? String }
                return nil
            }()
            let insertText = (entry["insert_text"] as? String) ?? (entry["insertText"] as? String) ?? label
            return OrbitLspCompletionResult(
                id: "comp-\(idx)-\(label)",
                label: label,
                kind: kind,
                detail: detail,
                documentation: doc,
                insertText: insertText
            )
        }
    }
}

public struct OrbitLspTextEditItem: Equatable, Hashable, Sendable {
    public let line: Int
    public let col: Int
    public let endLine: Int
    public let endCol: Int
    public let newText: String

    public init(line: Int, col: Int, endLine: Int, endCol: Int, newText: String) {
        self.line = max(1, line)
        self.col = max(1, col)
        self.endLine = max(max(1, line), endLine)
        self.endCol = max(1, endCol)
        self.newText = newText
    }
}

public struct OrbitLspRenameResult: Equatable, Sendable {
    public let applied: Bool
    public let modifiedFiles: [String]
    public let totalEdits: Int
    public let localFileEdits: [OrbitLspTextEditItem]

    public static func parse(fromJson json: String, currentPath: String) -> OrbitLspRenameResult? {
        guard let data = json.data(using: .utf8) else { return nil }
        do {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let applied = (obj["applied"] as? Bool) ?? false
            let modified = (obj["modified_files"] as? [String]) ?? (obj["modifiedFiles"] as? [String]) ?? []
            let total = (obj["total_edits"] as? Int) ?? (obj["totalEdits"] as? Int) ?? modified.count
            var localEdits: [OrbitLspTextEditItem] = []
            if let fileEdits = obj["file_edits"] as? [[String: Any]] {
                for fe in fileEdits {
                    if let p = fe["path"] as? String, p == currentPath, let rawEdits = fe["edits"] as? [[String: Any]] {
                        localEdits = OrbitLspFormatResult.parseEditArray(rawEdits)
                    }
                }
            }
            return OrbitLspRenameResult(
                applied: applied,
                modifiedFiles: modified,
                totalEdits: total,
                localFileEdits: localEdits
            )
        } catch {
            return nil
        }
    }
}

public struct OrbitLspFormatResult: Equatable, Sendable {
    public let formattedText: String?
    public let edits: [OrbitLspTextEditItem]
    public let appliedOnDisk: Bool

    public static func parse(fromJson json: String, currentPath: String) -> OrbitLspFormatResult? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else {
            return nil
        }
        do {
            let raw = try JSONSerialization.jsonObject(with: data)
            if let str = raw as? String {
                return OrbitLspFormatResult(formattedText: str, edits: [], appliedOnDisk: false)
            }
            if let arr = raw as? [[String: Any]] {
                return OrbitLspFormatResult(formattedText: nil, edits: parseEditArray(arr), appliedOnDisk: false)
            }
            if let anyArr = raw as? [Any], anyArr.isEmpty {
                return OrbitLspFormatResult(formattedText: nil, edits: [], appliedOnDisk: false)
            }
            if let obj = raw as? [String: Any] {
                if let content = (obj["formatted"] as? String)
                    ?? (obj["content"] as? String)
                    ?? (obj["text"] as? String) {
                    return OrbitLspFormatResult(formattedText: content, edits: [], appliedOnDisk: false)
                }
                if let arr = obj["edits"] as? [[String: Any]] {
                    return OrbitLspFormatResult(formattedText: nil, edits: parseEditArray(arr), appliedOnDisk: false)
                }
                if let anyArr = obj["edits"] as? [Any], anyArr.isEmpty {
                    return OrbitLspFormatResult(formattedText: nil, edits: [], appliedOnDisk: false)
                }
                if let fileEdits = obj["file_edits"] as? [[String: Any]] {
                    for fe in fileEdits {
                        if let p = fe["path"] as? String, p == currentPath, let rawEdits = fe["edits"] as? [[String: Any]] {
                            return OrbitLspFormatResult(formattedText: nil, edits: parseEditArray(rawEdits), appliedOnDisk: false)
                        }
                    }
                    if fileEdits.isEmpty {
                        return OrbitLspFormatResult(formattedText: nil, edits: [], appliedOnDisk: false)
                    }
                }
                if let applied = obj["applied"] as? Bool, applied {
                    return OrbitLspFormatResult(formattedText: nil, edits: [], appliedOnDisk: true)
                }
            }
        } catch {
            return nil
        }
        return nil
    }

    static func parseEditArray(_ arr: [[String: Any]]) -> [OrbitLspTextEditItem] {
        arr.compactMap { entry in
            let newText = (entry["new_text"] as? String) ?? (entry["newText"] as? String)
            guard let newText else { return nil }
            if let line = entry["line"] as? Int {
                let col = (entry["col"] as? Int) ?? (entry["character"] as? Int) ?? 1
                let endLine = (entry["end_line"] as? Int) ?? (entry["endLine"] as? Int) ?? line
                let endCol = (entry["end_col"] as? Int) ?? (entry["endCol"] as? Int) ?? col
                return OrbitLspTextEditItem(line: line, col: col, endLine: endLine, endCol: endCol, newText: newText)
            }
            if let range = entry["range"] as? [String: Any],
               let start = range["start"] as? [String: Any],
               let end = range["end"] as? [String: Any],
               let sLine = start["line"] as? Int,
               let sChar = start["character"] as? Int,
               let eLine = end["line"] as? Int,
               let eChar = end["character"] as? Int {
                return OrbitLspTextEditItem(
                    line: sLine + 1,
                    col: sChar + 1,
                    endLine: eLine + 1,
                    endCol: eChar + 1,
                    newText: newText
                )
            }
            return nil
        }
    }

    /// Applies 1-based LSP text edits in reverse document order so offsets stay exact.
    public static func applyEdits(_ edits: [OrbitLspTextEditItem], to text: String) -> String {
        guard !edits.isEmpty else { return text }
        let sorted = edits.sorted { lhs, rhs in
            if lhs.line != rhs.line { return lhs.line > rhs.line }
            return lhs.col > rhs.col
        }
        let mutable = NSMutableString(string: text)
        for edit in sorted {
            let startOffset = OrbitCodeEditorLogic.utf16Offset(in: mutable, line: edit.line, column: edit.col)
            let endOffset = OrbitCodeEditorLogic.utf16Offset(in: mutable, line: edit.endLine, column: edit.endCol)
            let lo = min(startOffset, endOffset)
            let hi = max(startOffset, endOffset)
            let len = max(0, min(hi - lo, mutable.length - lo))
            mutable.replaceCharacters(in: NSRange(location: lo, length: len), with: edit.newText)
        }
        return mutable as String
    }
}

// MARK: - LSP Quick Fix Code Actions, Server Status & Document Symbol Outline Models

public struct OrbitLspCodeActionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let kind: String?
    public let isPreferred: Bool
    public let editJson: String?

    public var hasWorkspaceEdit: Bool {
        guard let editJson else { return false }
        return !editJson.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var kindLabel: String? {
        guard let kind, !kind.isEmpty else { return nil }
        let lower = kind.lowercased()
        if lower.contains("quickfix") { return "Quick Fix" }
        if lower.contains("refactor.extract") { return "Extract" }
        if lower.contains("refactor.inline") { return "Inline" }
        if lower.contains("refactor.rewrite") { return "Rewrite" }
        if lower.contains("refactor") { return "Refactor" }
        if lower.contains("source.organize") { return "Organize" }
        if lower.contains("source") { return "Source" }
        return kind
    }

    public init(
        id: String = UUID().uuidString,
        title: String,
        kind: String? = nil,
        isPreferred: Bool = false,
        editJson: String? = nil
    ) {
        self.id = id
        self.title = title
        self.kind = kind
        self.isPreferred = isPreferred
        self.editJson = editJson
    }

    /// Parses `Vec<LspCodeAction>` or `{"actions":[...]}` returned by `requestLspCodeActionsJson`.
    public static func parse(fromJson json: String) -> [OrbitLspCodeActionItem] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let obj = raw as? [String: Any], let arr = obj["actions"] as? [[String: Any]] {
            items = arr
        } else {
            return []
        }

        var parsed: [OrbitLspCodeActionItem] = items.enumerated().compactMap { idx, entry in
            guard let title = entry["title"] as? String, !title.isEmpty else { return nil }
            let kind = entry["kind"] as? String
            let isPreferred = (entry["is_preferred"] as? Bool) ?? (entry["isPreferred"] as? Bool) ?? false
            var editJson: String? = nil
            if let editObj = entry["edit"] as? [String: Any],
               let fileEdits = editObj["file_edits"] as? [[String: Any]],
               !fileEdits.isEmpty,
               let serialized = try? JSONSerialization.data(withJSONObject: editObj),
               let str = String(data: serialized, encoding: .utf8) {
                editJson = str
            }
            return OrbitLspCodeActionItem(
                id: "ca-\(idx)-\(title)",
                title: title,
                kind: kind,
                isPreferred: isPreferred,
                editJson: editJson
            )
        }
        parsed.sort { lhs, rhs in
            if lhs.isPreferred != rhs.isPreferred { return lhs.isPreferred }
            if lhs.hasWorkspaceEdit != rhs.hasWorkspaceEdit { return lhs.hasWorkspaceEdit }
            return false
        }
        return parsed
    }

    /// Encodes `[OrbitEditorDiagnostic]` into Rust `Vec<LspDiagnostic>` JSON for `requestLspCodeActionsJson`.
    public static func encodeDiagnosticsJson(_ diagnostics: [OrbitEditorDiagnostic], path: String) -> String {
        guard !diagnostics.isEmpty else { return "[]" }
        let wire: [[String: Any]] = diagnostics.map { diag in
            let normalizedSev: String = {
                let lower = diag.severity.lowercased()
                if lower.contains("err") { return "error" }
                if lower.contains("warn") { return "warning" }
                if lower.contains("info") { return "info" }
                return "hint"
            }()
            var dict: [String: Any] = [
                "path": path,
                "line": max(1, diag.line),
                "col": max(1, diag.col),
                "end_line": max(diag.line, diag.endLine),
                "end_col": max(1, diag.endCol),
                "severity": normalizedSev,
                "message": diag.message,
            ]
            if let source = diag.source, !source.isEmpty { dict["source"] = source }
            if let code = diag.code, !code.isEmpty { dict["code"] = code }
            return dict
        }
        guard let data = try? JSONSerialization.data(withJSONObject: wire),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }
}

public struct OrbitLspServerStatusItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let state: String
    public let diagnosticsCount: Int
    public let error: String?
    public let languageIds: [String]
    public let binaryPath: String?

    public var isReady: Bool { state.lowercased() == "ready" }
    public var isStarting: Bool { state.lowercased() == "starting" }
    public var isError: Bool { state.lowercased() == "error" }

    public var stateDisplayLabel: String {
        switch state.lowercased() {
        case "ready": return OrbitL10n.tr("Ready")
        case "starting": return OrbitL10n.tr("Starting")
        case "error": return OrbitL10n.tr("Error")
        case "unavailable": return OrbitL10n.tr("Unavailable")
        default: return OrbitL10n.tr("Stopped")
        }
    }

    public static func parse(fromJson json: String) -> [OrbitLspServerStatusItem] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let obj = raw as? [String: Any], let arr = obj["servers"] as? [[String: Any]] {
            items = arr
        } else {
            return []
        }

        return items.compactMap { entry in
            guard let id = entry["id"] as? String, !id.isEmpty else { return nil }
            let rawName = entry["name"] as? String
            let name = (rawName?.isEmpty == false ? rawName : nil) ?? id
            let state = (entry["state"] as? String) ?? "stopped"
            let diagCount = (entry["diagnostics_count"] as? Int) ?? (entry["diagnosticsCount"] as? Int) ?? 0
            let error = entry["error"] as? String
            let langIds = (entry["language_ids"] as? [String]) ?? (entry["languageIds"] as? [String]) ?? []
            let binary = (entry["binary_path"] as? String) ?? (entry["binaryPath"] as? String)
            return OrbitLspServerStatusItem(
                id: id,
                name: name,
                state: state,
                diagnosticsCount: diagCount,
                error: error,
                languageIds: langIds,
                binaryPath: binary
            )
        }
    }
}

public struct OrbitDocumentSymbolItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let kind: String
    public let containerName: String?
    public let line: Int
    public let col: Int
    public let endLine: Int

    public init(
        id: String = UUID().uuidString,
        name: String,
        kind: String,
        containerName: String? = nil,
        line: Int,
        col: Int = 1,
        endLine: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.containerName = containerName
        self.line = max(1, line)
        self.col = max(1, col)
        self.endLine = max(max(1, line), endLine ?? line)
    }

    public var kindAbbreviation: String {
        let lower = kind.lowercased()
        if lower.hasPrefix("h") && lower.count == 2 { return kind.uppercased() }
        if lower.contains("func") || lower.contains("method") { return "fn" }
        if lower.contains("struct") { return "S" }
        if lower.contains("class") || lower.contains("actor") { return "C" }
        if lower.contains("enum") { return "E" }
        if lower.contains("proto") || lower.contains("trait") || lower.contains("interface") { return "P" }
        if lower.contains("ext") || lower.contains("impl") { return "ex" }
        if lower.contains("mod") || lower.contains("namespace") { return "M" }
        if lower.contains("type") { return "T" }
        if lower.contains("const") || lower.contains("var") { return "v" }
        return "•"
    }
}

public enum OrbitCodeEditorSymbolOutlineLogic {
    /// Parses `Vec<LspSymbolInfo>` or `{"symbols":[...]}` returned by `queryLspDocumentSymbolsJson`.
    public static func parseLspSymbols(fromJson json: String, currentPath: String) -> [OrbitDocumentSymbolItem] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null", let data = trimmed.data(using: .utf8) else { return [] }
        let raw: Any
        do {
            raw = try JSONSerialization.jsonObject(with: data)
        } catch {
            return []
        }

        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let obj = raw as? [String: Any], let arr = obj["symbols"] as? [[String: Any]] {
            items = arr
        } else {
            return []
        }

        let normalizedCur = currentPath.replacingOccurrences(of: "\\", with: "/")
        var matched: [OrbitDocumentSymbolItem] = []
        var fallbackAll: [OrbitDocumentSymbolItem] = []

        for (idx, entry) in items.enumerated() {
            guard let name = entry["name"] as? String, !name.isEmpty else { continue }
            let kind = (entry["kind"] as? String) ?? "symbol"
            let container = (entry["container_name"] as? String) ?? (entry["containerName"] as? String)
            let line = max(1, (entry["line"] as? Int) ?? 1)
            let col = max(1, (entry["col"] as? Int) ?? 1)
            let endLine = max(line, (entry["end_line"] as? Int) ?? (entry["endLine"] as? Int) ?? line)
            let symPath = ((entry["path"] as? String) ?? "").replacingOccurrences(of: "\\", with: "/")
            let item = OrbitDocumentSymbolItem(
                id: "lsp-sym-\(idx)-\(line)-\(name)",
                name: name,
                kind: kind,
                containerName: container?.isEmpty == false ? container : nil,
                line: line,
                col: col,
                endLine: endLine
            )
            fallbackAll.append(item)
            if symPath.isEmpty || symPath == normalizedCur || symPath.hasSuffix("/" + normalizedCur) || normalizedCur.hasSuffix("/" + symPath) {
                matched.append(item)
            }
        }
        let result = matched.isEmpty ? fallbackAll : matched
        return result.sorted { lhs, rhs in
            if lhs.line != rhs.line { return lhs.line < rhs.line }
            return lhs.col < rhs.col
        }
    }

    private struct PatternRule: Sendable {
        let regex: NSRegularExpression
        let kind: String
        let nameGroup: Int
    }

    private static func compileRules(_ specs: [(pattern: String, kind: String, group: Int)]) -> [PatternRule] {
        specs.compactMap { spec in
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: []) else { return nil }
            return PatternRule(regex: regex, kind: spec.kind, nameGroup: spec.group)
        }
    }

    private static let swiftRules = compileRules([
        (#"^\s*(?:(?:public|private|fileprivate|internal|open|final|indirect|nonisolated|@MainActor)\s+)*(struct|class|enum|protocol|actor|extension)\s+([A-Za-z_][A-Za-z0-9_\.]*)"#, "type", 2),
        (#"^\s*(?:(?:public|private|fileprivate|internal|open|override|mutating|nonmutating|static|class|async|nonisolated|@discardableResult|@MainActor)\s+)*func\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*(?:(?:public|private|fileprivate|internal)\s+)*typealias\s+([A-Za-z_][A-Za-z0-9_]*)"#, "type", 1),
    ])

    private static let rustRules = compileRules([
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:unsafe\s+)?(?:const\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?struct\s+([A-Za-z_][A-Za-z0-9_]*)"#, "struct", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?enum\s+([A-Za-z_][A-Za-z0-9_]*)"#, "enum", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:unsafe\s+)?trait\s+([A-Za-z_][A-Za-z0-9_]*)"#, "trait", 1),
        (#"^\s*(?:unsafe\s+)?impl(?:<[^>]*>)?\s+([A-Za-z_][A-Za-z0-9_:<> ]*)"#, "impl", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)"#, "module", 1),
        (#"^\s*(?:pub(?:\([^)]*\))?\s+)?type\s+([A-Za-z_][A-Za-z0-9_]*)"#, "type", 1),
    ])

    private static let tsJsRules = compileRules([
        (#"^\s*(?:export\s+(?:default\s+)?)?(?:async\s+)?function\*?\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "function", 1),
        (#"^\s*(?:export\s+(?:default\s+)?)?(?:abstract\s+)?class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "class", 1),
        (#"^\s*(?:export\s+)?interface\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "interface", 1),
        (#"^\s*(?:export\s+)?type\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*(?:<|=)"#, "type", 1),
        (#"^\s*(?:export\s+)?(?:const\s+)?enum\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "enum", 1),
        (#"^\s*(?:export\s+)?(?:const|let)\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][A-Za-z0-9_$]*)\s*=>"#, "function", 1),
    ])

    private static let pythonRules = compileRules([
        (#"^\s*class\s+([A-Za-z_][A-Za-z0-9_]*)"#, "class", 1),
        (#"^\s*(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
    ])

    private static let goRules = compileRules([
        (#"^\s*func\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)"#, "function", 1),
        (#"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+(struct|interface)\b"#, "struct", 1),
        (#"^\s*type\s+([A-Za-z_][A-Za-z0-9_]*)\s+"#, "type", 1),
    ])

    private static let markdownHeadingRegex = try? NSRegularExpression(pattern: #"^(#{1,6})\s+(.+?)\s*#*$"#, options: [])

    /// Fast pure-Swift regex document symbol outline fallback covering Swift, Rust, TS/JS, Python, Go, and Markdown.
    public static func extractFallbackSymbols(
        from text: String,
        path: String,
        language: String
    ) -> [OrbitDocumentSymbolItem] {
        guard !text.isEmpty else { return [] }
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        // Markdown headings
        if ext == "md" || ext == "mdx" || ext == "markdown" || lang == "markdown" || lang == "md" {
            guard let regex = markdownHeadingRegex else { return [] }
            var out: [OrbitDocumentSymbolItem] = []
            var inCodeFence = false
            for (idx, line) in lines.enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    inCodeFence.toggle()
                    continue
                }
                guard !inCodeFence else { continue }
                let ns = line as NSString
                let range = NSRange(location: 0, length: ns.length)
                if let match = regex.firstMatch(in: line, options: [], range: range), match.numberOfRanges >= 3 {
                    let hashes = ns.substring(with: match.range(at: 1))
                    let headingText = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                    guard !headingText.isEmpty else { continue }
                    out.append(
                        OrbitDocumentSymbolItem(
                            id: "md-h-\(idx + 1)-\(headingText)",
                            name: headingText,
                            kind: "H\(hashes.count)",
                            containerName: nil,
                            line: idx + 1,
                            col: 1,
                            endLine: idx + 1
                        )
                    )
                }
            }
            return out
        }

        let rules: [PatternRule]
        if ext == "swift" || lang == "swift" {
            rules = swiftRules
        } else if ext == "rs" || lang == "rust" || lang == "rs" {
            rules = rustRules
        } else if ["ts", "tsx", "js", "jsx", "mjs", "cjs"].contains(ext)
            || ["typescript", "tsx", "javascript", "jsx", "ts", "js"].contains(lang) {
            rules = tsJsRules
        } else if ext == "py" || lang == "python" || lang == "py" {
            rules = pythonRules
        } else if ext == "go" || lang == "go" {
            rules = goRules
        } else {
            rules = swiftRules + rustRules + tsJsRules + pythonRules + goRules
        }

        var symbols: [OrbitDocumentSymbolItem] = []
        symbols.reserveCapacity(min(128, lines.count / 8))
        let maxLinesToScan = min(lines.count, 10_000)

        for idx in 0..<maxLinesToScan {
            let line = lines[idx]
            guard line.count <= 320 else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") {
                continue
            }
            let ns = line as NSString
            let fullRange = NSRange(location: 0, length: ns.length)

            for rule in rules {
                guard let match = rule.regex.firstMatch(in: line, options: [], range: fullRange),
                      rule.nameGroup < match.numberOfRanges else { continue }
                let nameRange = match.range(at: rule.nameGroup)
                guard nameRange.location != NSNotFound, nameRange.length > 0 else { continue }
                var name = ns.substring(with: nameRange).trimmingCharacters(in: .whitespaces)
                if rule.kind == "impl" {
                    if let braceIdx = name.firstIndex(of: "{") {
                        name = String(name[..<braceIdx]).trimmingCharacters(in: .whitespaces)
                    }
                    if let whereRange = name.range(of: " where ") {
                        name = String(name[..<whereRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    }
                }
                guard !name.isEmpty else { continue }

                var resolvedKind = rule.kind
                if ext == "swift" || lang == "swift", rule.nameGroup == 2, match.numberOfRanges > 1 {
                    let kwRange = match.range(at: 1)
                    if kwRange.location != NSNotFound {
                        resolvedKind = ns.substring(with: kwRange)
                    }
                } else if ext == "go" || lang == "go", match.numberOfRanges > 2 {
                    let kwRange = match.range(at: 2)
                    if kwRange.location != NSNotFound {
                        resolvedKind = ns.substring(with: kwRange)
                    }
                }

                symbols.append(
                    OrbitDocumentSymbolItem(
                        id: "fb-sym-\(idx + 1)-\(nameRange.location)-\(name)",
                        name: name,
                        kind: resolvedKind,
                        containerName: nil,
                        line: idx + 1,
                        col: nameRange.location + 1,
                        endLine: idx + 1
                    )
                )
                break
            }
        }
        return symbols
    }

    public static func filterSymbols(_ symbols: [OrbitDocumentSymbolItem], query: String) -> [OrbitDocumentSymbolItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return symbols }
        let lower = trimmed.lowercased()
        return symbols.compactMap { sym -> (OrbitDocumentSymbolItem, Int)? in
            if let match = OrbitFuzzyMatcher.fuzzyMatch(query: trimmed, target: sym.name) {
                return (sym, match.score + 20)
            }
            if let container = sym.containerName, container.lowercased().contains(lower) {
                return (sym, 10)
            }
            if sym.name.lowercased().contains(lower) {
                return (sym, 15)
            }
            return nil
        }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.line < rhs.0.line
        }
        .map(\.0)
    }
}

public struct OrbitPathBreadcrumbSegment: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { fullPath }
    public let name: String
    public let fullPath: String
    public let isDirectory: Bool

    public init(name: String, fullPath: String, isDirectory: Bool) {
        self.name = name
        self.fullPath = fullPath
        self.isDirectory = isDirectory
    }
}

// MARK: - Pure Code Editing Ergonomics Logic (Auto-Indent, Pairs, Line Comments, Move Lines)

public enum OrbitCodeEditorEditingLogic {
    public struct CommentSyntax: Equatable, Sendable {
        public let linePrefix: String?
        public let blockOpen: String?
        public let blockClose: String?

        public init(linePrefix: String? = nil, blockOpen: String? = nil, blockClose: String? = nil) {
            self.linePrefix = linePrefix
            self.blockOpen = blockOpen
            self.blockClose = blockClose
        }
    }

    public static func commentSyntax(forLanguage language: String, path: String) -> CommentSyntax {
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        let base = OrbitPathLogic.basename(path).lowercased()

        let slashLangs: Set<String> = [
            "swift", "rust", "rs", "typescript", "ts", "tsx", "javascript", "js", "jsx", "mjs", "cjs",
            "go", "c", "h", "cpp", "cc", "cxx", "hpp", "mm", "m", "java", "kotlin", "kt", "kts",
            "csharp", "cs", "zig", "proto", "scala", "dart", "php", "jsonc", "scss", "less",
        ]
        if slashLangs.contains(lang) || slashLangs.contains(ext) {
            return CommentSyntax(linePrefix: "//")
        }

        let hashLangs: Set<String> = [
            "python", "py", "shell", "sh", "bash", "zsh", "fish", "ruby", "rb", "yaml", "yml",
            "toml", "dockerfile", "makefile", "justfile", "perl", "pl", "r", "terraform", "tf",
            "hcl", "conf", "ini", "nix", "graphql", "gql", "prisma", "env",
        ]
        if hashLangs.contains(lang) || hashLangs.contains(ext)
            || base == "dockerfile" || base == "makefile" || base == "justfile" || base.hasPrefix(".env") {
            return CommentSyntax(linePrefix: "#")
        }

        let dashLangs: Set<String> = ["sql", "lua", "haskell", "hs", "elm", "ada"]
        if dashLangs.contains(lang) || dashLangs.contains(ext) {
            return CommentSyntax(linePrefix: "--")
        }

        let htmlLangs: Set<String> = ["html", "htm", "xml", "svg", "markdown", "md", "mdx", "vue", "svelte"]
        if htmlLangs.contains(lang) || htmlLangs.contains(ext) {
            return CommentSyntax(blockOpen: "<!--", blockClose: "-->")
        }

        let cssLangs: Set<String> = ["css"]
        if cssLangs.contains(lang) || cssLangs.contains(ext) {
            return CommentSyntax(blockOpen: "/*", blockClose: "*/")
        }

        return CommentSyntax(linePrefix: "//")
    }

    /// Computes auto-indent text to insert when pressing Return at `utf16Offset`.
    public static func autoIndentInsertion(
        in text: NSString,
        at utf16Offset: Int,
        indentUnit: String = "    "
    ) -> (insertText: String, cursorAdvance: Int) {
        let len = text.length
        let pos = min(max(0, utf16Offset), len)

        // Find start of current line
        var lineStart = pos
        while lineStart > 0 && text.character(at: lineStart - 1) != 0x0A {
            lineStart -= 1
        }

        // Capture leading horizontal whitespace
        var wsEnd = lineStart
        var usesTabs = false
        while wsEnd < pos {
            let ch = text.character(at: wsEnd)
            if ch == 0x20 { // space
                wsEnd += 1
            } else if ch == 0x09 { // tab
                usesTabs = true
                wsEnd += 1
            } else {
                break
            }
        }
        let baseIndent = text.substring(with: NSRange(location: lineStart, length: wsEnd - lineStart))
        let unit = usesTabs ? "\t" : indentUnit

        // Check last non-whitespace character before caret on this line
        var prevNonWsIdx = pos - 1
        while prevNonWsIdx >= lineStart {
            let ch = text.character(at: prevNonWsIdx)
            if ch != 0x20 && ch != 0x09 && ch != 0x0D { break }
            prevNonWsIdx -= 1
        }
        let prevChar: unichar? = (prevNonWsIdx >= lineStart) ? text.character(at: prevNonWsIdx) : nil
        let nextChar: unichar? = (pos < len) ? text.character(at: pos) : nil

        let increasesIndent = prevChar == 0x7B /* { */
            || prevChar == 0x3A /* : */
            || prevChar == 0x5B /* [ */
            || prevChar == 0x28 /* ( */

        let betweenMatchingBraces = (prevChar == 0x7B && nextChar == 0x7D)
            || (prevChar == 0x5B && nextChar == 0x5D)
            || (prevChar == 0x28 && nextChar == 0x29)

        if betweenMatchingBraces {
            let inner = "\n\(baseIndent)\(unit)"
            let full = "\(inner)\n\(baseIndent)"
            return (insertText: full, cursorAdvance: (inner as NSString).length)
        }

        let nextIndent = increasesIndent ? (baseIndent + unit) : baseIndent
        let insertion = "\n\(nextIndent)"
        return (insertText: insertion, cursorAdvance: (insertion as NSString).length)
    }

    public static func closingPair(for opening: String) -> String? {
        switch opening {
        case "(": return ")"
        case "[": return "]"
        case "{": return "}"
        case "\"": return "\""
        case "'": return "'"
        case "`": return "`"
        default: return nil
        }
    }

    private static let closingDelimiters: Set<String> = [")", "]", "}", "\"", "'", "`"]

    public static func shouldSkipClosingDelimiter(_ typed: String, in text: NSString, at utf16Offset: Int) -> Bool {
        guard closingDelimiters.contains(typed), utf16Offset >= 0, utf16Offset < text.length else {
            return false
        }
        guard let expectedUnit = typed.utf16.first else { return false }
        return text.character(at: utf16Offset) == expectedUnit
    }

    public static func shouldAutoClose(opening: String, in text: NSString, selectedRange: NSRange) -> Bool {
        guard closingPair(for: opening) != nil else { return false }
        if selectedRange.length > 0 {
            return true
        }
        let pos = min(max(0, selectedRange.location), text.length)
        let isQuote = (opening == "\"" || opening == "'" || opening == "`")
        let isWordUnit: (unichar) -> Bool = { u in
            (u >= 0x30 && u <= 0x39)
                || (u >= 0x41 && u <= 0x5A)
                || (u >= 0x61 && u <= 0x7A)
                || u == 0x5F
        }

        if isQuote && pos > 0 {
            let prev = text.character(at: pos - 1)
            if isWordUnit(prev) || prev == 0x5C /* \ */ {
                return false
            }
        }
        if pos < text.length {
            let next = text.character(at: pos)
            if isWordUnit(next) {
                return false
            }
            if isQuote && (next == 0x22 || next == 0x27 || next == 0x60) {
                return false
            }
        }
        return true
    }

    public static func isEmptyAutoClosePair(in text: NSString, at utf16Offset: Int) -> Bool {
        guard utf16Offset > 0, utf16Offset < text.length else { return false }
        let left = text.substring(with: NSRange(location: utf16Offset - 1, length: 1))
        let right = text.substring(with: NSRange(location: utf16Offset, length: 1))
        return closingPair(for: left) == right
    }

    /// Language-aware `⌘/` line comment toggle preserving selection range.
    public static func toggleLineComment(
        in text: String,
        selectedRange: NSRange,
        language: String,
        path: String
    ) -> (text: String, selectedRange: NSRange)? {
        let syntax = commentSyntax(forLanguage: language, path: path)
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectedRange.location), totalLen)
        let clampedEnd = min(max(clampedStart, clampedStart + selectedRange.length), totalLen)

        let lineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
        let startLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedStart, lineStarts: lineStarts) - 1
        var endLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedEnd, lineStarts: lineStarts) - 1
        // If selection ends cleanly at col 1 of a subsequent line, don't comment that trailing line.
        if selectedRange.length > 0 && endLineIdx > startLineIdx && clampedEnd == lineStarts[endLineIdx] {
            endLineIdx -= 1
        }
        guard startLineIdx >= 0, endLineIdx >= startLineIdx, endLineIdx < lineStarts.count else { return nil }

        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.isEmpty { lines = [""] }
        let safeEnd = min(endLineIdx, lines.count - 1)
        let safeStart = min(startLineIdx, safeEnd)

        let targetIndices = safeStart...safeEnd
        var firstLineDelta = 0
        var totalDelta = 0

        if let prefix = syntax.linePrefix {
            let nonEmptyIndices = targetIndices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
            let indicesToCheck = nonEmptyIndices.isEmpty ? Array(targetIndices) : nonEmptyIndices
            let allCommented = indicesToCheck.allSatisfy { idx in
                lines[idx].trimmingCharacters(in: .whitespaces).hasPrefix(prefix)
            }

            if allCommented {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
                    let afterWs = line.dropFirst(leadingSpaces.count)
                    guard afterWs.hasPrefix(prefix) else { continue }
                    var remainder = afterWs.dropFirst(prefix.count)
                    let removedSpace = remainder.hasPrefix(" ")
                    if removedSpace {
                        remainder = remainder.dropFirst()
                    }
                    let delta = -(prefix.utf16.count + (removedSpace ? 1 : 0))
                    lines[idx] = String(leadingSpaces) + String(remainder)
                    if idx == safeStart { firstLineDelta = delta }
                    totalDelta += delta
                }
            } else {
                let minIndent = nonEmptyIndices.map { idx in
                    lines[idx].prefix(while: { $0 == " " || $0 == "\t" }).count
                }.min() ?? 0
                let insertToken = "\(prefix) "
                let insertUtf16Len = insertToken.utf16.count
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let splitCount = min(minIndent, line.count)
                    let splitIdx = line.index(line.startIndex, offsetBy: splitCount)
                    lines[idx] = String(line[..<splitIdx]) + insertToken + String(line[splitIdx...])
                    if idx == safeStart { firstLineDelta = insertUtf16Len }
                    totalDelta += insertUtf16Len
                }
            }
        } else if let open = syntax.blockOpen, let close = syntax.blockClose {
            let nonEmptyIndices = targetIndices.filter { !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty }
            let indicesToCheck = nonEmptyIndices.isEmpty ? Array(targetIndices) : nonEmptyIndices
            let allCommented = indicesToCheck.allSatisfy { idx in
                let trimmed = lines[idx].trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix(open) && trimmed.hasSuffix(close) && trimmed.count >= open.count + close.count
            }

            if allCommented {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingWs = line.prefix(while: { $0 == " " || $0 == "\t" })
                    var body = String(line.dropFirst(leadingWs.count))
                    while body.hasSuffix(" ") || body.hasSuffix("\t") { body.removeLast() }
                    guard body.hasPrefix(open), body.hasSuffix(close) else { continue }
                    body.removeFirst(open.count)
                    body.removeLast(close.count)
                    if body.hasPrefix(" ") { body.removeFirst() }
                    if body.hasSuffix(" ") { body.removeLast() }
                    let replacement = String(leadingWs) + body
                    let delta = replacement.utf16.count - line.utf16.count
                    lines[idx] = replacement
                    if idx == safeStart { firstLineDelta = delta }
                    totalDelta += delta
                }
            } else {
                for idx in indicesToCheck {
                    let line = lines[idx]
                    let leadingWs = line.prefix(while: { $0 == " " || $0 == "\t" })
                    let body = line.dropFirst(leadingWs.count)
                    let replacement = "\(leadingWs)\(open) \(body) \(close)"
                    let delta = replacement.utf16.count - line.utf16.count
                    lines[idx] = replacement
                    if idx == safeStart { firstLineDelta = (open.utf16.count + 1) }
                    totalDelta += delta
                }
            }
        } else {
            return nil
        }

        let updated = lines.joined(separator: "\n")
        let updatedLen = (updated as NSString).length
        let nextStart: Int
        let nextLength: Int
        if selectedRange.length == 0 {
            nextStart = min(max(0, clampedStart + firstLineDelta), updatedLen)
            nextLength = 0
        } else {
            nextStart = min(max(0, clampedStart + firstLineDelta), updatedLen)
            let rawEnd = clampedEnd + totalDelta
            nextLength = min(max(0, rawEnd - nextStart), max(0, updatedLen - nextStart))
        }
        return (text: updated, selectedRange: NSRange(location: nextStart, length: nextLength))
    }

    /// Moves the current line (or selected lines) up (`direction < 0`) or down (`direction > 0`).
    public static func moveLines(
        in text: String,
        selectedRange: NSRange,
        direction: Int
    ) -> (text: String, selectedRange: NSRange)? {
        guard direction != 0 else { return nil }
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectedRange.location), totalLen)
        let clampedEnd = min(max(clampedStart, clampedStart + selectedRange.length), totalLen)

        let lineStarts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
        let startLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedStart, lineStarts: lineStarts) - 1
        var endLineIdx = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: clampedEnd, lineStarts: lineStarts) - 1
        if selectedRange.length > 0 && endLineIdx > startLineIdx && clampedEnd == lineStarts[endLineIdx] {
            endLineIdx -= 1
        }

        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > 1, startLineIdx >= 0, endLineIdx < lines.count else { return nil }

        let shift: Int
        if direction < 0 {
            guard startLineIdx > 0 else { return nil }
            let displaced = lines.remove(at: startLineIdx - 1)
            lines.insert(displaced, at: endLineIdx)
            shift = -((displaced as NSString).length + 1)
        } else {
            guard endLineIdx < lines.count - 1 else { return nil }
            let displaced = lines.remove(at: endLineIdx + 1)
            lines.insert(displaced, at: startLineIdx)
            shift = (displaced as NSString).length + 1
        }

        let updated = lines.joined(separator: "\n")
        let updatedLen = (updated as NSString).length
        let nextStart = min(max(0, clampedStart + shift), updatedLen)
        let nextLen = min(max(0, selectedRange.length), max(0, updatedLen - nextStart))
        return (text: updated, selectedRange: NSRange(location: nextStart, length: nextLen))
    }
}

public enum OrbitFimTriggerMode: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case off
    case subtle
    case eager

    public var label: String {
        switch self {
        case .off: return OrbitL10n.tr("Off")
        case .subtle: return OrbitL10n.tr("Subtle")
        case .eager: return OrbitL10n.tr("Eager")
        }
    }

    public var defaultDebounceMs: Int {
        switch self {
        case .off: return 0
        case .subtle: return 350
        case .eager: return 220
        }
    }
}

public struct OrbitFimSettingsModel: Equatable, Sendable {
    public var mode: OrbitFimTriggerMode
    public var endpointUrl: String
    public var model: String
    public var apiKeyEnv: String
    public var maxTokens: Int
    public var timeoutMs: Int
    public var allowFastCliFallback: Bool
    public var debounceMs: Int

    public init(
        mode: OrbitFimTriggerMode = .off,
        endpointUrl: String = "",
        model: String = "",
        apiKeyEnv: String = "",
        maxTokens: Int = 128,
        timeoutMs: Int = 1800,
        allowFastCliFallback: Bool = false,
        debounceMs: Int = 350
    ) {
        self.mode = mode
        self.endpointUrl = endpointUrl
        self.model = model
        self.apiKeyEnv = apiKeyEnv
        self.maxTokens = maxTokens
        self.timeoutMs = timeoutMs
        self.allowFastCliFallback = allowFastCliFallback
        self.debounceMs = debounceMs
    }

    public var isEnabled: Bool {
        mode != .off
    }

    public var effectiveDebounceMs: Int {
        if debounceMs > 0 { return min(max(120, debounceMs), 2000) }
        return mode.defaultDebounceMs
    }

    public static func parse(fromJson json: String, localDebounceMs: Int = 350) -> OrbitFimSettingsModel {
        guard let data = json.data(using: .utf8) else {
            return OrbitFimSettingsModel(debounceMs: localDebounceMs)
        }
        do {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return OrbitFimSettingsModel(debounceMs: localDebounceMs)
            }
            let modeRaw = (obj["mode"] as? String)?.lowercased() ?? "off"
            let mode = OrbitFimTriggerMode(rawValue: modeRaw) ?? .off
            let endpoint = (obj["endpoint_url"] as? String) ?? ""
            let model = (obj["model"] as? String) ?? ""
            let apiKeyEnv = (obj["api_key_env"] as? String) ?? ""
            let maxTokens = (obj["max_tokens"] as? Int) ?? 128
            let timeoutMs = (obj["timeout_ms"] as? Int) ?? 1800
            let fallback = (obj["allow_fast_cli_fallback"] as? Bool) ?? false
            let debounce = (obj["debounce_ms"] as? Int) ?? localDebounceMs
            return OrbitFimSettingsModel(
                mode: mode,
                endpointUrl: endpoint,
                model: model,
                apiKeyEnv: apiKeyEnv,
                maxTokens: max(16, min(1024, maxTokens)),
                timeoutMs: max(300, min(15_000, timeoutMs)),
                allowFastCliFallback: fallback,
                debounceMs: max(120, min(2000, debounce))
            )
        } catch {
            return OrbitFimSettingsModel(debounceMs: localDebounceMs)
        }
    }

    public func toWireJson() -> String? {
        let trimmedEndpoint = endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKeyEnv = apiKeyEnv.trimmingCharacters(in: .whitespacesAndNewlines)
        var payload: [String: Any] = [
            "mode": mode.rawValue,
            "max_tokens": max(16, min(1024, maxTokens)),
            "timeout_ms": max(300, min(15_000, timeoutMs)),
            "allow_fast_cli_fallback": allowFastCliFallback,
        ]
        payload["endpoint_url"] = trimmedEndpoint.isEmpty ? NSNull() : trimmedEndpoint
        payload["model"] = trimmedModel.isEmpty ? NSNull() : trimmedModel
        payload["api_key_env"] = trimmedKeyEnv.isEmpty ? NSNull() : trimmedKeyEnv
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

// MARK: - Pure Code Editor Logic (O(log N) UTF-16 Math, Incremental Offsets, Viewport Windowing, Modality)

public enum OrbitCodeEditorLogic {
    public static let largeFileLineThreshold = 600
    public static let highlightViewportOverscanLines = 120

    /// O(log N) UTF-16 line/column calculator over precomputed `lineStarts` (index 0 = line 1).
    public static func lineAndColumn(
        utf16Offset: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), max(0, textLength))
        guard !lineStarts.isEmpty else {
            return (line: 1, column: clamped + 1)
        }
        let line = oneBasedLine(forUtf16Offset: clamped, lineStarts: lineStarts)
        let start = lineStarts[min(max(0, line - 1), lineStarts.count - 1)]
        return (line: line, column: max(1, (clamped - start) + 1))
    }

    /// Zero-allocation UTF-16 line/column calculator when `lineStarts` is not cached.
    public static func lineAndColumn(in text: NSString, utf16Offset: Int) -> (line: Int, column: Int) {
        let clamped = min(max(0, utf16Offset), text.length)
        var line = 1
        var lastNewlineEnd = 0
        var i = 0
        while i < clamped {
            if text.character(at: i) == 0x0A { // '\n'
                line += 1
                lastNewlineEnd = i + 1
            }
            i += 1
        }
        return (line: line, column: (clamped - lastNewlineEnd) + 1)
    }

    /// O(1) UTF-16 offset lookup for 1-based `(line, column)` using precomputed `lineStarts`.
    public static func utf16Offset(
        line: Int,
        column: Int,
        lineStarts: [Int],
        textLength: Int
    ) -> Int {
        guard !lineStarts.isEmpty else { return min(max(0, column - 1), max(0, textLength)) }
        let idx = min(max(0, line - 1), lineStarts.count - 1)
        let lineStart = lineStarts[idx]
        let lineEnd: Int = (idx + 1 < lineStarts.count)
            ? max(lineStart, lineStarts[idx + 1] - 1)
            : max(lineStart, textLength)
        let target = lineStart + max(0, column - 1)
        return min(max(lineStart, target), min(lineEnd, max(0, textLength)))
    }

    /// Computes UTF-16 offset for 1-based `(line, column)`, safely clamped within `text.length`.
    public static func utf16Offset(in text: NSString, line: Int, column: Int) -> Int {
        let targetLine = max(1, line)
        let targetCol = max(1, column)
        let length = text.length
        var curLine = 1
        var i = 0
        while i < length && curLine < targetLine {
            if text.character(at: i) == 0x0A {
                curLine += 1
            }
            i += 1
        }
        var col = 1
        while i < length && col < targetCol && text.character(at: i) != 0x0A {
            i += 1
            col += 1
        }
        return min(max(0, i), length)
    }

    /// Returns the UTF-16 range covering 1-based `startLine...endLine` (including characters on `endLine`).
    public static func utf16LineRange(in text: NSString, startLine: Int, endLine: Int) -> NSRange {
        let loLine = max(1, min(startLine, endLine))
        let hiLine = max(loLine, endLine)
        let startOffset = utf16Offset(in: text, line: loLine, column: 1)
        let length = text.length
        var curLine = loLine
        var i = startOffset
        while i < length {
            if text.character(at: i) == 0x0A {
                if curLine >= hiLine {
                    break
                }
                curLine += 1
            }
            i += 1
        }
        return NSRange(location: startOffset, length: max(0, i - startOffset))
    }

    /// Precomputes UTF-16 starting offsets for every 1-based line (index 0 = line 1) for O(log N) lookup.
    public static func computeLineStartOffsets(in text: NSString) -> [Int] {
        var starts: [Int] = [0]
        let length = text.length
        starts.reserveCapacity(max(16, length / 32))
        var i = 0
        while i < length {
            if text.character(at: i) == 0x0A {
                starts.append(i + 1)
            }
            i += 1
        }
        return starts
    }

    /// Incrementally updates `lineStarts` after replacing `editedRange` with `replacement`,
    /// avoiding a full document rescan on keystrokes.
    public static func updateLineStartOffsets(
        _ lineStarts: [Int],
        editedRange: NSRange,
        replacement: NSString,
        newTextLength: Int
    ) -> [Int] {
        guard !lineStarts.isEmpty else { return [0] }
        let editStart = max(0, editedRange.location)
        let editEnd = editStart + max(0, editedRange.length)
        let repLen = replacement.length
        let delta = repLen - max(0, editedRange.length)

        // First line index strictly AFTER `editStart` (line 0 always starts at 0).
        let firstAffectedLineIdx = oneBasedLine(forUtf16Offset: editStart, lineStarts: lineStarts)
        // Last line index whose start offset was inside `(editStart, editEnd]` (removed newlines).
        let firstTrailingLineIdx = oneBasedLine(forUtf16Offset: editEnd, lineStarts: lineStarts)

        // Scan only the replacement string for inserted newlines.
        var insertedStarts: [Int] = []
        var i = 0
        while i < repLen {
            if replacement.character(at: i) == 0x0A {
                insertedStarts.append(editStart + i + 1)
            }
            i += 1
        }

        // Fast path: single-line edit with no inserted or removed newlines.
        if insertedStarts.isEmpty && firstAffectedLineIdx == firstTrailingLineIdx {
            if delta == 0 { return lineStarts }
            var updated = lineStarts
            if firstAffectedLineIdx < updated.count {
                for idx in firstAffectedLineIdx..<updated.count {
                    updated[idx] = min(max(0, updated[idx] + delta), newTextLength)
                }
            }
            return updated
        }

        var updated: [Int] = []
        let trailingCount = max(0, lineStarts.count - firstTrailingLineIdx)
        updated.reserveCapacity(firstAffectedLineIdx + insertedStarts.count + trailingCount)
        if firstAffectedLineIdx > 0 {
            updated.append(contentsOf: lineStarts[0..<min(firstAffectedLineIdx, lineStarts.count)])
        } else {
            updated.append(0)
        }
        updated.append(contentsOf: insertedStarts)
        if firstTrailingLineIdx < lineStarts.count {
            for idx in firstTrailingLineIdx..<lineStarts.count {
                updated.append(min(max(0, lineStarts[idx] + delta), newTextLength))
            }
        }
        return updated
    }

    /// Computes the viewport-windowed syntax highlight line range (`visibleLines ± overscan`) clamped to `1...totalLineCount`.
    public static func highlightLineWindow(
        visibleLines: ClosedRange<Int>,
        totalLineCount: Int,
        overscan: Int = highlightViewportOverscanLines
    ) -> ClosedRange<Int> {
        let clampedTotal = max(1, totalLineCount)
        let lo = max(1, visibleLines.lowerBound - max(0, overscan))
        let hi = min(clampedTotal, max(lo, visibleLines.upperBound + max(0, overscan)))
        return lo...hi
    }

    /// Builds clickable path breadcrumb segments (`parent folders` + `filename`).
    public static func breadcrumbSegments(for path: String) -> [OrbitPathBreadcrumbSegment] {
        var clean = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while clean.hasPrefix("/") { clean.removeFirst() }
        while clean.hasSuffix("/") { clean.removeLast() }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else { return [] }
        var out: [OrbitPathBreadcrumbSegment] = []
        out.reserveCapacity(parts.count)
        var acc = ""
        for (idx, part) in parts.enumerated() {
            acc = acc.isEmpty ? part : "\(acc)/\(part)"
            out.append(
                OrbitPathBreadcrumbSegment(
                    name: part,
                    fullPath: acc,
                    isDirectory: idx < parts.count - 1
                )
            )
        }
        return out
    }

    /// Parses Go-to-Line input such as `"42"`, `"42:10"`, `":42"`, `"L42:5"`, or `"42,10"`.
    public static func parseGoToLineSpec(_ raw: String, maxLine: Int) -> (line: Int, column: Int)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix(":") || s.hasPrefix("L") || s.hasPrefix("l") {
            s.removeFirst()
        }
        let separators = CharacterSet(charactersIn: ":,")
        let parts = s.components(separatedBy: separators).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let firstStr = parts.first, let rawLine = Int(firstStr), rawLine >= 1 else {
            return nil
        }
        let clampedLine = min(max(1, rawLine), max(1, maxLine))
        let col: Int
        if parts.count >= 2, let parsedCol = Int(parts[1]), parsedCol >= 1 {
            col = parsedCol
        } else {
            col = 1
        }
        return (line: clampedLine, column: col)
    }

    /// Case-insensitive substring match count for Markdown Preview Find bar telemetry.
    public static func countOccurrences(of query: String, in text: String) -> Int {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !text.isEmpty else { return 0 }
        let haystack = text.lowercased()
        let lowerNeedle = needle.lowercased()
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: lowerNeedle, options: [], range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }

    /// Formats a selection-aware context quote for `/btw` Side Question without auto-sending a prompt.
    public static func sideQuestionContextSnippet(
        path: String,
        text: String,
        selectionStart: Int,
        selectionLength: Int,
        lineStarts: [Int]
    ) -> String {
        let ns = text as NSString
        let totalLen = ns.length
        let clampedStart = min(max(0, selectionStart), totalLen)
        let clampedLen = min(max(0, selectionLength), max(0, totalLen - clampedStart))
        let lang = OrbitFimProtocol.inferLanguage(forPath: path)

        if clampedLen > 0 {
            let selectedRaw = ns.substring(with: NSRange(location: clampedStart, length: clampedLen))
            let trimmedSel = selectedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedSel.isEmpty {
                let startLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
                let endOffset = max(clampedStart, clampedStart + clampedLen - 1)
                let endLoc = lineAndColumn(utf16Offset: endOffset, lineStarts: lineStarts, textLength: totalLen)
                let lineLabel = startLoc.line == endLoc.line
                    ? "L\(startLoc.line)"
                    : "L\(startLoc.line)-L\(endLoc.line)"
                let capped = selectedRaw.count > 4_000
                    ? String(selectedRaw.prefix(4_000)) + "\n…"
                    : selectedRaw
                return """
                `\(path):\(lineLabel)`
                ```\(lang)
                \(capped)
                ```
                """
            }
        }

        let totalLines = max(1, lineStarts.count)
        let cursorLoc = lineAndColumn(utf16Offset: clampedStart, lineStarts: lineStarts, textLength: totalLen)
        return "`\(path)` (line \(cursorLoc.line) of \(totalLines))"
    }

    /// Binary search converting a UTF-16 offset to a 1-based line number using precomputed `lineStarts`.
    public static func oneBasedLine(forUtf16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var lo = 0
        var hi = lineStarts.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if lineStarts[mid] <= offset {
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(1, hi + 1)
    }

    public static func detectLineEnding(in rawText: String, serverHint: String?) -> OrbitLineEnding {
        if let hint = serverHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if hint == "crlf" || hint == "\r\n" { return .crlf }
            if hint == "lf" || hint == "\n" { return .lf }
        }
        return rawText.contains("\r\n") ? .crlf : .lf
    }

    public static func normalizeToLF(_ rawText: String) -> String {
        guard rawText.contains("\r") else { return rawText }
        return rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    public static func applyLineEnding(_ lfText: String, lineEnding: OrbitLineEnding) -> String {
        switch lineEnding {
        case .lf:
            return lfText
        case .crlf:
            return normalizeToLF(lfText).replacingOccurrences(of: "\n", with: "\r\n")
        }
    }

    /// Extracts the next word/token chunk from inline ghost text for `⌘→` word-by-word FIM acceptance.
    public static func nextWordPrefix(of ghostText: String) -> String {
        guard !ghostText.isEmpty else { return "" }
        if ghostText.hasPrefix("\n") { return "\n" }
        var idx = ghostText.startIndex
        // Consume leading spaces/tabs before the word so `⌘→` feels natural.
        while idx < ghostText.endIndex && (ghostText[idx] == " " || ghostText[idx] == "\t") {
            idx = ghostText.index(after: idx)
        }
        if idx < ghostText.endIndex {
            let first = ghostText[idx]
            if first == "\n" {
                return String(ghostText[..<idx])
            }
            let isWordChar: (Character) -> Bool = { ch in
                ch.isLetter || ch.isNumber || ch == "_"
            }
            if isWordChar(first) {
                while idx < ghostText.endIndex && isWordChar(ghostText[idx]) {
                    idx = ghostText.index(after: idx)
                }
            } else {
                // Punctuation / operator token: consume one character (or repeated punctuation).
                idx = ghostText.index(after: idx)
            }
        }
        return String(ghostText[..<idx])
    }

    /// Strips a single outer markdown code fence from Inline AI Edit responses while keeping raw code intact.
    public static func unwrapInlineAiCodeResponse(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return raw }
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        guard lines.count >= 2, lines.last?.trimmingCharacters(in: .whitespaces) == "```" else {
            return raw
        }
        return lines.dropFirst().dropLast().joined(separator: "\n")
    }

    /// Extracts the identifier token under/before `utf16Offset` for LSP Rename prefill or completion replacement.
    public static func identifierRange(in text: NSString, around utf16Offset: Int) -> NSRange {
        let len = text.length
        guard len > 0 else { return NSRange(location: 0, length: 0) }
        let pos = min(max(0, utf16Offset), len)

        func isIdent(_ unit: unichar) -> Bool {
            (unit >= 0x30 && unit <= 0x39) // 0-9
                || (unit >= 0x41 && unit <= 0x5A) // A-Z
                || (unit >= 0x61 && unit <= 0x7A) // a-z
                || unit == 0x5F // _
                || unit == 0x24 // $
        }

        var start = pos
        while start > 0 && isIdent(text.character(at: start - 1)) {
            start -= 1
        }
        var end = pos
        while end < len && isIdent(text.character(at: end)) {
            end += 1
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Classifies workspace file modality for automatic rich multi-modality rendering.
    public static func classifyModality(path: String, file: FfiWorkspaceFile?) -> OrbitFileViewerModality {
        let kind = file?.contentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let mime = file?.mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let ext = OrbitPathLogic.pathExtension(path).lowercased()

        if kind == "pdf" || mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        if kind == "image" || mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "webp", "gif", "svg", "heic", "heif", "bmp", "ico", "tiff", "tif"].contains(ext) {
            return .image
        }
        if kind == "video" || mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
            return .video
        }
        if kind == "audio" || mime.hasPrefix("audio/")
            || ["mp3", "wav", "m4a", "aac", "ogg", "flac", "opus"].contains(ext) {
            return .audio
        }
        if kind == "binary" {
            return .binary
        }
        if ext == "md" || ext == "mdx" || ext == "markdown" {
            return .markdown
        }
        if ext == "log" || (file?.content.contains("\u{001B}[") == true) {
            return .ansiLog
        }
        return .code
    }

    /// Extracts added/modified line numbers for `path` from the active `FfiGitReview` diff snapshot.
    public static func extractGitGutterMarkers(path: String, review: FfiGitReview?) -> [Int: OrbitGutterGitMarker] {
        guard let review else { return [:] }
        let normalizedTarget = path.replacingOccurrences(of: "\\", with: "/")
        guard let diffFile = review.diffFiles.first(where: {
            $0.path.replacingOccurrences(of: "\\", with: "/") == normalizedTarget
        }) else {
            return [:]
        }

        var markers: [Int: OrbitGutterGitMarker] = [:]
        var prevWasRemoved = false
        for line in diffFile.lines {
            switch line.kind {
            case .added:
                if let newLine = line.newLine, newLine > 0 {
                    markers[Int(newLine)] = prevWasRemoved ? .modified : .added
                }
                prevWasRemoved = false
            case .removed:
                prevWasRemoved = true
            case .context, .hunkHeader, .meta:
                prevWasRemoved = false
            }
        }
        return markers
    }

    public static func formatByteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

// MARK: - Internal Document & Isolated Cursor State (Zero Keystroke SwiftUI Bloat)

@MainActor
private final class OrbitCodeEditorDocumentBox {
    var activePath: String = ""
    var text: String = ""
    var lineStartOffsets: [Int] = [0]
    var syntaxHighlightGeneration: UInt64 = 0
    var preserveUndoOnNextReplace: Bool = false
}

private struct OrbitCodeEditorCursorRequest: Equatable {
    let nonce: UInt64
    let offset: Int
    let endOffset: Int?
    let centerScroll: Bool
}

@MainActor
@Observable
private final class OrbitCodeEditorCursorState {
    var line: Int = 1
    var column: Int = 1
    var selectedCharCount: Int = 0
    @ObservationIgnored var utf16Offset: Int = 0
    @ObservationIgnored var selectionLength: Int = 0
}

// MARK: - Authentic AppKit NSRulerView Gutter (120Hz Line Numbers, Git Diff Bars, Clickable Diagnostic Dots)

@MainActor
private final class OrbitCodeEditorGutterRulerView: NSRulerView {
    weak var editorTextView: OrbitCodeEditorTextView?
    var palette: OrbitPalette = .raycastObsidian
    var codeFont: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular)
    var activeLine: Int = 1
    var focusRange: ClosedRange<Int>? = nil
    var diagnosticsByLine: [Int: [OrbitEditorDiagnostic]] = [:]
    var gitMarkersByLine: [Int: OrbitGutterGitMarker] = [:]
    var lineStartOffsets: [Int] = [0]
    var onDiagnosticDotClicked: ((Int, [OrbitEditorDiagnostic]) -> Void)?
    var onLineClicked: ((Int) -> Void)?

    init(scrollView: NSScrollView, textView: OrbitCodeEditorTextView) {
        self.editorTextView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        self.clientView = textView
        self.ruleThickness = 50
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
    }

    func updateRuleThicknessIfNeeded() {
        let lineCount = max(1, lineStartOffsets.count)
        let digits = max(3, String(lineCount).count)
        let desired = CGFloat(24 + digits * 8)
        if abs(ruleThickness - desired) > 1.0 {
            ruleThickness = desired
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let tv = editorTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer else {
            super.mouseDown(with: event)
            return
        }
        let localPt = convert(event.locationInWindow, from: nil)
        let relativeY = localPt.y + tv.visibleRect.origin.y - tv.textContainerInset.height
        let glyphIdx = lm.glyphIndex(for: NSPoint(x: 0, y: max(0, relativeY)), in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        let clickedLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charIdx, lineStarts: lineStartOffsets)
        if let diags = diagnosticsByLine[clickedLine], !diags.isEmpty {
            onDiagnosticDotClicked?(clickedLine, diags)
        } else {
            onLineClicked?(clickedLine)
        }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let bg = NSColor(palette.drawer)
        bg.setFill()
        rect.fill()

        // Crisp 0.5pt right separator hairline
        let sep = NSColor(palette.hairline)
        sep.setFill()
        NSRect(x: bounds.maxX - 0.5, y: rect.minY, width: 0.5, height: rect.height).fill()

        guard let tv = editorTextView,
              let lm = tv.layoutManager,
              let tc = tv.textContainer else { return }

        let visibleRect = tv.visibleRect
        let textInsetY = tv.textContainerInset.height
        let containerRect = NSRect(
            x: 0,
            y: max(0, visibleRect.origin.y - textInsetY),
            width: max(1, tc.containerSize.width),
            height: visibleRect.height + textInsetY * 2
        )

        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 1.5), weight: .regular)
        let activeNumberFont = NSFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 1.5), weight: .semibold)
        let normalColor = NSColor(palette.fgFaint)
        let activeColor = NSColor(palette.fgPrimary)
        let focusTintColor = NSColor(palette.accentSky).withAlphaComponent(0.18)
        let activeTintColor = NSColor(palette.subtleFill).withAlphaComponent(0.65)
        let addedBarColor = NSColor(palette.added)
        let modifiedBarColor = NSColor(palette.accentSky)
        let deletedBarColor = NSColor(palette.removed)
        let errorDotColor = NSColor(palette.danger)
        let warningDotColor = NSColor(palette.warning)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right

        let glyphRange = lm.glyphRange(forBoundingRect: containerRect, in: tc)
        var lastDrawnLine = 0

        let drawRow: (Int, NSRect) -> Void = { lineNum, lineRect in
            let yPos = lineRect.origin.y + textInsetY - visibleRect.origin.y
            let rowHeight = max(14, lineRect.height)

            if let focus = self.focusRange, focus.contains(lineNum) {
                focusTintColor.setFill()
                NSRect(x: 0, y: yPos, width: self.bounds.width - 0.5, height: rowHeight).fill()
            } else if lineNum == self.activeLine {
                activeTintColor.setFill()
                NSRect(x: 0, y: yPos, width: self.bounds.width - 0.5, height: rowHeight).fill()
            }

            // Git diff gutter bar along right edge
            if let marker = self.gitMarkersByLine[lineNum] {
                let barColor: NSColor
                switch marker {
                case .added:
                    barColor = addedBarColor
                case .modified:
                    barColor = modifiedBarColor
                case .deleted:
                    barColor = deletedBarColor
                }
                barColor.setFill()
                NSRect(x: self.bounds.width - 3.5, y: yPos + 1, width: 2.5, height: max(2, rowHeight - 2)).fill()
            }

            // Clickable LSP diagnostic dot along left edge
            if let diags = self.diagnosticsByLine[lineNum], !diags.isEmpty {
                let hasError = diags.contains(where: \.isError)
                let dotColor = hasError ? errorDotColor : warningDotColor
                dotColor.setFill()
                let dotSize: CGFloat = 6.5
                let dotRect = NSRect(
                    x: 5,
                    y: yPos + (rowHeight - dotSize) * 0.5,
                    width: dotSize,
                    height: dotSize
                )
                NSBezierPath(ovalIn: dotRect).fill()
            }

            // Right-aligned line number
            let isCur = lineNum == self.activeLine
            let attrs: [NSAttributedString.Key: Any] = [
                .font: isCur ? activeNumberFont : numberFont,
                .foregroundColor: isCur ? activeColor : normalColor,
                .paragraphStyle: paragraph,
            ]
            let label = "\(lineNum)" as NSString
            let textSize = label.size(withAttributes: attrs)
            let labelRect = NSRect(
                x: 12,
                y: yPos + (rowHeight - textSize.height) * 0.5,
                width: max(12, self.bounds.width - 20),
                height: textSize.height
            )
            label.draw(in: labelRect, withAttributes: attrs)
        }

        if glyphRange.length > 0 {
            lm.enumerateLineFragments(forGlyphRange: glyphRange) { lineRect, _, _, fragmentGlyphRange, _ in
                let charIdx = lm.characterIndexForGlyph(at: fragmentGlyphRange.location)
                let lineNum = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charIdx, lineStarts: self.lineStartOffsets)
                if lineNum != lastDrawnLine {
                    lastDrawnLine = lineNum
                    drawRow(lineNum, lineRect)
                }
            }
        }

        let extraRect = lm.extraLineFragmentRect
        if extraRect.height > 0 {
            let extraLine = max(1, lineStartOffsets.count)
            if extraLine != lastDrawnLine {
                drawRow(extraLine, extraRect)
            }
        } else if lastDrawnLine == 0 {
            let defaultHeight = ceil(codeFont.ascender - codeFont.descender + codeFont.leading)
            drawRow(1, NSRect(x: 0, y: 0, width: bounds.width, height: max(16, defaultHeight)))
        }
    }
}

// MARK: - Interactive AppKit Code Editor NSTextView (performKeyEquivalent Shortcuts, Ergonomics, FIM Ghost Text)

@MainActor
private final class OrbitCodeEditorTextView: NSTextView {
    var onSaveRequested: (() -> Void)?
    var onToggleEditRequested: (() -> Void)?
    var onInlineAiEditRequested: (() -> Void)?
    var onQuickFixRequested: ((Int, Int) -> Void)?
    var onGoToLineRequested: (() -> Void)?
    var onSymbolOutlineRequested: (() -> Void)?
    var onAcceptFimAll: (() -> Bool)?
    var onAcceptFimWord: (() -> Bool)?
    var onDismissFimOrPopover: (() -> Bool)?
    var onHoverRequested: ((Int, Int) -> Void)?
    var onDefinitionRequested: ((Int, Int) -> Void)?
    var onReferencesRequested: ((Int, Int) -> Void)?
    var onCompletionsRequested: ((Int, Int) -> Void)?
    var onRenameRequested: ((Int, Int) -> Void)?
    var onFormatRequested: (() -> Void)?
    var onUnmarkText: (() -> Void)?
    var onTypeThroughCandidate: ((String) -> Bool)?

    var palette: OrbitPalette = .raycastObsidian
    var languageIdentifier: String = ""
    var filePath: String = ""
    var activeLineNumber: Int = 1
    var focusLineRange: ClosedRange<Int>? = nil
    var lineStartOffsets: [Int] = [0]
    var ghostText: String? = nil {
        didSet {
            if oldValue != ghostText {
                needsDisplay = true
            }
        }
    }
    var ghostAnchorOffset: Int? = nil

    convenience init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        self.init(frame: .zero, textContainer: tc)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        isRichText = false
        allowsUndo = true
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        textContainerInset = NSSize(width: 10, height: 10)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func unmarkText() {
        super.unmarkText()
        onUnmarkText?()
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer else { return }

        // Highlight focused range (`focusLine...focusEndLine`)
        if let focus = focusLineRange {
            let totalLen = textStorage?.length ?? (string as NSString).length
            let startOff = OrbitCodeEditorLogic.utf16Offset(line: focus.lowerBound, column: 1, lineStarts: lineStartOffsets, textLength: totalLen)
            let endOff: Int = (focus.upperBound < lineStartOffsets.count)
                ? max(startOff, lineStartOffsets[focus.upperBound] - 1)
                : totalLen
            let safeRange = NSRange(location: min(startOff, totalLen), length: max(0, min(endOff, totalLen) - min(startOff, totalLen)))
            let glyphRange = lm.glyphRange(forCharacterRange: safeRange, actualCharacterRange: nil)
            var bandRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            if bandRect.height <= 0 {
                bandRect = lm.extraLineFragmentRect
            }
            if bandRect.height > 0 {
                let fillRect = NSRect(
                    x: rect.minX,
                    y: bandRect.minY + textContainerInset.height,
                    width: rect.width,
                    height: bandRect.height
                )
                let tint = NSColor(palette.accentSky).withAlphaComponent(palette.isDark ? 0.14 : 0.10)
                tint.setFill()
                fillRect.fill()
            }
        }

        // Subtle active line band
        if selectedRange().length == 0 {
            let caretLineRect = lineRectForCaret(lm: lm, tc: tc)
            if caretLineRect.height > 0 {
                let fillRect = NSRect(
                    x: rect.minX,
                    y: caretLineRect.minY + textContainerInset.height,
                    width: rect.width,
                    height: caretLineRect.height
                )
                let tint = NSColor(palette.subtleFill).withAlphaComponent(palette.isDark ? 0.55 : 0.65)
                tint.setFill()
                fillRect.fill()
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawInlineGhostTextIfNeeded()
    }

    private func lineRectForCaret(lm: NSLayoutManager, tc: NSTextContainer) -> NSRect {
        let loc = selectedRange().location
        let len = textStorage?.length ?? 0
        if len == 0 {
            return lm.extraLineFragmentRect
        }
        if loc >= len {
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 { return extra }
            let lastGlyph = lm.glyphIndexForCharacter(at: max(0, len - 1))
            return lm.lineFragmentRect(forGlyphAt: lastGlyph, effectiveRange: nil)
        }
        let glyphIdx = lm.glyphIndexForCharacter(at: loc)
        if glyphIdx < lm.numberOfGlyphs {
            return lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
        }
        return lm.extraLineFragmentRect
    }

    private func drawInlineGhostTextIfNeeded() {
        guard let ghost = ghostText,
              !ghost.isEmpty,
              !hasMarkedText(),
              selectedRange().length == 0,
              let anchor = ghostAnchorOffset,
              selectedRange().location == anchor,
              let lm = layoutManager,
              let tc = textContainer else { return }

        let caretOrigin = caretDrawPoint(at: anchor, lm: lm, tc: tc)
        let baseFont = font ?? .monospacedSystemFont(ofSize: 12, weight: .regular)
        let italicDescriptor = baseFont.fontDescriptor.withSymbolicTraits(.italic)
        let ghostFont = NSFont(descriptor: italicDescriptor, size: baseFont.pointSize) ?? baseFont
        let ghostColor = NSColor(palette.fgMuted).withAlphaComponent(0.68)

        let normalized = ghost.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let firstLine = lines.first ?? ""
        let extraCount = max(0, lines.count - 1)

        let displayString: String
        if extraCount > 0 {
            displayString = firstLine.isEmpty ? "↵ +\(extraCount) lines  ⇥" : "\(firstLine)  ↵ +\(extraCount)L ⇥"
        } else {
            displayString = firstLine
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: ghostFont,
            .foregroundColor: ghostColor,
        ]
        (displayString as NSString).draw(at: caretOrigin, withAttributes: attrs)
    }

    private func caretDrawPoint(at utf16Offset: Int, lm: NSLayoutManager, tc: NSTextContainer) -> NSPoint {
        let len = textStorage?.length ?? 0
        if len == 0 {
            return NSPoint(x: textContainerInset.width + tc.lineFragmentPadding, y: textContainerInset.height)
        }
        if utf16Offset >= len {
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 {
                return NSPoint(
                    x: extra.minX + textContainerInset.width + tc.lineFragmentPadding,
                    y: extra.minY + textContainerInset.height
                )
            }
            let lastGlyph = lm.glyphIndexForCharacter(at: max(0, len - 1))
            let rect = lm.boundingRect(forGlyphRange: NSRange(location: lastGlyph, length: 1), in: tc)
            return NSPoint(x: rect.maxX + textContainerInset.width, y: rect.minY + textContainerInset.height)
        }
        let glyphIdx = lm.glyphIndexForCharacter(at: utf16Offset)
        if glyphIdx < lm.numberOfGlyphs {
            let rect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
            return NSPoint(x: rect.minX + textContainerInset.width, y: rect.minY + textContainerInset.height)
        }
        return NSPoint(x: textContainerInset.width + tc.lineFragmentPadding, y: textContainerInset.height)
    }

    override func mouseDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCmd = flags.contains(.command) && !flags.contains(.option) && !flags.contains(.control)
        let hasOpt = flags.contains(.option) && !flags.contains(.command) && !flags.contains(.control)

        if (hasCmd || hasOpt), let loc = lineAndColumn(forWindowPoint: event.locationInWindow) {
            if hasCmd {
                onDefinitionRequested?(loc.line, loc.column)
                return
            }
            if hasOpt {
                onHoverRequested?(loc.line, loc.column)
                return
            }
        }
        super.mouseDown(with: event)
    }

    private func lineAndColumn(forWindowPoint windowPoint: NSPoint) -> (line: Int, column: Int)? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let viewPt = convert(windowPoint, from: nil)
        let containerPt = NSPoint(
            x: max(0, viewPt.x - textContainerInset.width),
            y: max(0, viewPt.y - textContainerInset.height)
        )
        let glyphIdx = lm.glyphIndex(for: containerPt, in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        let totalLen = textStorage?.length ?? (string as NSString).length
        return OrbitCodeEditorLogic.lineAndColumn(utf16Offset: charIdx, lineStarts: lineStartOffsets, textLength: totalLen)
    }

    private func currentCaretLineAndColumn() -> (line: Int, column: Int) {
        let totalLen = textStorage?.length ?? (string as NSString).length
        return OrbitCodeEditorLogic.lineAndColumn(
            utf16Offset: selectedRange().location,
            lineStarts: lineStartOffsets,
            textLength: totalLen
        )
    }

    /// Routes editor shortcuts before macOS main menu items can hijack them, strictly when this text view is focused.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, !hasMarkedText() else {
            return super.performKeyEquivalent(with: event)
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let lowerChars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // ⌘S -> Save
        if flags == .command, lowerChars == "s" {
            onSaveRequested?()
            return true
        }
        // ⌘E -> Toggle View / Edit
        if flags == .command, lowerChars == "e" {
            onToggleEditRequested?()
            return true
        }
        // ⌘⇧E -> Inline AI Edit
        if flags == [.command, .shift], lowerChars == "e" {
            onInlineAiEditRequested?()
            return true
        }
        // ⌘I -> LSP Hover
        if flags == .command, lowerChars == "i" {
            let loc = currentCaretLineAndColumn()
            onHoverRequested?(loc.line, loc.column)
            return true
        }
        // ⌘. -> LSP Quick Fix / Code Actions
        if flags == .command, lowerChars == "." {
            let loc = currentCaretLineAndColumn()
            onQuickFixRequested?(loc.line, loc.column)
            return true
        }
        // ⌘/ -> Language-aware toggle line comment
        if flags == .command, lowerChars == "/" {
            if isEditable {
                performToggleLineComment()
            }
            return true
        }
        // ⌃G -> Go to Line
        if flags == .control, lowerChars == "g" {
            onGoToLineRequested?()
            return true
        }
        // ⌘⇧O -> Document Symbol Outline
        if flags == [.command, .shift], lowerChars == "o" {
            onSymbolOutlineRequested?()
            return true
        }
        // ⇧⌥F -> LSP Format Document
        if flags == [.shift, .option], lowerChars == "f" {
            onFormatRequested?()
            return true
        }

        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let lowerChars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // ⌃Space -> LSP Completions
        if flags == .control, event.keyCode == 49 {
            let loc = currentCaretLineAndColumn()
            onCompletionsRequested?(loc.line, loc.column)
            return
        }
        // F12 -> Go to Definition, ⇧F12 -> Find References
        if event.keyCode == 111 {
            let loc = currentCaretLineAndColumn()
            if flags.contains(.shift) {
                onReferencesRequested?(loc.line, loc.column)
            } else {
                onDefinitionRequested?(loc.line, loc.column)
            }
            return
        }
        // F2 -> Rename Symbol
        if event.keyCode == 120 {
            let loc = currentCaretLineAndColumn()
            onRenameRequested?(loc.line, loc.column)
            return
        }

        // FIM inline ghost-text & ergonomics (IME-safe)
        if !hasMarkedText() {
            // ⌘→ accepts next word of ghost suggestion
            if flags.contains(.command), !flags.contains(.shift), !flags.contains(.option), event.keyCode == 124 {
                if onAcceptFimWord?() == true {
                    return
                }
            }
            // Tab accepts full ghost suggestion; Esc dismisses ghost / floating overlays
            if flags.intersection([.command, .control, .option, .shift]).isEmpty {
                if event.keyCode == 48, onAcceptFimAll?() == true {
                    return
                }
                if event.keyCode == 53, onDismissFimOrPopover?() == true {
                    return
                }
            }

            // ⌥↑ / ⌥↓ -> Move current line (or selected lines) up/down
            if isEditable, flags == .option {
                if event.keyCode == 126 { // Up arrow
                    performMoveLines(direction: -1)
                    return
                }
                if event.keyCode == 125 { // Down arrow
                    performMoveLines(direction: 1)
                    return
                }
            }

            // Type-through: notify ghost engine when user types a single character
            if let typed = event.characters, typed.count == 1,
               flags.intersection([.command, .control, .option]).isEmpty,
               ghostText != nil {
                _ = onTypeThroughCandidate?(typed)
            }

            // Essential code editing ergonomics when editable
            if isEditable {
                let noCmdCtrlOpt = flags.intersection([.command, .control, .option]).isEmpty
                // Return -> Auto-indent preserving leading whitespace (+ indent after `{` / `:`)
                if noCmdCtrlOpt && !flags.contains(.shift), (event.keyCode == 36 || event.keyCode == 76) {
                    if performAutoIndentReturn() {
                        return
                    }
                }
                // Backspace inside empty auto-close pair (`()`, `[]`, `{}`, `""`, `''`, `` `` ``)
                if noCmdCtrlOpt && !flags.contains(.shift), event.keyCode == 51 {
                    if performSmartPairBackspace() {
                        return
                    }
                }
                // Smart auto-close pairs & skip-over closing delimiter
                if noCmdCtrlOpt, let typed = event.characters, typed.count == 1 {
                    if performSmartPairOrSkipOver(typed: typed) {
                        return
                    }
                }
            }

            // Fallback in case ⌃G was delivered via keyDown instead of performKeyEquivalent
            if flags == .control, lowerChars == "g" {
                onGoToLineRequested?()
                return
            }
        }

        super.keyDown(with: event)
    }

    // MARK: - Undo-Safe Ergonomic Edit Operations

    private func applyUndoableEdit(
        replacement: String,
        in range: NSRange,
        nextSelectedRange: NSRange
    ) -> Bool {
        guard let storage = textStorage else { return false }
        let safeLoc = min(max(0, range.location), storage.length)
        let safeLen = min(max(0, range.length), max(0, storage.length - safeLoc))
        let safeRange = NSRange(location: safeLoc, length: safeLen)
        guard shouldChangeText(in: safeRange, replacementString: replacement) else { return false }
        storage.beginEditing()
        storage.replaceCharacters(in: safeRange, with: replacement)
        storage.endEditing()
        didChangeText()
        let updatedLen = storage.length
        let selLoc = min(max(0, nextSelectedRange.location), updatedLen)
        let selLen = min(max(0, nextSelectedRange.length), max(0, updatedLen - selLoc))
        setSelectedRange(NSRange(location: selLoc, length: selLen))
        scrollRangeToVisible(NSRange(location: selLoc, length: selLen))
        return true
    }

    private func performAutoIndentReturn() -> Bool {
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)
        let sel = selectedRange()
        let plan = OrbitCodeEditorEditingLogic.autoIndentInsertion(in: ns, at: sel.location)
        let nextCaret = sel.location + plan.cursorAdvance
        return applyUndoableEdit(
            replacement: plan.insertText,
            in: sel,
            nextSelectedRange: NSRange(location: nextCaret, length: 0)
        )
    }

    private func performSmartPairBackspace() -> Bool {
        let sel = selectedRange()
        guard sel.length == 0 else { return false }
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)
        guard OrbitCodeEditorEditingLogic.isEmptyAutoClosePair(in: ns, at: sel.location) else {
            return false
        }
        return applyUndoableEdit(
            replacement: "",
            in: NSRange(location: sel.location - 1, length: 2),
            nextSelectedRange: NSRange(location: sel.location - 1, length: 0)
        )
    }

    private func performSmartPairOrSkipOver(typed: String) -> Bool {
        let sel = selectedRange()
        let ns = (textStorage?.string as NSString?) ?? (string as NSString)

        // Skip-over when typing a closing delimiter that already sits immediately after the caret.
        if sel.length == 0 && OrbitCodeEditorEditingLogic.shouldSkipClosingDelimiter(typed, in: ns, at: sel.location) {
            let nextLoc = min(sel.location + (typed as NSString).length, ns.length)
            setSelectedRange(NSRange(location: nextLoc, length: 0))
            return true
        }

        guard let closing = OrbitCodeEditorEditingLogic.closingPair(for: typed),
              OrbitCodeEditorEditingLogic.shouldAutoClose(opening: typed, in: ns, selectedRange: sel) else {
            return false
        }

        if sel.length > 0 {
            let selectedText = ns.substring(with: sel)
            let wrapped = "\(typed)\(selectedText)\(closing)"
            let nextSel = NSRange(location: sel.location + (typed as NSString).length, length: sel.length)
            return applyUndoableEdit(replacement: wrapped, in: sel, nextSelectedRange: nextSel)
        } else {
            let pair = "\(typed)\(closing)"
            let nextCaret = sel.location + (typed as NSString).length
            return applyUndoableEdit(
                replacement: pair,
                in: sel,
                nextSelectedRange: NSRange(location: nextCaret, length: 0)
            )
        }
    }

    private func performToggleLineComment() {
        let current = string
        let sel = selectedRange()
        guard let result = OrbitCodeEditorEditingLogic.toggleLineComment(
            in: current,
            selectedRange: sel,
            language: languageIdentifier,
            path: filePath
        ) else {
            return
        }
        let fullRange = NSRange(location: 0, length: (current as NSString).length)
        breakUndoCoalescing()
        _ = applyUndoableEdit(replacement: result.text, in: fullRange, nextSelectedRange: result.selectedRange)
        breakUndoCoalescing()
    }

    private func performMoveLines(direction: Int) {
        let current = string
        let sel = selectedRange()
        guard let result = OrbitCodeEditorEditingLogic.moveLines(
            in: current,
            selectedRange: sel,
            direction: direction
        ) else {
            return
        }
        let fullRange = NSRange(location: 0, length: (current as NSString).length)
        breakUndoCoalescing()
        _ = applyUndoableEdit(replacement: result.text, in: fullRange, nextSelectedRange: result.selectedRange)
        breakUndoCoalescing()
    }
}

// MARK: - AppKit NSViewRepresentable Code Editor Bridge

private struct OrbitCodeEditorTextViewBridge: NSViewRepresentable {
    let documentBox: OrbitCodeEditorDocumentBox
    let externalDocumentVersion: Int
    let cursorState: OrbitCodeEditorCursorState
    let cursorRequest: OrbitCodeEditorCursorRequest?
    let findBarRequestNonce: UInt64
    let palette: OrbitPalette
    let density: OrbitPlatformDensity
    let isWritable: Bool
    let wordWrap: Bool
    let languageIdentifier: String
    let filePath: String
    let focusLineRange: ClosedRange<Int>?
    let diagnostics: [OrbitEditorDiagnostic]
    let gitMarkersByLine: [Int: OrbitGutterGitMarker]
    let highlightedLines: [FfiHighlightedLine]
    let highlightRevision: UInt64
    let ghostText: String?
    let ghostAnchorOffset: Int?
    let onTextEdited: () -> Void
    let onSave: () -> Void
    let onToggleEdit: () -> Void
    let onInlineAiEdit: () -> Void
    let onLspQuickFix: (Int, Int) -> Void
    let onGoToLine: () -> Void
    let onSymbolOutline: () -> Void
    let onAcceptFimAll: () -> Bool
    let onAcceptFimWord: () -> Bool
    let onDismissFimOrPopover: () -> Bool
    let onTypeThrough: (String) -> Bool
    let onCursorMovedAwayFromGhost: () -> Void
    let onLspHover: (Int, Int) -> Void
    let onLspDefinition: (Int, Int) -> Void
    let onLspReferences: (Int, Int) -> Void
    let onLspCompletions: (Int, Int) -> Void
    let onLspRename: (Int, Int) -> Void
    let onLspFormat: () -> Void
    let onGutterDiagnosticClicked: (Int, [OrbitEditorDiagnostic]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wordWrap
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.contentView.postsBoundsChangedNotifications = true

        let textView = OrbitCodeEditorTextView()
        let coordinator = context.coordinator
        textView.delegate = coordinator
        textView.isHorizontallyResizable = !wordWrap
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.languageIdentifier = languageIdentifier
        textView.filePath = filePath

        // Wire callbacks ONCE through weak coordinator so updateNSView allocates zero closures.
        textView.onSaveRequested = { [weak coordinator] in coordinator?.parent.onSave() }
        textView.onToggleEditRequested = { [weak coordinator] in coordinator?.parent.onToggleEdit() }
        textView.onInlineAiEditRequested = { [weak coordinator] in coordinator?.parent.onInlineAiEdit() }
        textView.onQuickFixRequested = { [weak coordinator] line, col in coordinator?.parent.onLspQuickFix(line, col) }
        textView.onGoToLineRequested = { [weak coordinator] in coordinator?.parent.onGoToLine() }
        textView.onSymbolOutlineRequested = { [weak coordinator] in coordinator?.parent.onSymbolOutline() }
        textView.onAcceptFimAll = { [weak coordinator] in coordinator?.parent.onAcceptFimAll() ?? false }
        textView.onAcceptFimWord = { [weak coordinator] in coordinator?.parent.onAcceptFimWord() ?? false }
        textView.onDismissFimOrPopover = { [weak coordinator] in coordinator?.parent.onDismissFimOrPopover() ?? false }
        textView.onTypeThroughCandidate = { [weak coordinator] ch in coordinator?.parent.onTypeThrough(ch) ?? false }
        textView.onHoverRequested = { [weak coordinator] line, col in coordinator?.parent.onLspHover(line, col) }
        textView.onDefinitionRequested = { [weak coordinator] line, col in coordinator?.parent.onLspDefinition(line, col) }
        textView.onReferencesRequested = { [weak coordinator] line, col in coordinator?.parent.onLspReferences(line, col) }
        textView.onCompletionsRequested = { [weak coordinator] line, col in coordinator?.parent.onLspCompletions(line, col) }
        textView.onRenameRequested = { [weak coordinator] line, col in coordinator?.parent.onLspRename(line, col) }
        textView.onFormatRequested = { [weak coordinator] in coordinator?.parent.onLspFormat() }
        textView.onUnmarkText = { [weak coordinator] in coordinator?.handleUnmarkText() }

        let gutter = OrbitCodeEditorGutterRulerView(scrollView: scrollView, textView: textView)
        gutter.onDiagnosticDotClicked = { [weak coordinator] line, diags in
            coordinator?.parent.onGutterDiagnosticClicked(line, diags)
        }
        gutter.onLineClicked = { [weak coordinator] line in
            coordinator?.jumpToLine(line)
        }

        scrollView.documentView = textView
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.gutterView = gutter
        coordinator.observeScrollBounds(of: scrollView)

        coordinator.applyStyleIfNeeded(
            to: textView,
            scrollView: scrollView,
            gutter: gutter,
            palette: palette,
            density: density,
            isWritable: isWritable,
            wordWrap: wordWrap
        )
        coordinator.isApplyingUpdate = true
        textView.string = documentBox.text
        coordinator.lastAppliedDocumentVersion = externalDocumentVersion
        coordinator.rebuildLineOffsets(for: documentBox.text as NSString)
        coordinator.isApplyingUpdate = false
        coordinator.applySyntaxHighlightingAndDiagnostics(
            lines: highlightedLines,
            diagnostics: diagnostics,
            palette: palette,
            density: density,
            resetFullDocumentBase: true
        )
        coordinator.lastAppliedHighlightRevision = highlightRevision
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = scrollView.documentView as? OrbitCodeEditorTextView,
              let gutter = coordinator.gutterView else { return }

        if textView.languageIdentifier != languageIdentifier {
            textView.languageIdentifier = languageIdentifier
        }
        if textView.filePath != filePath {
            textView.filePath = filePath
        }

        let styleChanged = coordinator.applyStyleIfNeeded(
            to: textView,
            scrollView: scrollView,
            gutter: gutter,
            palette: palette,
            density: density,
            isWritable: isWritable,
            wordWrap: wordWrap
        )

        if coordinator.lastFindBarRequestNonce != findBarRequestNonce {
            coordinator.lastFindBarRequestNonce = findBarRequestNonce
            if findBarRequestNonce > 0 {
                DispatchQueue.main.async {
                    textView.window?.makeFirstResponder(textView)
                    let menuItem = NSMenuItem()
                    menuItem.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
                    textView.performFindPanelAction(menuItem)
                }
            }
        }

        if textView.focusLineRange != focusLineRange {
            textView.focusLineRange = focusLineRange
            gutter.focusRange = focusLineRange
            textView.needsDisplay = true
            gutter.needsDisplay = true
        }
        if gutter.gitMarkersByLine != gitMarkersByLine {
            gutter.gitMarkersByLine = gitMarkersByLine
            gutter.needsDisplay = true
        }

        let diagsByLine = Dictionary(grouping: diagnostics, by: \.line)
        let diagsChanged = coordinator.lastDiagnosticsSignature != diagnostics
        if diagsChanged {
            coordinator.lastDiagnosticsSignature = diagnostics
            gutter.diagnosticsByLine = diagsByLine
            gutter.needsDisplay = true
        }

        if textView.ghostText != ghostText || textView.ghostAnchorOffset != ghostAnchorOffset {
            textView.ghostAnchorOffset = ghostAnchorOffset
            textView.ghostText = ghostText
        }

        let unappliedCursor: OrbitCodeEditorCursorRequest? = {
            guard let req = cursorRequest, req.nonce != coordinator.lastAppliedCursorNonce else { return nil }
            return req
        }()

        var documentReplaced = false
        if coordinator.lastAppliedDocumentVersion != externalDocumentVersion {
            documentReplaced = true
            coordinator.lastAppliedDocumentVersion = externalDocumentVersion
            let targetText = documentBox.text
            let preserveUndo = documentBox.preserveUndoOnNextReplace
            documentBox.preserveUndoOnNextReplace = false
            coordinator.isApplyingUpdate = true
            if textView.hasMarkedText() {
                textView.unmarkText()
            }
            let newLen = (targetText as NSString).length
            let clamped = textView.selectedRanges.map { val -> NSValue in
                let r = val.rangeValue
                let loc = min(max(0, r.location), newLen)
                let len = min(max(0, r.length), max(0, newLen - loc))
                return NSValue(range: NSRange(location: loc, length: len))
            }
            if preserveUndo, let textStorage = textView.textStorage {
                let fullRange = NSRange(location: 0, length: textStorage.length)
                textView.breakUndoCoalescing()
                if textView.shouldChangeText(in: fullRange, replacementString: targetText) {
                    textStorage.beginEditing()
                    textStorage.replaceCharacters(in: fullRange, with: targetText)
                    textStorage.endEditing()
                    textView.didChangeText()
                } else {
                    textView.string = targetText
                }
                textView.breakUndoCoalescing()
            } else {
                textView.string = targetText
                textView.undoManager?.removeAllActions()
            }
            coordinator.rebuildLineOffsets(for: targetText as NSString)

            if let req = unappliedCursor {
                coordinator.lastAppliedCursorNonce = req.nonce
                coordinator.applyCursorRequest(req, in: textView, textLength: newLen)
            } else {
                textView.selectedRanges = clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
                let range = textView.selectedRange()
                DispatchQueue.main.async { [weak coordinator] in
                    coordinator?.updateCursorState(text: targetText as NSString, range: range)
                }
            }
            coordinator.isApplyingUpdate = false
        } else if let req = unappliedCursor, !textView.hasMarkedText() {
            coordinator.lastAppliedCursorNonce = req.nonce
            let ns = (textView.textStorage?.string as NSString?) ?? (textView.string as NSString)
            coordinator.isApplyingUpdate = true
            coordinator.applyCursorRequest(req, in: textView, textLength: ns.length)
            coordinator.isApplyingUpdate = false
        }

        if documentReplaced || styleChanged || diagsChanged || coordinator.lastAppliedHighlightRevision != highlightRevision {
            coordinator.lastAppliedHighlightRevision = highlightRevision
            coordinator.applySyntaxHighlightingAndDiagnostics(
                lines: highlightedLines,
                diagnostics: diagnostics,
                palette: palette,
                density: density,
                resetFullDocumentBase: documentReplaced || styleChanged
            )
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingScrollBounds()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: OrbitCodeEditorTextViewBridge
        weak var scrollView: NSScrollView?
        weak var textView: OrbitCodeEditorTextView?
        weak var gutterView: OrbitCodeEditorGutterRulerView?

        var isApplyingUpdate = false
        var lastAppliedDocumentVersion: Int = -1
        var lastAppliedCursorNonce: UInt64 = 0
        var lastAppliedHighlightRevision: UInt64 = 0
        var lastFindBarRequestNonce: UInt64 = 0
        var lastDiagnosticsSignature: [OrbitEditorDiagnostic] = []

        private var lastPalette: OrbitPalette? = nil
        private var lastFontSize: CGFloat = 0
        private var lastCodeFontFamily: String? = nil
        private var lastIsWritable: Bool? = nil
        private var lastWordWrap: Bool? = nil
        private var lastTrackedTextLength: Int = 0
        private var pendingIncrementalEdit: (range: NSRange, replacement: String)? = nil
        private var lastHighlightedWindow: ClosedRange<Int>? = nil
        private var scrollHighlightTask: Task<Void, Never>? = nil
        nonisolated(unsafe) private var scrollBoundsObserver: NSObjectProtocol?

        init(parent: OrbitCodeEditorTextViewBridge) {
            self.parent = parent
        }

        deinit {
            if let observer = scrollBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func observeScrollBounds(of scrollView: NSScrollView) {
            stopObservingScrollBounds()
            scrollBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleScrollBoundsDidChange()
                }
            }
        }

        func stopObservingScrollBounds() {
            scrollHighlightTask?.cancel()
            scrollHighlightTask = nil
            if let observer = scrollBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
                scrollBoundsObserver = nil
            }
        }

        private func handleScrollBoundsDidChange() {
            gutterView?.needsDisplay = true
            guard let tv = textView,
                  tv.lineStartOffsets.count > OrbitCodeEditorLogic.largeFileLineThreshold,
                  !tv.hasMarkedText() else {
                return
            }
            let visible = currentVisibleLineRange(for: tv)
            if let existing = lastHighlightedWindow {
                let margin = 40
                let coveredTop = existing.lowerBound == 1 || visible.lowerBound >= existing.lowerBound + margin
                let coveredBottom = existing.upperBound >= tv.lineStartOffsets.count || visible.upperBound <= existing.upperBound - margin
                if coveredTop && coveredBottom {
                    return
                }
            }
            scrollHighlightTask?.cancel()
            scrollHighlightTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 45_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.applySyntaxHighlightingAndDiagnostics(
                    lines: self.parent.highlightedLines,
                    diagnostics: self.parent.diagnostics,
                    palette: self.parent.palette,
                    density: self.parent.density,
                    resetFullDocumentBase: false
                )
            }
        }

        @discardableResult
        func applyStyleIfNeeded(
            to textView: OrbitCodeEditorTextView,
            scrollView: NSScrollView,
            gutter: OrbitCodeEditorGutterRulerView,
            palette: OrbitPalette,
            density: OrbitPlatformDensity,
            isWritable: Bool,
            wordWrap: Bool
        ) -> Bool {
            var changed = false
            let fontSize = density.codeFontSize
            let fontFamily = density.fontFamilies.codeFontFamily

            if lastPalette != palette {
                lastPalette = palette
                changed = true
                let bg = NSColor(palette.code)
                let fg = NSColor(palette.fgPrimary)
                scrollView.backgroundColor = bg
                textView.backgroundColor = bg
                textView.textColor = fg
                textView.insertionPointColor = fg
                textView.palette = palette
                gutter.palette = palette
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            if abs(lastFontSize - fontSize) > 0.01 || lastCodeFontFamily != fontFamily {
                lastFontSize = fontSize
                lastCodeFontFamily = fontFamily
                changed = true
                let font = density.nsCodeFont(size: fontSize, weight: .regular, italic: false)
                textView.font = font
                gutter.codeFont = font
                gutter.needsDisplay = true
            }
            if lastIsWritable != isWritable {
                lastIsWritable = isWritable
                textView.isEditable = isWritable
            }
            if lastWordWrap != wordWrap {
                lastWordWrap = wordWrap
                scrollView.hasHorizontalScroller = !wordWrap
                textView.isHorizontallyResizable = !wordWrap
                textView.autoresizingMask = wordWrap ? [.width] : []
                if let tc = textView.textContainer {
                    tc.widthTracksTextView = wordWrap
                    if wordWrap {
                        let width = max(120, scrollView.contentSize.width)
                        textView.frame.size.width = width
                        tc.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
                    } else {
                        tc.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
                    }
                    textView.layoutManager?.ensureLayout(for: tc)
                }
                textView.needsDisplay = true
                gutter.needsDisplay = true
            }
            return changed
        }

        func rebuildLineOffsets(for ns: NSString) {
            let starts = OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
            lastTrackedTextLength = ns.length
            parent.documentBox.lineStartOffsets = starts
            textView?.lineStartOffsets = starts
            gutterView?.lineStartOffsets = starts
            gutterView?.updateRuleThicknessIfNeeded()
            gutterView?.needsDisplay = true
        }

        private func updateLineOffsetsIncrementally(for ns: NSString) {
            guard let tv = textView,
                  let edit = pendingIncrementalEdit,
                  !tv.lineStartOffsets.isEmpty,
                  edit.range.location + edit.range.length <= lastTrackedTextLength else {
                pendingIncrementalEdit = nil
                rebuildLineOffsets(for: ns)
                return
            }
            pendingIncrementalEdit = nil
            let rep = edit.replacement as NSString
            let expectedLen = lastTrackedTextLength - edit.range.length + rep.length
            guard expectedLen == ns.length else {
                rebuildLineOffsets(for: ns)
                return
            }
            let updated = OrbitCodeEditorLogic.updateLineStartOffsets(
                tv.lineStartOffsets,
                editedRange: edit.range,
                replacement: rep,
                newTextLength: ns.length
            )
            lastTrackedTextLength = ns.length
            parent.documentBox.lineStartOffsets = updated
            tv.lineStartOffsets = updated
            gutterView?.lineStartOffsets = updated
            gutterView?.updateRuleThicknessIfNeeded()
            gutterView?.needsDisplay = true
        }

        func applyCursorRequest(_ req: OrbitCodeEditorCursorRequest, in textView: OrbitCodeEditorTextView, textLength: Int) {
            let safeStart = min(max(0, req.offset), textLength)
            let safeLen: Int
            if let end = req.endOffset {
                let clampedEnd = min(max(safeStart, end), textLength)
                safeLen = clampedEnd - safeStart
            } else {
                safeLen = 0
            }
            let targetRange = NSRange(location: safeStart, length: safeLen)
            textView.setSelectedRange(targetRange)

            if req.centerScroll, let lm = textView.layoutManager, let tc = textView.textContainer, let sv = scrollView {
                lm.ensureLayout(for: tc)
                let glyphRange = lm.glyphRange(forCharacterRange: targetRange, actualCharacterRange: nil)
                var rect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
                if rect.height <= 0 {
                    rect = lm.extraLineFragmentRect
                }
                let centerY = max(0, rect.midY + textView.textContainerInset.height - sv.contentView.bounds.height * 0.35)
                sv.contentView.scroll(to: NSPoint(x: 0, y: centerY))
                sv.reflectScrolledClipView(sv.contentView)
            } else {
                textView.scrollRangeToVisible(targetRange)
            }

            let ns = (textView.textStorage?.string as NSString?) ?? (textView.string as NSString)
            DispatchQueue.main.async { [weak self] in
                self?.updateCursorState(text: ns, range: targetRange)
            }
        }

        func jumpToLine(_ line: Int) {
            guard let tv = textView else { return }
            let ns = (tv.textStorage?.string as NSString?) ?? (tv.string as NSString)
            let offset = OrbitCodeEditorLogic.utf16Offset(
                line: line,
                column: 1,
                lineStarts: tv.lineStartOffsets,
                textLength: ns.length
            )
            tv.setSelectedRange(NSRange(location: offset, length: 0))
            tv.scrollRangeToVisible(NSRange(location: offset, length: 0))
            updateCursorState(text: ns, range: NSRange(location: offset, length: 0))
        }

        private func currentVisibleLineRange(for tv: OrbitCodeEditorTextView) -> ClosedRange<Int> {
            let starts = tv.lineStartOffsets
            let totalLines = max(1, starts.count)
            guard let lm = tv.layoutManager, let tc = tv.textContainer else {
                return 1...totalLines
            }
            let visibleRect = tv.visibleRect
            let insetY = tv.textContainerInset.height
            let rect = NSRect(
                x: 0,
                y: max(0, visibleRect.origin.y - insetY),
                width: max(1, tc.containerSize.width),
                height: max(120, visibleRect.height + insetY * 2)
            )
            let glyphRange = lm.glyphRange(forBoundingRect: rect, in: tc)
            guard glyphRange.length > 0 else {
                return 1...min(totalLines, 80)
            }
            let charRange = lm.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let startLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: charRange.location, lineStarts: starts)
            let endOffset = max(charRange.location, charRange.location + charRange.length - 1)
            let endLine = OrbitCodeEditorLogic.oneBasedLine(forUtf16Offset: endOffset, lineStarts: starts)
            return min(startLine, endLine)...max(startLine, endLine)
        }

        func applySyntaxHighlightingAndDiagnostics(
            lines: [FfiHighlightedLine],
            diagnostics: [OrbitEditorDiagnostic],
            palette: OrbitPalette,
            density: OrbitPlatformDensity,
            resetFullDocumentBase: Bool = false
        ) {
            guard let tv = textView, !tv.hasMarkedText(), let storage = tv.textStorage else { return }
            let totalLen = storage.length
            guard totalLen > 0 else { return }

            let baseFont = density.nsCodeFont(size: density.codeFontSize, weight: .regular, italic: false)
            let boldFont = density.nsCodeFont(size: density.codeFontSize, weight: .semibold, italic: false)
            let italicFont = density.nsCodeFont(size: density.codeFontSize, weight: .regular, italic: true)
            let boldItalicFont = density.nsCodeFont(size: density.codeFontSize, weight: .semibold, italic: true)
            let defaultFg = NSColor(palette.fgPrimary)
            let errorUnderlineColor = NSColor(palette.danger)
            let warningUnderlineColor = NSColor(palette.warning)
            let starts = tv.lineStartOffsets
            let totalLines = max(1, starts.count)
            let isLargeFile = totalLines > OrbitCodeEditorLogic.largeFileLineThreshold

            let window: ClosedRange<Int>
            if isLargeFile {
                let visible = currentVisibleLineRange(for: tv)
                window = OrbitCodeEditorLogic.highlightLineWindow(
                    visibleLines: visible,
                    totalLineCount: totalLines,
                    overscan: OrbitCodeEditorLogic.highlightViewportOverscanLines
                )
            } else {
                window = 1...totalLines
            }

            let winStartOff = starts[min(max(0, window.lowerBound - 1), starts.count - 1)]
            let winEndOff: Int = (window.upperBound < starts.count)
                ? starts[window.upperBound]
                : totalLen
            let clampedWinStart = min(max(0, winStartOff), totalLen)
            let clampedWinLen = max(0, min(winEndOff, totalLen) - clampedWinStart)
            let windowRange = NSRange(location: clampedWinStart, length: clampedWinLen)

            storage.beginEditing()
            if !isLargeFile || resetFullDocumentBase {
                let fullRange = NSRange(location: 0, length: totalLen)
                storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: fullRange)
            } else if windowRange.length > 0 {
                storage.setAttributes([.font: baseFont, .foregroundColor: defaultFg], range: windowRange)
            }

            if !lines.isEmpty {
                // Binary search the first highlighted line at or after `window.lowerBound` when lines are sorted.
                var startIdx = 0
                if isLargeFile && lines.count > 64 {
                    var lo = 0
                    var hi = lines.count - 1
                    while lo <= hi {
                        let mid = (lo + hi) >> 1
                        if Int(lines[mid].lineNumber) < window.lowerBound {
                            lo = mid + 1
                        } else {
                            hi = mid - 1
                        }
                    }
                    startIdx = min(lo, lines.count)
                }

                for idx in startIdx..<lines.count {
                    let hLine = lines[idx]
                    let lineNum = Int(hLine.lineNumber)
                    if isLargeFile && lineNum > window.upperBound {
                        break
                    }
                    let lineIdx = lineNum - 1
                    guard lineIdx >= 0, lineIdx < starts.count, window.contains(lineNum) else { continue }
                    var cursor = starts[lineIdx]
                    let lineLimit: Int = (lineIdx + 1 < starts.count)
                        ? max(cursor, starts[lineIdx + 1] - 1)
                        : totalLen
                    for token in hLine.tokens {
                        let tokLen = (token.text as NSString).length
                        guard tokLen > 0 else { continue }
                        if cursor >= totalLen || cursor >= lineLimit { break }
                        let clampedLen = min(tokLen, lineLimit - cursor)
                        guard clampedLen > 0 else { break }

                        let hex = OrbitSyntaxHighlightRenderer.resolveTokenHex(OrbitSyntaxToken(ffi: token), palette: palette)
                        let fg = hex.map { NSColor.orbitHex($0) } ?? defaultFg
                        let font: NSFont
                        if token.bold && token.italic {
                            font = boldItalicFont
                        } else if token.bold {
                            font = boldFont
                        } else if token.italic {
                            font = italicFont
                        } else {
                            font = baseFont
                        }
                        storage.addAttributes(
                            [.foregroundColor: fg, .font: font],
                            range: NSRange(location: cursor, length: clampedLen)
                        )
                        cursor += tokLen
                    }
                }
            }

            // Apply LSP diagnostic wavy/dotted underlines intersecting the attributed window
            if !diagnostics.isEmpty {
                let ns = storage.string as NSString
                for diag in diagnostics {
                    if isLargeFile && (diag.endLine < window.lowerBound || diag.line > window.upperBound) {
                        continue
                    }
                    let startOff = OrbitCodeEditorLogic.utf16Offset(
                        line: diag.line,
                        column: diag.col,
                        lineStarts: starts,
                        textLength: totalLen
                    )
                    var endOff = OrbitCodeEditorLogic.utf16Offset(
                        line: diag.endLine,
                        column: diag.endCol,
                        lineStarts: starts,
                        textLength: totalLen
                    )
                    if endOff <= startOff {
                        let ident = OrbitCodeEditorLogic.identifierRange(in: ns, around: startOff)
                        endOff = ident.length > 0 ? (ident.location + ident.length) : min(totalLen, startOff + 1)
                    }
                    let lo = min(max(0, startOff), totalLen)
                    let len = max(0, min(endOff - lo, totalLen - lo))
                    guard len > 0 else { continue }
                    let underlineColor = diag.isError ? errorUnderlineColor : warningUnderlineColor
                    storage.addAttributes(
                        [
                            .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                            .underlineColor: underlineColor,
                        ],
                        range: NSRange(location: lo, length: len)
                    )
                }
            }

            storage.endEditing()
            lastHighlightedWindow = window
            tv.typingAttributes = [.font: baseFont, .foregroundColor: defaultFg]
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            if !isApplyingUpdate, let replacementString {
                pendingIncrementalEdit = (range: affectedCharRange, replacement: replacementString)
            } else {
                pendingIncrementalEdit = nil
            }
            return true
        }

        func handleUnmarkText() {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            pendingIncrementalEdit = nil
            let current = tv.string
            if parent.documentBox.text != current {
                parent.documentBox.text = current
                rebuildLineOffsets(for: current as NSString)
                parent.onTextEdited()
            }
            updateCursorState(text: current as NSString, range: tv.selectedRange())
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let current = tv.string
            parent.documentBox.text = current
            updateLineOffsetsIncrementally(for: current as NSString)
            parent.onTextEdited()
            updateCursorState(text: current as NSString, range: tv.selectedRange())
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingUpdate, let tv = textView, !tv.hasMarkedText() else { return }
            let ns = (tv.textStorage?.string as NSString?) ?? (tv.string as NSString)
            updateCursorState(text: ns, range: tv.selectedRange())
        }

        func updateCursorState(text: NSString, range: NSRange) {
            let clamped = min(max(0, range.location), text.length)
            let starts = textView?.lineStartOffsets ?? parent.documentBox.lineStartOffsets
            let loc = OrbitCodeEditorLogic.lineAndColumn(
                utf16Offset: clamped,
                lineStarts: starts,
                textLength: text.length
            )
            parent.cursorState.utf16Offset = clamped
            parent.cursorState.selectionLength = range.length
            if parent.cursorState.line != loc.line { parent.cursorState.line = loc.line }
            if parent.cursorState.column != loc.column { parent.cursorState.column = loc.column }
            if parent.cursorState.selectedCharCount != range.length {
                parent.cursorState.selectedCharCount = range.length
            }
            if textView?.activeLineNumber != loc.line {
                textView?.activeLineNumber = loc.line
                textView?.needsDisplay = true
            }
            if gutterView?.activeLine != loc.line {
                gutterView?.activeLine = loc.line
                gutterView?.needsDisplay = true
            }
            if let anchor = textView?.ghostAnchorOffset, anchor != clamped || range.length > 0 {
                parent.onCursorMovedAwayFromGhost()
            }
        }
    }
}

// MARK: - Native PDFKit & AVKit Inline Bridges

private struct OrbitEditorPDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int
    @Binding var pageCount: Int
    @Binding var pageNavToken: Int
    @Binding var pageNavDelta: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displaysPageBreaks = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = document
        context.coordinator.observe(pdfView: view)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        context.coordinator.parent = self
        if nsView.document !== document {
            nsView.document = document
            context.coordinator.syncPageState(from: nsView)
        }
        if context.coordinator.lastNavToken != pageNavToken {
            context.coordinator.lastNavToken = pageNavToken
            if pageNavDelta < 0 {
                nsView.goToPreviousPage(nil)
            } else if pageNavDelta > 0 {
                nsView.goToNextPage(nil)
            }
            context.coordinator.syncPageState(from: nsView)
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: OrbitEditorPDFKitView
        var lastNavToken: Int = 0
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        init(parent: OrbitEditorPDFKitView) {
            self.parent = parent
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func observe(pdfView: PDFView) {
            stopObserving()
            syncPageState(from: pdfView)
            observer = NotificationCenter.default.addObserver(
                forName: Notification.Name.PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                Task { @MainActor [weak self, weak pdfView] in
                    guard let self, let pdfView else { return }
                    self.syncPageState(from: pdfView)
                }
            }
        }

        func syncPageState(from pdfView: PDFView) {
            guard let doc = pdfView.document else { return }
            let count = doc.pageCount
            let pageIdx: Int
            if let page = pdfView.currentPage {
                pageIdx = doc.index(for: page) + 1
            } else {
                pageIdx = count > 0 ? 1 : 0
            }
            if parent.pageCount != count { parent.pageCount = count }
            if parent.currentPage != pageIdx { parent.currentPage = pageIdx }
        }

        func stopObserving() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }
    }
}

private struct OrbitEditorAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}

// MARK: - Isolated 120Hz Status Bar Leaf View & LSP Server Status Popover

private struct OrbitMacLspServersPopoverView: View {
    let servers: [OrbitLspServerStatusItem]
    let isLoading: Bool
    let restartingServerIds: Set<String>
    let palette: OrbitPalette
    let onRefresh: () -> Void
    let onRestart: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("LSP Language Servers"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(action: onRefresh) {
                    if isLoading {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .help(OrbitL10n.tr("Refresh LSP Servers"))
            }

            if servers.isEmpty {
                Text(isLoading ? OrbitL10n.tr("Checking language servers…") : OrbitL10n.tr("No language servers configured for this workspace"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(servers) { server in
                            let isRestarting = restartingServerIds.contains(server.id)
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(statusDotColor(for: server))
                                    .frame(width: 7, height: 7)
                                    .padding(.top, 4)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(server.name)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        Text(server.stateDisplayLabel)
                                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(statusDotColor(for: server))
                                    }
                                    if !server.languageIds.isEmpty {
                                        Text(server.languageIds.joined(separator: ", "))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    if server.diagnosticsCount > 0 {
                                        Text(OrbitL10n.fmt("%d diagnostic(s)", server.diagnosticsCount))
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                    }
                                    if let err = server.error, !err.isEmpty {
                                        Text(err)
                                            .font(.system(size: 10))
                                            .foregroundStyle(palette.danger)
                                            .lineLimit(2)
                                    }
                                }

                                Spacer(minLength: 4)

                                Button {
                                    onRestart(server.id)
                                } label: {
                                    if isRestarting {
                                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                                    } else {
                                        Text(OrbitL10n.tr("Restart"))
                                            .font(.system(size: 10.5, weight: .medium))
                                    }
                                }
                                .controlSize(.small)
                                .disabled(isRestarting || server.state.lowercased() == "unavailable")
                            }
                            .padding(8)
                            .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(12)
        .frame(width: 330)
    }

    private func statusDotColor(for server: OrbitLspServerStatusItem) -> Color {
        if server.isReady { return palette.added }
        if server.isStarting { return palette.warning }
        if server.isError { return palette.danger }
        return palette.fgFaint
    }
}

private struct OrbitMacCodeEditorStatusBar: View {
    @Bindable var cursorState: OrbitCodeEditorCursorState
    let lineEnding: OrbitLineEnding
    let fileSizeBytes: UInt64
    let isWordWrapEnabled: Bool
    let errorCount: Int
    let warningCount: Int
    let lspServers: [OrbitLspServerStatusItem]
    @Binding var isLspServersPopoverPresented: Bool
    let isLoadingLspServers: Bool
    let restartingServerIds: Set<String>
    let fimMode: OrbitFimTriggerMode
    let lastFimLatencyMs: Int?
    let lastFimSource: String?
    let path: String
    let palette: OrbitPalette
    let onToggleDiagnostics: () -> Void
    let onToggleWordWrap: () -> Void
    let onOpenGoToLine: () -> Void
    let onRefreshLspServers: () -> Void
    let onRestartLspServer: (String) -> Void
    let onOpenFimSettings: () -> Void

    private var aggregateLspDotColor: Color {
        if lspServers.contains(where: \.isError) { return palette.danger }
        if lspServers.contains(where: \.isReady) { return palette.added }
        if lspServers.contains(where: \.isStarting) { return palette.warning }
        return palette.fgFaint
    }

    private var aggregateLspLabel: String {
        let ready = lspServers.filter(\.isReady)
        if let first = ready.first {
            return ready.count == 1 ? first.name : "LSP \(ready.count)"
        }
        if let err = lspServers.first(where: \.isError) {
            return "\(err.name) !"
        }
        return "LSP"
    }

    private var fimHelpText: String {
        var parts = ["FIM: \(fimMode.label)"]
        if let ms = lastFimLatencyMs {
            parts.append("\(ms) ms")
        }
        if let src = lastFimSource, !src.isEmpty {
            parts.append(src)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 9) {
            Button(action: onOpenGoToLine) {
                Text("Ln \(cursorState.line), Col \(cursorState.column)")
                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Go to Line (⌃G)"))

            if cursorState.selectedCharCount > 0 {
                Text("(\(cursorState.selectedCharCount) sel)")
                    .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgFaint)
            }

            if errorCount > 0 || warningCount > 0 {
                Button(action: onToggleDiagnostics) {
                    HStack(spacing: 5) {
                        if errorCount > 0 {
                            Label("\(errorCount)", systemImage: "xmark.circle.fill")
                                .foregroundStyle(palette.danger)
                        }
                        if warningCount > 0 {
                            Label("\(warningCount)", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(palette.warning)
                        }
                    }
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced).monospacedDigit())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Toggle LSP Diagnostics Drawer"))
            }

            // Clickable LSP Server Status Pill & Popover
            Button {
                isLspServersPopoverPresented.toggle()
                if isLspServersPopoverPresented {
                    onRefreshLspServers()
                }
            } label: {
                HStack(spacing: 4) {
                    Circle()
                        .fill(aggregateLspDotColor)
                        .frame(width: 5.5, height: 5.5)
                    Text(aggregateLspLabel)
                        .lineLimit(1)
                }
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("LSP Server Status & Restart"))
            .popover(isPresented: $isLspServersPopoverPresented, arrowEdge: .top) {
                OrbitMacLspServersPopoverView(
                    servers: lspServers,
                    isLoading: isLoadingLspServers,
                    restartingServerIds: restartingServerIds,
                    palette: palette,
                    onRefresh: onRefreshLspServers,
                    onRestart: onRestartLspServer
                )
            }

            Button(action: onToggleWordWrap) {
                Text(isWordWrapEnabled ? OrbitL10n.tr("Wrap") : OrbitL10n.tr("No Wrap"))
                    .font(.system(size: 10, weight: isWordWrapEnabled ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(isWordWrapEnabled ? palette.fgSecondary : palette.fgFaint)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Toggle Soft Word Wrap"))

            Text(lineEnding.rawValue)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgFaint)

            if fileSizeBytes > 0 {
                Text(OrbitCodeEditorLogic.formatByteCount(fileSizeBytes))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgFaint)
            }

            if fimMode != .off || lastFimLatencyMs != nil {
                Button(action: onOpenFimSettings) {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(fimMode != .off ? palette.added : palette.fgFaint)
                            .frame(width: 5, height: 5)
                        if let ms = lastFimLatencyMs {
                            Text("FIM \(ms)ms")
                        } else {
                            Text("FIM \(fimMode.label)")
                        }
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .help(fimHelpText)
            }

            Spacer(minLength: 4)

            Text(OrbitPathLogic.shortPath(path))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.fgFaint)
                .lineLimit(1)
                .truncationMode(.head)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(palette.drawer)
    }
}

// MARK: - ANSI Log Viewer Subview

private struct OrbitMacAnsiLogViewerView: View {
    let rawText: String
    let isDark: Bool
    let palette: OrbitPalette
    let fontSize: CGFloat
    @Binding var isTailFollowEnabled: Bool
    let onRefreshNow: () -> Void

    @State private var searchQuery: String = ""
    @State private var wrapLines: Bool = true
    @State private var parsedLines: [OrbitParsedAnsiLogLine] = []
    @State private var scrollToBottomNonce: UInt64 = 0

    private var filteredIndexedLines: [(index: Int, line: OrbitParsedAnsiLogLine)] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if needle.isEmpty {
            return parsedLines.enumerated().map { ($0.offset + 1, $0.element) }
        }
        return parsedLines.enumerated().compactMap { idx, item in
            item.plain.lowercased().contains(needle) ? (idx + 1, item) : nil
        }
    }

    var body: some View {
        let rows = filteredIndexedLines

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgFaint)
                    TextField(OrbitL10n.tr("Filter log lines…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                    if !searchQuery.isEmpty {
                        Text("\(rows.count)")
                            .font(.system(size: 10, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.fgFaint)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .frame(maxWidth: 260)

                Spacer()

                Toggle(OrbitL10n.tr("Wrap"), isOn: $wrapLines)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))

                Button {
                    isTailFollowEnabled.toggle()
                    if isTailFollowEnabled {
                        scrollToBottomNonce &+= 1
                        onRefreshNow()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(isTailFollowEnabled ? palette.added : palette.fgFaint)
                            .frame(width: 6, height: 6)
                        Text(OrbitL10n.tr("Tail Follow"))
                            .font(.system(size: 11, weight: isTailFollowEnabled ? .semibold : .medium))
                    }
                    .foregroundStyle(isTailFollowEnabled ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        isTailFollowEnabled ? palette.added.opacity(0.14) : palette.subtleFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)

                Button {
                    scrollToBottomNonce &+= 1
                } label: {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Jump to Bottom"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollViewReader { proxy in
                ScrollView(wrapLines ? [.vertical] : [.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows, id: \.index) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text("\(entry.index)")
                                    .font(.system(size: max(9.5, fontSize - 2), design: .monospaced).monospacedDigit())
                                    .foregroundStyle(palette.fgFaint)
                                    .frame(minWidth: 34, alignment: .trailing)

                                Text(attributedAnsiLine(entry.line))
                                    .font(.system(size: fontSize, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: !wrapLines, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1)
                            .id(entry.index)
                        }
                        Color.clear.frame(height: 1).id("ansi-log-bottom")
                    }
                    .padding(.vertical, 8)
                }
                .background(palette.code)
                .onChange(of: scrollToBottomNonce) { _, _ in
                    proxy.scrollTo("ansi-log-bottom", anchor: .bottom)
                }
                .onChange(of: parsedLines) { _, _ in
                    if isTailFollowEnabled {
                        proxy.scrollTo("ansi-log-bottom", anchor: .bottom)
                    }
                }
            }
        }
        .task(id: rawText) {
            let textSnapshot = rawText
            let parsed = await Task.detached(priority: .utility) {
                OrbitAnsiParser.parseLogLines(textSnapshot)
            }.value
            if !Task.isCancelled {
                parsedLines = parsed
            }
        }
    }

    private func attributedAnsiLine(_ line: OrbitParsedAnsiLogLine) -> AttributedString {
        guard let spans = line.spans, !spans.isEmpty else {
            var plain = AttributedString(line.plain.isEmpty ? " " : line.plain)
            plain.swiftUI.foregroundColor = palette.fgPrimary
            return plain
        }
        var out = AttributedString()
        for span in spans where !span.text.isEmpty {
            var piece = AttributedString(span.text)
            if let style = span.style {
                if let fg = style.fg {
                    let hex = OrbitAnsiParser.resolveColorHex(fg, isDark: isDark)
                    piece.swiftUI.foregroundColor = Color(hex: hex).opacity(style.dim ? 0.6 : 1.0)
                } else {
                    piece.swiftUI.foregroundColor = style.dim ? palette.fgMuted : palette.fgPrimary
                }
                if let bg = style.bg {
                    let hex = OrbitAnsiParser.resolveColorHex(bg, isDark: isDark)
                    piece.swiftUI.backgroundColor = Color(hex: hex).opacity(0.32)
                }
                if style.bold && style.italic {
                    piece.swiftUI.font = .system(size: fontSize, weight: .bold, design: .monospaced).italic()
                } else if style.bold {
                    piece.swiftUI.font = .system(size: fontSize, weight: .bold, design: .monospaced)
                } else if style.italic {
                    piece.swiftUI.font = .system(size: fontSize, weight: .regular, design: .monospaced).italic()
                }
                if style.underline {
                    piece.swiftUI.underlineStyle = .single
                }
                if style.strike {
                    piece.swiftUI.strikethroughStyle = .single
                }
            } else {
                piece.swiftUI.foregroundColor = palette.fgPrimary
            }
            out.append(piece)
        }
        return out
    }
}

// MARK: - FIM Settings Popover

private struct OrbitMacFimSettingsPopoverView: View {
    @Binding var settings: OrbitFimSettingsModel
    let lastLatencyMs: Int?
    let lastSource: String?
    let isSaving: Bool
    let palette: OrbitPalette
    let onSave: (OrbitFimSettingsModel) -> Void

    @State private var showAdvanced: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("FIM Inline Autocomplete"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if let source = lastSource, !source.isEmpty {
                    Text(source)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
                if let ms = lastLatencyMs {
                    Text("\(ms)ms")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.subtleFill, in: Capsule())
                }
            }

            Toggle(
                OrbitL10n.tr("Enable FIM Autocomplete"),
                isOn: Binding(
                    get: { settings.isEnabled },
                    set: { enabled in
                        settings.mode = enabled ? (settings.mode == .off ? .subtle : settings.mode) : .off
                    }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 11.5, weight: .medium))

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Trigger Mode"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                Picker("", selection: $settings.mode) {
                    ForEach(OrbitFimTriggerMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: settings.mode) { _, nextMode in
                    if nextMode != .off {
                        settings.debounceMs = nextMode.defaultDebounceMs
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(OrbitL10n.tr("Endpoint URL"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                TextField("http://127.0.0.1:11434/api/generate", text: $settings.endpointUrl)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
                let trimmedUrl = settings.endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedUrl.isEmpty && !trimmedUrl.hasPrefix("http://") && !trimmedUrl.hasPrefix("https://") {
                    Text(OrbitL10n.tr("Endpoint must start with http:// or https://"))
                        .font(.system(size: 10))
                        .foregroundStyle(palette.warning)
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Model"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField("qwen2.5-coder:7b", text: $settings.model)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(OrbitL10n.tr("Debounce (ms)"))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                    TextField("350", value: $settings.debounceMs, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(width: 72)
                }
            }

            DisclosureGroup(OrbitL10n.tr("Advanced"), isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(OrbitL10n.tr("API Key Env Var"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        TextField("ORBIT_FIM_API_KEY", text: $settings.apiKeyEnv)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(OrbitL10n.tr("Max Tokens"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            TextField("128", value: $settings.maxTokens, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(OrbitL10n.tr("Timeout (ms)"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            TextField("1800", value: $settings.timeoutMs, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                        }
                    }
                    Toggle(OrbitL10n.tr("Allow Fast CLI Fallback"), isOn: $settings.allowFastCliFallback)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.system(size: 11.5))
                }
                .padding(.top, 6)
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.fgSecondary)

            HStack {
                Text(OrbitL10n.tr("Tab accept · ⌘→ word · Esc dismiss"))
                    .font(.system(size: 10))
                    .foregroundStyle(palette.fgFaint)
                Spacer()
                Button {
                    onSave(settings)
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(OrbitL10n.tr("Save"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isSaving)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

// MARK: - Inline AI Edit Diff Line Model

private struct OrbitInlineEditDiffRow: Identifiable, Equatable {
    enum Kind {
        case context
        case removed
        case added
    }
    let id: Int
    let kind: Kind
    let text: String

    static func compute(original: String, proposed: String) -> [OrbitInlineEditDiffRow] {
        let oldLines = original.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = proposed.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var prefixCount = 0
        while prefixCount < oldLines.count && prefixCount < newLines.count && oldLines[prefixCount] == newLines[prefixCount] {
            prefixCount += 1
        }
        var oldEnd = oldLines.count
        var newEnd = newLines.count
        while oldEnd > prefixCount && newEnd > prefixCount && oldLines[oldEnd - 1] == newLines[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        var rows: [OrbitInlineEditDiffRow] = []
        var nextId = 0
        for i in 0..<prefixCount {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .context, text: oldLines[i]))
            nextId += 1
        }
        for i in prefixCount..<oldEnd {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .removed, text: oldLines[i]))
            nextId += 1
        }
        for i in prefixCount..<newEnd {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .added, text: newLines[i]))
            nextId += 1
        }
        for i in oldEnd..<oldLines.count {
            rows.append(OrbitInlineEditDiffRow(id: nextId, kind: .context, text: oldLines[i]))
            nextId += 1
        }
        return rows
    }
}

// MARK: - Responsive Header Measurement & Markdown View Mode

private struct OrbitEditorHeaderWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 560
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

private enum OrbitMarkdownViewMode: String, CaseIterable, Equatable {
    case preview
    case split
    case source
    case edit

    var label: String {
        switch self {
        case .preview: return OrbitL10n.tr("Preview")
        case .split: return OrbitL10n.tr("Split")
        case .source: return OrbitL10n.tr("Source")
        case .edit: return OrbitL10n.tr("Edit")
        }
    }
}

// MARK: - Main Rich Multi-Modality File Viewer & Interactive Code Editor View

public struct OrbitMacCodeEditorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let path: String
    public var focusLine: Int?
    public var focusEndLine: Int?
    public var focusColumn: Int?
    public var focusNonce: UInt64

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Core buffer & editing state
    @State private var loadedFile: FfiWorkspaceFile? = nil
    @State private var documentBox = OrbitCodeEditorDocumentBox()
    @State private var externalDocumentVersion: Int = 0
    @State private var cursorState = OrbitCodeEditorCursorState()
    @State private var loadedEtag: String?
    @State private var hydratedFileSignature: String = ""
    @State private var detectedLineEnding: OrbitLineEnding = .lf
    @State private var isDirty: Bool = false
    @State private var isSaving: Bool = false
    @State private var isEditingMode: Bool = true
    @State private var markdownViewMode: OrbitMarkdownViewMode = .preview
    @State private var conflictBanner: String?
    @State private var cursorRequest: OrbitCodeEditorCursorRequest?
    @State private var findBarRequestNonce: UInt64 = 0
    @State private var activeFocusRange: ClosedRange<Int>? = nil
    @State private var lastHandledFocusSignature: String = ""
    @State private var headerWidth: CGFloat = 560

    // Syntax highlighting & Markdown preview cache + Markdown Find bar
    @State private var highlightedLines: [FfiHighlightedLine] = []
    @State private var highlightRevision: UInt64 = 0
    @State private var markdownBlocks: [FfiRichBlock] = []
    @State private var markdownRouter = OrbitMacStageActionRouter()
    @State private var isMarkdownFindBarOpen: Bool = false
    @State private var markdownFindQuery: String = ""
    @FocusState private var markdownFindFieldFocused: Bool

    // Go-to-Line (`⌃G`) & Document Symbol Outline (`⌘⇧O`)
    @State private var isGoToLineOpen: Bool = false
    @State private var goToLineDraft: String = ""
    @FocusState private var goToLineFieldFocused: Bool
    @State private var isSymbolOutlineOpen: Bool = false
    @State private var symbolOutlineQuery: String = ""
    @State private var symbolOutlineItems: [OrbitDocumentSymbolItem] = []
    @State private var symbolOutlineIsFromLsp: Bool = false
    @State private var isLoadingSymbols: Bool = false
    @FocusState private var symbolOutlineFieldFocused: Bool

    // Multi-modality asset state (Image / PDF / AVKit / ANSI Log)
    @State private var resolvedMediaURL: URL? = nil
    @State private var loadedImage: NSImage? = nil
    @State private var imageZoom: CGFloat = 1.0
    @State private var loadedPDF: PDFDocument? = nil
    @State private var pdfCurrentPage: Int = 1
    @State private var pdfPageCount: Int = 0
    @State private var pdfNavToken: Int = 0
    @State private var pdfNavDelta: Int = 0
    @State private var avPlayer: AVPlayer? = nil
    @State private var avPlaybackSeconds: Double = 0
    @State private var avTimeObserver: Any? = nil
    @State private var mediaLoadError: String? = nil
    @State private var isLoadingMedia: Bool = false
    @State private var isAnsiTailFollow: Bool = false
    @State private var ansiTailTask: Task<Void, Never>? = nil

    // Full Interactive LSP state (Diagnostics, Hover, Def, Refs, Completions, Rename, Format, Code Actions, Servers)
    @State private var diagnostics: [OrbitEditorDiagnostic] = []
    @State private var isDiagnosticsDrawerOpen: Bool = false
    @State private var diagnosticsSeverityFilter: String = "all"
    @State private var gutterDiagnosticPopover: (line: Int, items: [OrbitEditorDiagnostic])? = nil
    @State private var lspHoverResult: OrbitLspHoverResult? = nil
    @State private var lspDefinitions: [OrbitLspLocationResult] = []
    @State private var lspReferences: [OrbitLspLocationResult] = []
    @State private var isReferencesOverlayOpen: Bool = false
    @State private var lspCompletions: [OrbitLspCompletionResult] = []
    @State private var isCompletionsOverlayOpen: Bool = false
    @State private var lspCodeActions: [OrbitLspCodeActionItem] = []
    @State private var isCodeActionsOpen: Bool = false
    @State private var isApplyingCodeAction: Bool = false
    @State private var lspServers: [OrbitLspServerStatusItem] = []
    @State private var isLspServersPopoverPresented: Bool = false
    @State private var isLoadingLspServers: Bool = false
    @State private var restartingServerIds: Set<String> = []
    @State private var isRenameSheetPresented: Bool = false
    @State private var renameSymbolDraft: String = ""
    @State private var renameTargetLine: UInt32 = 1
    @State private var renameTargetCol: UInt32 = 1
    @State private var isLspBusy: Bool = false

    // Inline AI Edit state (`⌘⇧E`)
    @State private var isInlineAiEditOpen: Bool = false
    @State private var inlineAiInstruction: String = ""
    @State private var inlineAiStartLine: Int = 1
    @State private var inlineAiEndLine: Int = 1
    @State private var inlineAiOriginalCode: String = ""
    @State private var inlineAiProposedCode: String? = nil
    @State private var isInlineAiRunning: Bool = false
    @FocusState private var inlineAiInputFocused: Bool

    // FIM Ghost Text & Settings state
    @State private var fimSettings = OrbitFimSettingsModel()
    @State private var isFimSettingsPresented: Bool = false
    @State private var isSavingFimSettings: Bool = false
    @State private var fimGhostText: String? = nil
    @State private var fimGhostAnchorOffset: Int? = nil
    @State private var preserveFimGhostOnNextEdit: Bool = false
    @State private var lastFimTelemetry: OrbitFimTelemetry? = nil

    // Background Tasks (all cancelled cleanly on path switch & disappear)
    @State private var diagnosticsTask: Task<Void, Never>? = nil
    @State private var fimTask: Task<Void, Never>? = nil
    @State private var saveTask: Task<Void, Never>? = nil
    @State private var highlightTask: Task<Void, Never>? = nil
    @State private var draftSyncTask: Task<Void, Never>? = nil
    @State private var lspActionTask: Task<Void, Never>? = nil
    @State private var inlineAiTask: Task<Void, Never>? = nil
    @State private var focusClearTask: Task<Void, Never>? = nil
    @State private var symbolOutlineTask: Task<Void, Never>? = nil
    @State private var lspServersTask: Task<Void, Never>? = nil
    @State private var markdownPreviewRefreshTask: Task<Void, Never>? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        path: String,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        focusNonce: UInt64 = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.path = path
        self.focusLine = focusLine
        self.focusEndLine = focusEndLine
        self.focusColumn = focusColumn
        self.focusNonce = focusNonce
    }

    private var activeHostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var isLocalHost: Bool {
        store.fleet.activeHost?.isLocal ?? true
    }

    private var isActiveFileTab: Bool {
        store.sidePanel.activeTab?.kind == .fileViewer && store.sidePanel.activeTab?.targetId == path
    }

    private var draftKey: String {
        "\(activeHostId)::\(store.activeCwd)::\(path)"
    }

    private var filePreviewCacheKey: String {
        OrbitMacAppStore.filePreviewCacheKey(hostId: activeHostId, cwd: store.activeCwd, path: path)
    }

    private var matchingTab: OrbitSidePanelTab? {
        if let active = store.sidePanel.activeTab, active.kind == .fileViewer, active.targetId == path {
            return active
        }
        return store.sidePanel.tabs.first(where: { $0.kind == .fileViewer && $0.targetId == path })
    }

    private var effectiveFocusTarget: (line: Int, endLine: Int, col: Int, nonce: UInt64)? {
        if let explicitLine = focusLine, explicitLine > 0 {
            return (explicitLine, max(explicitLine, focusEndLine ?? explicitLine), max(1, focusColumn ?? 1), focusNonce)
        }
        if let tab = matchingTab, let tabLine = tab.focusLine, tabLine > 0 {
            return (tabLine, max(tabLine, tab.focusEndLine ?? tabLine), max(1, tab.focusColumn ?? 1), tab.focusNonce)
        }
        return nil
    }

    private var activeFile: FfiWorkspaceFile? {
        if let loadedFile, loadedFile.path == path {
            return loadedFile
        }
        if let cached = store.ui.filePreviewsByKey[filePreviewCacheKey], cached.path == path {
            return cached
        }
        if let preview = store.activeFilePreview, preview.path == path {
            return preview
        }
        return nil
    }

    private var modality: OrbitFileViewerModality {
        OrbitCodeEditorLogic.classifyModality(path: path, file: activeFile)
    }

    private var isCodeCanvasVisible: Bool {
        switch modality {
        case .code:
            return true
        case .markdown:
            return markdownViewMode != .preview
        case .ansiLog:
            return isEditingMode
        default:
            return false
        }
    }

    private var isCurrentBufferEditable: Bool {
        guard activeFile?.writable == true else { return false }
        switch modality {
        case .markdown:
            return markdownViewMode == .edit || markdownViewMode == .split
        case .code, .ansiLog:
            return isEditingMode
        default:
            return false
        }
    }

    private var isFileInGitDiff: Bool {
        guard let review = store.activeGitReview else { return false }
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        return review.changedFiles.contains(where: { $0.path.replacingOccurrences(of: "\\", with: "/") == normalized })
    }

    private var gitMarkersByLine: [Int: OrbitGutterGitMarker] {
        OrbitCodeEditorLogic.extractGitGutterMarkers(path: path, review: store.activeGitReview)
    }

    private var errorCount: Int {
        diagnostics.filter(\.isError).count
    }

    private var warningCount: Int {
        diagnostics.filter(\.isWarning).count
    }

    private var effectiveFimLatencyMs: Int? {
        store.workbench.lastFimLatencyMs ?? lastFimTelemetry?.latencyMs
    }

    private var effectiveFimSource: String? {
        store.workbench.lastFimSource ?? lastFimTelemetry?.source
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let file = activeFile
        let currentModality = modality

        VStack(spacing: 0) {
            editorHeader(file: file, modality: currentModality, palette: palette)
            OrbitMacHairline()

            if let conflictBanner {
                conflictBannerStrip(message: conflictBanner, palette: palette)
                OrbitMacHairline()
            }

            if isInlineAiEditOpen {
                inlineAiEditBar(palette: palette)
                OrbitMacHairline()
            }

            ZStack(alignment: .topTrailing) {
                mainViewport(file: file, modality: currentModality, palette: palette)

                OrbitLiquidGlassGroup(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 8) {
                        if isGoToLineOpen {
                            goToLineFloatingBar(palette: palette)
                        }
                        if isSymbolOutlineOpen {
                            symbolOutlineOverlayCard(palette: palette)
                        }
                        if isCodeActionsOpen {
                            lspCodeActionsOverlayCard(palette: palette)
                        }
                        if let hover = lspHoverResult {
                            lspHoverOverlayCard(hover: hover, palette: palette)
                        }
                        if lspDefinitions.count > 1 {
                            lspDefinitionsPickerCard(locations: lspDefinitions, palette: palette)
                        }
                        if isCompletionsOverlayOpen && !lspCompletions.isEmpty {
                            lspCompletionsOverlayCard(items: lspCompletions, palette: palette)
                        }
                        if let gutterDiag = gutterDiagnosticPopover {
                            gutterDiagnosticOverlayCard(line: gutterDiag.line, items: gutterDiag.items, palette: palette)
                        }
                        if let ghost = fimGhostText, ghost.contains("\n") {
                            multilineFimHintCard(ghost: ghost, palette: palette)
                        }
                    }
                    .padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isReferencesOverlayOpen {
                OrbitMacHairline()
                lspReferencesDrawer(palette: palette)
            }

            if isDiagnosticsDrawerOpen && !diagnostics.isEmpty {
                OrbitMacHairline()
                lspDiagnosticsDrawer(palette: palette)
            }

            if currentModality == .code || currentModality == .markdown || currentModality == .ansiLog {
                OrbitMacHairline()
                OrbitMacCodeEditorStatusBar(
                    cursorState: cursorState,
                    lineEnding: detectedLineEnding,
                    fileSizeBytes: file?.sizeBytes ?? UInt64(documentBox.text.utf8.count),
                    isWordWrapEnabled: preferences.editorWordWrap,
                    errorCount: errorCount,
                    warningCount: warningCount,
                    lspServers: lspServers,
                    isLspServersPopoverPresented: $isLspServersPopoverPresented,
                    isLoadingLspServers: isLoadingLspServers,
                    restartingServerIds: restartingServerIds,
                    fimMode: fimSettings.mode,
                    lastFimLatencyMs: effectiveFimLatencyMs,
                    lastFimSource: effectiveFimSource,
                    path: path,
                    palette: palette,
                    onToggleDiagnostics: {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            isDiagnosticsDrawerOpen.toggle()
                        }
                    },
                    onToggleWordWrap: {
                        preferences.editorWordWrap.toggle()
                    },
                    onOpenGoToLine: {
                        openGoToLineBar()
                    },
                    onRefreshLspServers: {
                        refreshLspServers()
                    },
                    onRestartLspServer: { serverId in
                        restartLspServer(serverId: serverId)
                    },
                    onOpenFimSettings: {
                        isFimSettingsPresented = true
                        loadFimSettingsFromHost()
                    }
                )
            }
        }
        .background(palette.drawer)
        .sheet(isPresented: $isRenameSheetPresented) {
            renameSymbolSheet(palette: palette)
        }
        .task(id: path) {
            await initializeForCurrentPath()
        }
        .onChange(of: store.ui.filePreviewsByKey[filePreviewCacheKey]) { _, updated in
            if let updated, updated.path == path {
                loadedFile = updated
                hydrateFromLoadedFile(force: false)
            }
        }
        .onChange(of: matchingTab?.focusNonce) { _, _ in
            applyPendingFocusTargetIfNeeded()
        }
        .onChange(of: focusNonce) { _, _ in
            applyPendingFocusTargetIfNeeded()
        }
        .onChange(of: store.workbench.editorSaveFileNonce) { _, _ in
            guard isActiveFileTab else { return }
            saveFile(forceOverwrite: false)
        }
        .onChange(of: store.workbench.editorToggleEditNonce) { _, _ in
            guard isActiveFileTab else { return }
            toggleEditModeFromShortcut()
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard isActiveFileTab else { return }
            handleInspectorFindShortcut()
        }
        .onChange(of: store.ui.staleFileKeys.contains(draftKey)) { _, isStale in
            if isStale && !isDirty {
                silentlyRevalidateIfClean()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            silentlyRevalidateIfClean()
        }
        .onChange(of: isAnsiTailFollow) { _, enabled in
            updateAnsiTailPolling(enabled: enabled)
        }
        .onDisappear {
            flushDirtyDraftImmediatelyIfNeeded()
            cancelAllTasks()
            teardownAVPlayer()
        }
    }

    // MARK: - Responsive Header Toolbar & Clickable Path Breadcrumbs

    @ViewBuilder
    private func editorHeader(
        file: FfiWorkspaceFile?,
        modality: OrbitFileViewerModality,
        palette: OrbitPalette
    ) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: path, isDirectory: false)
        let supportsTextEditing = (modality == .code || modality == .markdown || modality == .ansiLog) && (file?.writable == true)
        let isCompactHeader = headerWidth < 460
        let isVeryCompactHeader = headerWidth < 365

        HStack(spacing: isCompactHeader ? 5 : 7) {
            Image(systemName: iconInfo.symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(iconInfo.tone.color(in: palette))

            clickablePathBreadcrumbs(
                isCompact: isCompactHeader,
                isVeryCompact: isVeryCompactHeader,
                palette: palette
            )
            .layoutPriority(2)

            if isDirty {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Unsaved changes"))
            }

            if !isCompactHeader, let lang = file?.language, !lang.isEmpty {
                Text(lang)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
            }

            if !isVeryCompactHeader, let focus = effectiveFocusTarget {
                Button {
                    applyFocusTarget(line: focus.line, endLine: focus.endLine, col: focus.col)
                } label: {
                    Text(focus.line == focus.endLine ? "L\(focus.line)" : "L\(focus.line)–\(focus.endLine)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSky.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Jump to focused line"))
            }

            Spacer(minLength: 4)

            // View / Split / Source / Edit Mode Control (`⌘E`)
            if modality == .markdown || modality == .ansiLog || modality == .code {
                modeToggleControl(
                    modality: modality,
                    writable: file?.writable == true,
                    isCompact: isCompactHeader,
                    palette: palette
                )
            }

            if !isCompactHeader {
                if isFileInGitDiff {
                    headerIconButton(systemImage: "arrow.left.arrow.right", help: OrbitL10n.tr("View Git Diff"), palette: palette) {
                        store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: path)
                    }
                }

                if modality == .code || modality == .markdown {
                    headerIconButton(
                        systemImage: "list.bullet.indent",
                        help: OrbitL10n.tr("Document Symbols (⌘⇧O)"),
                        tint: isSymbolOutlineOpen ? palette.fgPrimary : nil,
                        palette: palette
                    ) {
                        openSymbolOutline()
                    }
                }

                if isCodeCanvasVisible {
                    if supportsTextEditing {
                        headerIconButton(
                            systemImage: "sparkles.rectangle.stack",
                            help: OrbitL10n.tr("Inline AI Edit (⌘⇧E)"),
                            tint: isInlineAiEditOpen ? palette.accentSky : nil,
                            palette: palette
                        ) {
                            openInlineAiEdit()
                        }
                    }

                    lspActionsMenu(palette: palette)

                    // FIM Settings Popover Button
                    Button {
                        isFimSettingsPresented.toggle()
                        if isFimSettingsPresented {
                            loadFimSettingsFromHost()
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(fimSettings.isEnabled ? palette.added : palette.fgFaint.opacity(0.6))
                                .frame(width: 5.5, height: 5.5)
                            Text("FIM")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        }
                        .foregroundStyle(fimSettings.isEnabled ? palette.fgPrimary : palette.fgMuted)
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("FIM Autocomplete Settings"))
                    .popover(isPresented: $isFimSettingsPresented, arrowEdge: .bottom) {
                        OrbitMacFimSettingsPopoverView(
                            settings: $fimSettings,
                            lastLatencyMs: effectiveFimLatencyMs,
                            lastSource: effectiveFimSource,
                            isSaving: isSavingFimSettings,
                            palette: palette,
                            onSave: { next in saveFimSettings(next) }
                        )
                    }
                }
            }

            if supportsTextEditing && (!isCompactHeader || isDirty) {
                if isCompactHeader {
                    Button {
                        saveFile(forceOverwrite: false)
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isDirty ? palette.onPrimary : palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .background(
                                isDirty ? palette.primary : palette.subtleFill,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!isDirty || isSaving)
                    .help(OrbitL10n.tr("Save (⌘S)"))
                } else {
                    OrbitMacPillButton(
                        title: isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"),
                        systemImage: "square.and.arrow.down",
                        isProminent: isDirty
                    ) {
                        saveFile(forceOverwrite: false)
                    }
                    .disabled(!isDirty || isSaving)
                }
            }

            moreActionsMenu(
                file: file,
                isCompactHeader: isCompactHeader,
                supportsTextEditing: supportsTextEditing,
                palette: palette
            )
            .popover(
                isPresented: Binding(
                    get: { isCompactHeader && isFimSettingsPresented },
                    set: { next in if !next { isFimSettingsPresented = false } }
                ),
                arrowEdge: .bottom
            ) {
                OrbitMacFimSettingsPopoverView(
                    settings: $fimSettings,
                    lastLatencyMs: effectiveFimLatencyMs,
                    lastSource: effectiveFimSource,
                    isSaving: isSavingFimSettings,
                    palette: palette,
                    onSave: { next in saveFimSettings(next) }
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.drawer)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: OrbitEditorHeaderWidthPreferenceKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(OrbitEditorHeaderWidthPreferenceKey.self) { nextWidth in
            if abs(headerWidth - nextWidth) > 2 {
                headerWidth = nextWidth
            }
        }
    }

    @ViewBuilder
    private func clickablePathBreadcrumbs(
        isCompact: Bool,
        isVeryCompact: Bool,
        palette: OrbitPalette
    ) -> some View {
        let segments = OrbitCodeEditorLogic.breadcrumbSegments(for: path)
        let dirSegments = segments.filter(\.isDirectory)
        let fileName = segments.last?.name ?? OrbitPathLogic.basename(path)

        HStack(spacing: 3) {
            if !dirSegments.isEmpty {
                if isVeryCompact {
                    // Ultra-compact: single clickable folder menu for all parent folders so filename stays uncrushed.
                    ancestorFolderOverflowMenu(ancestors: dirSegments, palette: palette)
                    breadcrumbSeparator(palette: palette)
                } else if isCompact || dirSegments.count > 2 {
                    let hiddenAncestors = Array(dirSegments.dropLast())
                    if !hiddenAncestors.isEmpty {
                        ancestorFolderOverflowMenu(ancestors: hiddenAncestors, palette: palette)
                        breadcrumbSeparator(palette: palette)
                    }
                    if let immediateParent = dirSegments.last {
                        breadcrumbFolderButton(segment: immediateParent, palette: palette)
                        breadcrumbSeparator(palette: palette)
                    }
                } else {
                    ForEach(dirSegments) { segment in
                        breadcrumbFolderButton(segment: segment, palette: palette)
                        breadcrumbSeparator(palette: palette)
                    }
                }
            }

            Text(fileName.isEmpty ? path : fileName)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(3)
        }
        .frame(minWidth: 72, alignment: .leading)
    }

    private func breadcrumbFolderButton(segment: OrbitPathBreadcrumbSegment, palette: OrbitPalette) -> some View {
        Button {
            revealDirectoryInFilesExplorer(segment.fullPath)
        } label: {
            Text(segment.name)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.fmt("Reveal %@ in Files", segment.fullPath))
    }

    private func ancestorFolderOverflowMenu(ancestors: [OrbitPathBreadcrumbSegment], palette: OrbitPalette) -> some View {
        Menu {
            ForEach(ancestors) { segment in
                Button {
                    revealDirectoryInFilesExplorer(segment.fullPath)
                } label: {
                    Label(segment.fullPath, systemImage: "folder")
                }
            }
        } label: {
            Text("…")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 3)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("Reveal Parent Folder in Files"))
    }

    private func breadcrumbSeparator(palette: OrbitPalette) -> some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 7.5, weight: .semibold))
            .foregroundStyle(palette.fgFaint)
    }

    private func revealDirectoryInFilesExplorer(_ folderPath: String) {
        store.workbench.filesRevealDirectoryPath = folderPath
        store.openInspectorTab(.files, title: OrbitL10n.tr("Files"))
    }

    @ViewBuilder
    private func modeToggleControl(
        modality: OrbitFileViewerModality,
        writable: Bool,
        isCompact: Bool,
        palette: OrbitPalette
    ) -> some View {
        if modality == .markdown {
            let modes: [OrbitMarkdownViewMode] = writable
                ? [.preview, .split, .source, .edit]
                : [.preview, .source]

            if isCompact {
                Menu {
                    ForEach(modes, id: \.self) { mode in
                        Button {
                            setMarkdownViewMode(mode)
                        } label: {
                            if markdownViewMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Text(mode.label)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(markdownViewMode.label)
                            .font(.system(size: 10.5, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Switch Markdown Mode (⌘E)"))
            } else {
                HStack(spacing: 2) {
                    ForEach(modes, id: \.self) { mode in
                        modePillButton(title: mode.label, selected: markdownViewMode == mode, palette: palette) {
                            setMarkdownViewMode(mode)
                        }
                    }
                }
                .padding(2)
                .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .help(OrbitL10n.tr("Markdown View Mode (⌘E)"))
            }
        } else {
            let previewLabel: String = (modality == .ansiLog) ? OrbitL10n.tr("Log") : OrbitL10n.tr("View")
            let editLabel = OrbitL10n.tr("Edit")

            HStack(spacing: 2) {
                modePillButton(title: previewLabel, selected: !isEditingMode, palette: palette) {
                    setEditingMode(false)
                }
                if writable {
                    modePillButton(title: editLabel, selected: isEditingMode, palette: palette) {
                        setEditingMode(true)
                    }
                }
            }
            .padding(2)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .help(OrbitL10n.tr("Toggle View / Edit (⌘E)"))
        }
    }

    private func modePillButton(
        title: String,
        selected: Bool,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(
                    selected ? palette.elevated : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func lspActionsMenu(palette: OrbitPalette) -> some View {
        Menu {
            Button {
                triggerLspCodeActions(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Quick Fix / Refactor… (⌘.)"), systemImage: "lightbulb")
            }
            Button {
                openSymbolOutline()
            } label: {
                Label(OrbitL10n.tr("Document Symbols… (⌘⇧O)"), systemImage: "list.bullet.indent")
            }
            Button {
                refreshDiagnostics()
                isDiagnosticsDrawerOpen = true
            } label: {
                Label(
                    diagnostics.isEmpty
                        ? OrbitL10n.tr("Refresh Diagnostics")
                        : OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count),
                    systemImage: "stethoscope"
                )
            }
            Button {
                isLspServersPopoverPresented = true
                refreshLspServers()
            } label: {
                Label(OrbitL10n.tr("LSP Server Status…"), systemImage: "server.rack")
            }
            Divider()
            Button {
                triggerLspHover(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Hover Documentation (⌘I)"), systemImage: "info.circle")
            }
            Button {
                triggerLspDefinition(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Go to Definition (F12)"), systemImage: "arrow.turn.down.right")
            }
            Button {
                triggerLspReferences(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Find References (⇧F12)"), systemImage: "point.3.connected.trianglepath.dotted")
            }
            Button {
                triggerLspCompletions(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Code Completions (⌃Space)"), systemImage: "text.badge.star")
            }
            Divider()
            Button {
                beginLspRename(line: cursorState.line, col: cursorState.column)
            } label: {
                Label(OrbitL10n.tr("Rename Symbol… (F2)"), systemImage: "pencil.line")
            }
            Button {
                triggerLspFormat()
            } label: {
                Label(OrbitL10n.tr("Format Document (⇧⌥F)"), systemImage: "text.alignleft")
            }
        } label: {
            HStack(spacing: 4) {
                if isLspBusy {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                } else {
                    Image(systemName: "stethoscope")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text("LSP")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                if errorCount > 0 {
                    Text("\(errorCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.danger)
                } else if warningCount > 0 {
                    Text("\(warningCount)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.warning)
                }
            }
            .foregroundStyle(palette.fgSecondary)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("LSP Actions"))
    }

    @ViewBuilder
    private func moreActionsMenu(
        file: FfiWorkspaceFile?,
        isCompactHeader: Bool,
        supportsTextEditing: Bool,
        palette: OrbitPalette
    ) -> some View {
        Menu {
            if isCompactHeader {
                if isFileInGitDiff {
                    Button {
                        store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: path)
                    } label: {
                        Label(OrbitL10n.tr("View Git Diff"), systemImage: "arrow.left.arrow.right")
                    }
                }
                if supportsTextEditing && isCodeCanvasVisible {
                    Button {
                        openInlineAiEdit()
                    } label: {
                        Label(OrbitL10n.tr("Inline AI Edit (⌘⇧E)"), systemImage: "sparkles.rectangle.stack")
                    }
                }
                if isCodeCanvasVisible {
                    Button {
                        triggerLspCodeActions(line: cursorState.line, col: cursorState.column)
                    } label: {
                        Label(OrbitL10n.tr("Quick Fix / Refactor… (⌘.)"), systemImage: "lightbulb")
                    }
                    Button {
                        isLspServersPopoverPresented = true
                        refreshLspServers()
                    } label: {
                        Label(OrbitL10n.tr("LSP Server Status…"), systemImage: "stethoscope")
                    }
                    Button {
                        isFimSettingsPresented = true
                        loadFimSettingsFromHost()
                    } label: {
                        Label(OrbitL10n.tr("FIM Autocomplete Settings…"), systemImage: "wand.and.stars")
                    }
                }
                Divider()
            }

            if modality == .code || modality == .markdown || modality == .ansiLog {
                Button {
                    openGoToLineBar()
                } label: {
                    Label(OrbitL10n.tr("Go to Line… (⌃G)"), systemImage: "arrow.right.to.line")
                }
                if modality == .code || modality == .markdown {
                    Button {
                        openSymbolOutline()
                    } label: {
                        Label(OrbitL10n.tr("Document Symbols… (⌘⇧O)"), systemImage: "list.bullet.indent")
                    }
                }
                Button {
                    preferences.editorWordWrap.toggle()
                } label: {
                    Label(
                        preferences.editorWordWrap ? OrbitL10n.tr("Disable Word Wrap") : OrbitL10n.tr("Enable Word Wrap"),
                        systemImage: preferences.editorWordWrap ? "checkmark.circle" : "text.word.spacing"
                    )
                }
                Divider()
            }

            Button {
                askSideQuestionAboutFile()
            } label: {
                Label(
                    cursorState.selectedCharCount > 0
                        ? OrbitL10n.tr("Ask /btw About Selection")
                        : OrbitL10n.tr("Ask /btw About File"),
                    systemImage: "bubble.left.and.text.bubble.right"
                )
            }
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(path, forType: .string)
                store.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
            } label: {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }
            if modality == .code || modality == .markdown || modality == .ansiLog {
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(documentBox.text, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied file content"), style: .info)
                } label: {
                    Label(OrbitL10n.tr("Copy File Content"), systemImage: "doc.on.clipboard")
                }
                Button {
                    requestFimCompletion(manual: true)
                } label: {
                    Label(OrbitL10n.tr("Trigger Inline FIM Completion"), systemImage: "sparkles")
                }
            }
            Divider()
            Button {
                saveFileAsWithPanel()
            } label: {
                Label(OrbitL10n.tr("Save As…"), systemImage: "square.and.arrow.down.on.square")
            }
            Button {
                openCurrentFileExternally()
            } label: {
                Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
            }
            if isLocalHost {
                Button {
                    revealCurrentFileInFinder()
                } label: {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "folder")
                }
            }
            Divider()
            Button {
                reloadFileFromDisk()
            } label: {
                Label(OrbitL10n.tr("Reload from Disk"), systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(OrbitL10n.tr("More File Actions"))
    }

    private func headerIconButton(
        systemImage: String,
        help: String,
        tint: Color? = nil,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(tint ?? palette.fgMuted)
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Conflict Banner & Inline AI Edit Bar

    @ViewBuilder
    private func conflictBannerStrip(message: String, palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2)
            Spacer(minLength: 6)
            Button(OrbitL10n.tr("Copy Mine")) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(
                    OrbitCodeEditorLogic.applyLineEnding(documentBox.text, lineEnding: detectedLineEnding),
                    forType: .string
                )
                store.showToast(OrbitL10n.tr("Copied your edits to clipboard"), style: .info)
            }
            .controlSize(.small)

            Button(OrbitL10n.tr("Reload")) {
                self.conflictBanner = nil
                let targetPath = path
                Task { @MainActor in
                    let reloaded = await store.loadFilePreviewReturning(path: targetPath)
                    guard documentBox.activePath == targetPath else { return }
                    if let reloaded {
                        loadedFile = reloaded
                    }
                    store.ui.dirtyFileDraftsByKey.removeValue(forKey: draftKey)
                    hydrateFromLoadedFile(force: true)
                }
            }
            .controlSize(.small)

            Button(OrbitL10n.tr("Force Overwrite")) {
                saveFile(forceOverwrite: true)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(palette.warning.opacity(0.14))
    }

    @ViewBuilder
    private func inlineAiEditBar(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(
                    inlineAiStartLine == inlineAiEndLine
                        ? OrbitL10n.fmt("Inline AI Edit · Line %d", inlineAiStartLine)
                        : OrbitL10n.fmt("Inline AI Edit · Lines %d–%d", inlineAiStartLine, inlineAiEndLine)
                )
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    closeInlineAiEdit()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Describe edit for selected code…"), text: $inlineAiInstruction)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .focused($inlineAiInputFocused)
                    .onSubmit { executeInlineAiEdit() }
                    .onExitCommand { closeInlineAiEdit() }
                    .disabled(isInlineAiRunning)

                Button {
                    executeInlineAiEdit()
                } label: {
                    if isInlineAiRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(OrbitL10n.tr("Generate"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isInlineAiRunning || inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let proposed = inlineAiProposedCode {
                let diffRows = OrbitInlineEditDiffRow.compute(original: inlineAiOriginalCode, proposed: proposed)
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(diffRows) { row in
                            HStack(spacing: 6) {
                                Text(row.kind == .removed ? "-" : (row.kind == .added ? "+" : " "))
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(
                                        row.kind == .removed ? palette.removed
                                            : (row.kind == .added ? palette.added : palette.fgFaint)
                                    )
                                    .frame(width: 12)
                                Text(row.text.isEmpty ? " " : row.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 1)
                            .background(
                                row.kind == .removed ? palette.removed.opacity(0.14)
                                    : (row.kind == .added ? palette.added.opacity(0.14) : Color.clear)
                            )
                        }
                    }
                }
                .frame(maxHeight: 160)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                HStack(spacing: 8) {
                    Spacer()
                    Button(OrbitL10n.tr("Reject")) {
                        inlineAiProposedCode = nil
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Accept Edit")) {
                        acceptInlineAiProposal(proposed)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .padding(10)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Multi-Modality Main Viewport

    @ViewBuilder
    private func mainViewport(
        file: FfiWorkspaceFile?,
        modality: OrbitFileViewerModality,
        palette: OrbitPalette
    ) -> some View {
        switch modality {
        case .image:
            imageViewport(palette: palette)
        case .pdf:
            pdfViewport(palette: palette)
        case .video, .audio:
            avMediaViewport(isVideo: modality == .video, palette: palette)
        case .binary:
            binaryMetadataViewport(file: file, palette: palette)
        case .markdown:
            if file == nil {
                loadingPlaceholder(palette: palette)
            } else {
                switch markdownViewMode {
                case .preview:
                    markdownPreviewViewport(palette: palette)
                case .split:
                    HStack(spacing: 0) {
                        codeEditorViewport(file: file, palette: palette)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        OrbitMacHairline(axis: .vertical)
                        markdownPreviewViewport(palette: palette)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .source, .edit:
                    codeEditorViewport(file: file, palette: palette)
                }
            }
        case .ansiLog:
            if file == nil {
                loadingPlaceholder(palette: palette)
            } else if !isEditingMode {
                OrbitMacAnsiLogViewerView(
                    rawText: documentBox.text,
                    isDark: palette.isDark,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize,
                    isTailFollowEnabled: $isAnsiTailFollow,
                    onRefreshNow: { pollAnsiTailOnce() }
                )
            } else {
                codeEditorViewport(file: file, palette: palette)
            }
        case .code:
            if file == nil {
                loadingPlaceholder(palette: palette)
            } else {
                codeEditorViewport(file: file, palette: palette)
            }
        }
    }

    @ViewBuilder
    private func loadingPlaceholder(palette: OrbitPalette) -> some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(OrbitL10n.tr("Loading file…"))
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgMuted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func codeEditorViewport(file: FfiWorkspaceFile?, palette: OrbitPalette) -> some View {
        let canEdit = isCurrentBufferEditable
        OrbitCodeEditorTextViewBridge(
            documentBox: documentBox,
            externalDocumentVersion: externalDocumentVersion,
            cursorState: cursorState,
            cursorRequest: cursorRequest,
            findBarRequestNonce: findBarRequestNonce,
            palette: palette,
            density: preferences.density,
            isWritable: canEdit,
            wordWrap: preferences.editorWordWrap,
            languageIdentifier: resolvedLanguageIdentifier(),
            filePath: path,
            focusLineRange: activeFocusRange,
            diagnostics: diagnostics,
            gitMarkersByLine: gitMarkersByLine,
            highlightedLines: highlightedLines,
            highlightRevision: highlightRevision,
            ghostText: fimGhostText,
            ghostAnchorOffset: fimGhostAnchorOffset,
            onTextEdited: { handleEditorTextChanged() },
            onSave: { saveFile(forceOverwrite: false) },
            onToggleEdit: { toggleEditModeFromShortcut() },
            onInlineAiEdit: {
                if file?.writable == true {
                    openInlineAiEdit()
                }
            },
            onLspQuickFix: { line, col in
                triggerLspCodeActions(line: line, col: col)
            },
            onGoToLine: { openGoToLineBar() },
            onSymbolOutline: { openSymbolOutline() },
            onAcceptFimAll: { acceptFimSuggestion(wordOnly: false) },
            onAcceptFimWord: { acceptFimSuggestion(wordOnly: true) },
            onDismissFimOrPopover: { dismissActiveInlineOverlayOrFim() },
            onTypeThrough: { typed in handleFimTypeThrough(typed) },
            onCursorMovedAwayFromGhost: {
                if !preserveFimGhostOnNextEdit {
                    clearFimGhost()
                }
            },
            onLspHover: { line, col in triggerLspHover(line: line, col: col) },
            onLspDefinition: { line, col in triggerLspDefinition(line: line, col: col) },
            onLspReferences: { line, col in triggerLspReferences(line: line, col: col) },
            onLspCompletions: { line, col in triggerLspCompletions(line: line, col: col) },
            onLspRename: { line, col in beginLspRename(line: line, col: col) },
            onLspFormat: { triggerLspFormat() },
            onGutterDiagnosticClicked: { line, items in
                gutterDiagnosticPopover = (line: line, items: items)
            }
        )
    }

    @ViewBuilder
    private func markdownPreviewViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            if isMarkdownFindBarOpen {
                markdownFindBar(palette: palette)
                OrbitMacHairline()
            }
            ScrollView {
                OrbitMacStageMarkdownView(
                    blocks: markdownBlocks,
                    fallbackText: documentBox.text,
                    density: preferences.density,
                    compact: markdownViewMode == .split,
                    highlightQuery: isMarkdownFindBarOpen ? markdownFindQuery : "",
                    router: markdownRouter
                )
                .equatable()
                .padding(markdownViewMode == .split ? 14 : 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(palette.canvas)
        }
    }

    @ViewBuilder
    private func markdownFindBar(palette: OrbitPalette) -> some View {
        let matchCount = OrbitCodeEditorLogic.countOccurrences(of: markdownFindQuery, in: documentBox.text)
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.fgFaint)

            TextField(OrbitL10n.tr("Find in preview…"), text: $markdownFindQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .focused($markdownFindFieldFocused)
                .onExitCommand {
                    isMarkdownFindBarOpen = false
                    markdownFindQuery = ""
                }

            if !markdownFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(matchCount == 1 ? OrbitL10n.tr("1 match") : OrbitL10n.fmt("%d matches", matchCount))
                    .font(.system(size: 10, design: .monospaced).monospacedDigit())
                    .foregroundStyle(matchCount > 0 ? palette.fgMuted : palette.warning)

                Button {
                    markdownFindQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }

            Button {
                isMarkdownFindBarOpen = false
                markdownFindQuery = ""
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close Find Bar (Esc)"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.drawer)
        .onAppear {
            markdownFindFieldFocused = true
        }
    }

    @ViewBuilder
    private func imageViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { imageZoom = max(0.25, imageZoom - 0.25) } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                Text("\(Int((imageZoom * 100).rounded()))%")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: 40)
                Button { imageZoom = min(4.0, imageZoom + 0.25) } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.borderless)
                Button(OrbitL10n.tr("Fit")) { imageZoom = 1.0 }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(
                        pathOrUrl: path,
                        alt: OrbitPathLogic.basename(path),
                        mediaKind: "image"
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                loadingPlaceholder(palette: palette)
            } else if let img = loadedImage {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .scaleEffect(imageZoom)
                        .frame(
                            minWidth: max(200, img.size.width * imageZoom),
                            minHeight: max(160, img.size.height * imageZoom)
                        )
                        .padding(16)
                        .onTapGesture(count: 2) {
                            store.openMediaPreview(
                                pathOrUrl: path,
                                alt: OrbitPathLogic.basename(path),
                                mediaKind: "image"
                            )
                        }
                }
                .background(palette.canvas)
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to preview image"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func pdfViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    pdfNavDelta = -1
                    pdfNavToken &+= 1
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.borderless)
                .disabled(pdfCurrentPage <= 1)

                Text(pdfPageCount > 0 ? "\(OrbitL10n.tr("Page")) \(pdfCurrentPage) / \(pdfPageCount)" : "PDF")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)

                Button {
                    pdfNavDelta = 1
                    pdfNavToken &+= 1
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.borderless)
                .disabled(pdfPageCount == 0 || pdfCurrentPage >= pdfPageCount)

                Spacer()

                OrbitMacPillButton(
                    title: OrbitL10n.fmt("Cite page %d", max(1, pdfCurrentPage)),
                    systemImage: "quote.bubble"
                ) {
                    store.citePdfPageInComposer(path: path, pageNumber: max(1, pdfCurrentPage))
                }
                .disabled(loadedPDF == nil)

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(pathOrUrl: path, alt: OrbitPathLogic.basename(path), mediaKind: "pdf")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                loadingPlaceholder(palette: palette)
            } else if let pdfDoc = loadedPDF {
                OrbitEditorPDFKitView(
                    document: pdfDoc,
                    currentPage: $pdfCurrentPage,
                    pageCount: $pdfPageCount,
                    pageNavToken: $pdfNavToken,
                    pageNavDelta: $pdfNavDelta
                )
                .background(palette.canvas)
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to load PDF"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func avMediaViewport(isVideo: Bool, palette: OrbitPalette) -> some View {
        let formattedTime = OrbitMacMediaURLHelper.formatDuration(avPlaybackSeconds)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isVideo ? "film" : "waveform")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.accentViolet)
                Text(formattedTime)
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                OrbitMacPillButton(
                    title: OrbitL10n.fmt("Cite [%@]", formattedTime),
                    systemImage: "quote.bubble"
                ) {
                    store.citeMediaTimestampInComposer(path: path, timestampSeconds: avPlaybackSeconds)
                }
                .disabled(avPlayer == nil)

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(
                        pathOrUrl: path,
                        alt: OrbitPathLogic.basename(path),
                        mediaKind: isVideo ? "video" : "audio"
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                loadingPlaceholder(palette: palette)
            } else if let player = avPlayer {
                if isVideo {
                    OrbitEditorAVPlayerView(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                } else {
                    VStack(spacing: 16) {
                        Image(systemName: "waveform.circle.fill")
                            .font(.system(size: 48, weight: .light))
                            .foregroundStyle(palette.accentViolet)
                        Text(OrbitPathLogic.basename(path))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        OrbitEditorAVPlayerView(player: player)
                            .frame(maxWidth: 420, maxHeight: 60)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas)
                }
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to load media stream"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func binaryMetadataViewport(file: FfiWorkspaceFile?, palette: OrbitPalette) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: path, isDirectory: false)
        VStack(spacing: 14) {
            Image(systemName: iconInfo.symbol)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(palette.fgMuted)

            VStack(spacing: 4) {
                Text(OrbitPathLogic.basename(path))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Binary file cannot be edited as plain text"))
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
            }

            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                VStack(alignment: .leading, spacing: 6) {
                    binaryMetaRow(OrbitL10n.tr("Size"), value: OrbitCodeEditorLogic.formatByteCount(file?.sizeBytes ?? 0), palette: palette)
                    binaryMetaRow(OrbitL10n.tr("Type"), value: file?.mimeType ?? (file?.contentKind ?? "binary"), palette: palette)
                    if let etag = file?.etag, !etag.isEmpty {
                        binaryMetaRow("ETag / SHA", value: String(etag.prefix(24)), palette: palette)
                    }
                    binaryMetaRow(OrbitL10n.tr("Path"), value: path, palette: palette)
                }
                .padding(12)
            }
            .frame(maxWidth: 360)

            HStack(spacing: 8) {
                OrbitMacPillButton(title: OrbitL10n.tr("Save As…"), systemImage: "square.and.arrow.down") {
                    saveFileAsWithPanel()
                }
                OrbitMacPillButton(title: OrbitL10n.tr("Open Externally"), systemImage: "arrow.up.right.square") {
                    openCurrentFileExternally()
                }
                if isLocalHost {
                    OrbitMacPillButton(title: OrbitL10n.tr("Reveal in Finder"), systemImage: "folder") {
                        revealCurrentFileInFinder()
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private func binaryMetaRow(_ label: String, value: String, palette: OrbitPalette) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func mediaErrorPlaceholder(message: String, palette: OrbitPalette) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)
            OrbitMacPillButton(title: OrbitL10n.tr("Open Externally"), systemImage: "arrow.up.right.square") {
                openCurrentFileExternally()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    // MARK: - Liquid Glass Go-to-Line, Symbol Outline, Quick Fix & LSP Overlays

    @ViewBuilder
    private func goToLineFloatingBar(palette: OrbitPalette) -> some View {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        let parsedTarget = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines)
        HStack(spacing: 8) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Line or line:col"), text: $goToLineDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .focused($goToLineFieldFocused)
                .onSubmit { commitGoToLine() }
                .onExitCommand { isGoToLineOpen = false }
                .frame(width: 140)

            if let target = parsedTarget {
                Text("L\(target.line):\(target.column) / \(totalLines)")
                    .font(.system(size: 10, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
            } else {
                Text("/ \(totalLines)")
                    .font(.system(size: 10, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgFaint)
            }

            Button(OrbitL10n.tr("Go")) {
                commitGoToLine()
            }
            .controlSize(.mini)
            .disabled(parsedTarget == nil)

            Button {
                isGoToLineOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(palette.fgFaint)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .orbitLiquidGlassSurface(cornerRadius: 10, interactive: true)
        .onAppear {
            goToLineFieldFocused = true
        }
    }

    @ViewBuilder
    private func symbolOutlineOverlayCard(palette: OrbitPalette) -> some View {
        let filtered = OrbitCodeEditorSymbolOutlineLogic.filterSymbols(symbolOutlineItems, query: symbolOutlineQuery)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.fmt("Symbols (%d)", filtered.count))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(symbolOutlineIsFromLsp ? "LSP" : OrbitL10n.tr("Outline"))
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(palette.subtleFill, in: Capsule())
                if isLoadingSymbols {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                }
                Spacer()
                Button {
                    isSymbolOutlineOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }

            TextField(OrbitL10n.tr("Filter symbols…"), text: $symbolOutlineQuery)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
                .focused($symbolOutlineFieldFocused)
                .onSubmit {
                    if let first = filtered.first {
                        jumpToDocumentSymbol(first)
                    }
                }
                .onExitCommand {
                    isSymbolOutlineOpen = false
                }

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No symbols found in this file"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { sym in
                            Button {
                                jumpToDocumentSymbol(sym)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(sym.kindAbbreviation)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .frame(width: 22, height: 18)
                                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(sym.name)
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                        if let container = sym.containerName, !container.isEmpty {
                                            Text(container)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(palette.fgFaint)
                                                .lineLimit(1)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    Text("L\(sym.line)")
                                        .font(.system(size: 10, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 230)
            }
        }
        .padding(10)
        .frame(width: 330)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
        .onAppear {
            symbolOutlineFieldFocused = true
        }
    }

    @ViewBuilder
    private func lspCodeActionsOverlayCard(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.warning)
                Text(OrbitL10n.fmt("Quick Fixes (%d)", lspCodeActions.count))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if isApplyingCodeAction {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                }
                Spacer()
                Button {
                    isCodeActionsOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }

            if lspCodeActions.isEmpty {
                Text(OrbitL10n.tr("No quick fixes or refactorings available here"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(lspCodeActions) { action in
                            Button {
                                applyLspCodeAction(action)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: action.isPreferred ? "bolt.fill" : "wand.and.stars")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(action.isPreferred ? palette.warning : palette.fgMuted)
                                        .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(action.title)
                                            .font(.system(size: 11.5, weight: action.isPreferred ? .semibold : .medium))
                                            .foregroundStyle(action.hasWorkspaceEdit ? palette.fgPrimary : palette.fgMuted)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if let kindLabel = action.kindLabel {
                                            Text(kindLabel)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(palette.fgFaint)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    if action.isPreferred {
                                        Text(OrbitL10n.tr("Preferred"))
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(palette.fgMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(palette.subtleFill, in: Capsule())
                                    }
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 5)
                                .background(palette.subtleFill.opacity(0.55), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!action.hasWorkspaceEdit || isApplyingCodeAction)
                        }
                    }
                }
                .frame(maxHeight: 210)
            }
        }
        .padding(10)
        .frame(width: 340)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func lspHoverOverlayCard(hover: OrbitLspHoverResult, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(OrbitL10n.tr("Hover"), systemImage: "info.circle")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(hover.contents, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied hover documentation"), style: .info)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.fgMuted)
                }
                .buttonStyle(.plain)
                Button {
                    lspHoverResult = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                Text(hover.contents)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 170)
        }
        .padding(10)
        .frame(width: 340)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func lspDefinitionsPickerCard(locations: [OrbitLspLocationResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(OrbitL10n.fmt("Definitions (%d)", locations.count), systemImage: "arrow.turn.down.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Spacer()
                Button {
                    lspDefinitions = []
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(locations) { loc in
                        Button {
                            lspDefinitions = []
                            jumpToLspLocation(loc)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(OrbitPathLogic.basename(loc.path)):\(loc.line):\(loc.col)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                if let preview = loc.preview, !preview.isEmpty {
                                    Text(preview)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(palette.subtleFill.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 180)
        }
        .padding(10)
        .frame(width: 320)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func lspCompletionsOverlayCard(items: [OrbitLspCompletionResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(OrbitL10n.fmt("Completions (%d)", items.count), systemImage: "text.badge.star")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Spacer()
                Button {
                    isCompletionsOverlayOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        Button {
                            applyLspCompletion(item)
                        } label: {
                            HStack(spacing: 6) {
                                Text(item.kindAbbreviation)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(palette.accentSky)
                                    .frame(width: 20, height: 18)
                                    .background(palette.accentSky.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.label)
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    if let detail = item.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 210)
        }
        .padding(10)
        .frame(width: 310)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func gutterDiagnosticOverlayCard(line: Int, items: [OrbitEditorDiagnostic], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Line %d Diagnostics", line))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    let firstCol = items.first?.col ?? 1
                    gutterDiagnosticPopover = nil
                    triggerLspCodeActions(line: line, col: firstCol, diagnosticsForRange: items)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "lightbulb")
                            .font(.system(size: 10, weight: .semibold))
                        Text(OrbitL10n.tr("Quick Fix"))
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.warning.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Request LSP Quick Fixes (⌘.)"))

                Button {
                    gutterDiagnosticPopover = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            ForEach(items) { diag in
                HStack(alignment: .top, spacing: 6) {
                    Circle()
                        .fill(diag.isError ? palette.danger : palette.warning)
                        .frame(width: 6, height: 6)
                        .padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(diag.message)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgPrimary)
                        if let source = diag.source {
                            Text("\(source)\(diag.code.map { " (\($0))" } ?? "")")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 320)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func multilineFimHintCard(ghost: String, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Inline Suggestion"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Word (⌘→)")) { _ = acceptFimSuggestion(wordOnly: true) }
                    .controlSize(.mini)
                Button(OrbitL10n.tr("Accept (Tab)")) { _ = acceptFimSuggestion(wordOnly: false) }
                    .controlSize(.mini)
                Button {
                    clearFimGhost()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            ScrollView {
                Text(ghost)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 110)
        }
        .padding(9)
        .frame(width: 340)
        .orbitLiquidGlassSurface(cornerRadius: 12, interactive: true)
    }

    @ViewBuilder
    private func lspReferencesDrawer(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.fmt("References (%d)", lspReferences.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    isReferencesOverlayOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.drawer)

            OrbitMacHairline()

            if lspReferences.isEmpty {
                Text(OrbitL10n.tr("No references found"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.fgMuted)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(lspReferences) { ref in
                            Button {
                                jumpToLspLocation(ref)
                            } label: {
                                HStack(spacing: 8) {
                                    Text("\(OrbitPathLogic.basename(ref.path)):\(ref.line):\(ref.col)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.accentSky)
                                        .frame(minWidth: 110, alignment: .leading)
                                    Text(ref.preview ?? ref.path)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 135)
                .background(palette.drawer)
            }
        }
    }

    @ViewBuilder
    private func lspDiagnosticsDrawer(palette: OrbitPalette) -> some View {
        let filtered: [OrbitEditorDiagnostic] = {
            switch diagnosticsSeverityFilter {
            case "error": return diagnostics.filter(\.isError)
            case "warning": return diagnostics.filter(\.isWarning)
            default: return diagnostics
            }
        }()

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                Picker("", selection: $diagnosticsSeverityFilter) {
                    Text(OrbitL10n.tr("All")).tag("all")
                    Text("\(OrbitL10n.tr("Errors")) (\(errorCount))").tag("error")
                    Text("\(OrbitL10n.tr("Warnings")) (\(warningCount))").tag("warning")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.mini)
                .frame(maxWidth: 220)

                Spacer()

                Button {
                    isDiagnosticsDrawerOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(palette.fgFaint)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered) { diag in
                        HStack(spacing: 7) {
                            Button {
                                applyFocusTarget(line: diag.line, endLine: diag.endLine, col: diag.col)
                            } label: {
                                HStack(spacing: 7) {
                                    Circle()
                                        .fill(diag.isError ? palette.danger : (diag.isWarning ? palette.warning : palette.accentSky))
                                        .frame(width: 6, height: 6)
                                    Text("L\(diag.line):\(diag.col)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .frame(minWidth: 48, alignment: .leading)
                                    Text(diag.message)
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if let source = diag.source {
                                        Text(source)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.fgFaint)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                triggerLspCodeActions(line: diag.line, col: diag.col, diagnosticsForRange: [diag])
                            } label: {
                                Image(systemName: "lightbulb")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(palette.warning)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Quick Fix (⌘.)"))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 3)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 130)
            .background(palette.drawer)
        }
    }

    @ViewBuilder
    private func renameSymbolSheet(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "pencil.line")
                    .foregroundStyle(palette.accentSky)
                Text(OrbitL10n.tr("Rename Symbol"))
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            Text(OrbitL10n.fmt("Rename symbol at %@:%d:%d across workspace:", OrbitPathLogic.basename(path), Int(renameTargetLine), Int(renameTargetCol)))
                .font(.system(size: 12))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("New symbol name"), text: $renameSymbolDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5, design: .monospaced))
                .onSubmit { executeLspRename() }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isRenameSheetPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(OrbitL10n.tr("Rename")) {
                    executeLspRename()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 360)
    }

    // MARK: - Lifecycle, Hydration & SWR Focus Revalidation

    private func initializeForCurrentPath() async {
        cancelAllTasks()
        teardownAVPlayer()

        documentBox.activePath = path
        documentBox.preserveUndoOnNextReplace = false
        documentBox.text = ""
        documentBox.lineStartOffsets = [0]
        documentBox.syntaxHighlightGeneration &+= 1
        externalDocumentVersion &+= 1
        loadedFile = nil
        loadedEtag = nil
        hydratedFileSignature = ""
        detectedLineEnding = .lf
        isDirty = false
        isSaving = false
        conflictBanner = nil
        diagnostics = []
        highlightedLines = []
        highlightRevision &+= 1
        markdownBlocks = []
        markdownViewMode = .preview
        isMarkdownFindBarOpen = false
        markdownFindQuery = ""
        isGoToLineOpen = false
        goToLineDraft = ""
        isSymbolOutlineOpen = false
        symbolOutlineQuery = ""
        symbolOutlineItems = []
        lspCodeActions = []
        isCodeActionsOpen = false
        clearFimGhost()
        lspHoverResult = nil
        lspDefinitions = []
        lspReferences = []
        isReferencesOverlayOpen = false
        lspCompletions = []
        isCompletionsOverlayOpen = false
        gutterDiagnosticPopover = nil
        isInlineAiEditOpen = false
        inlineAiProposedCode = nil
        activeFocusRange = nil
        lastHandledFocusSignature = ""
        isAnsiTailFollow = false
        resolvedMediaURL = nil
        loadedImage = nil
        loadedPDF = nil
        mediaLoadError = nil
        imageZoom = 1.0
        cursorState.line = 1
        cursorState.column = 1
        cursorState.selectedCharCount = 0
        cursorState.utf16Offset = 0
        cursorState.selectionLength = 0

        configureMarkdownRouter()
        loadFimSettingsFromHost()

        let initialModality = OrbitCodeEditorLogic.classifyModality(path: path, file: nil)
        if initialModality == .image || initialModality == .pdf || initialModality == .video || initialModality == .audio {
            isEditingMode = false
            await loadRichMediaAsset(for: initialModality)
            return
        }

        let targetPath = path
        if let cached = store.ui.filePreviewsByKey[filePreviewCacheKey], cached.path == targetPath {
            loadedFile = cached
            hydrateFromLoadedFile(force: true)
        }

        if let fetched = await store.loadFilePreviewReturning(path: targetPath) {
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            loadedFile = fetched
            hydrateFromLoadedFile(force: hydratedFileSignature.isEmpty)
        } else {
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            if let fallback = store.ui.filePreviewsByKey[filePreviewCacheKey], fallback.path == targetPath {
                loadedFile = fallback
                hydrateFromLoadedFile(force: hydratedFileSignature.isEmpty)
            }
        }

        let resolvedModality = modality
        if resolvedModality == .image || resolvedModality == .pdf || resolvedModality == .video || resolvedModality == .audio {
            isEditingMode = false
            await loadRichMediaAsset(for: resolvedModality)
        } else if resolvedModality == .code || resolvedModality == .markdown || resolvedModality == .ansiLog {
            refreshDiagnostics()
            refreshLspServers()
        }
    }

    private func configureMarkdownRouter() {
        markdownRouter.store = store
        markdownRouter.onOpenFile = { target in
            store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(target), targetId: target)
        }
        markdownRouter.onOpenFileAtLine = { target, startLine, endLine, col in
            openWorkspaceFileAtLine(path: target, line: startLine ?? 1, endLine: endLine, col: col ?? 1)
        }
        markdownRouter.onOpenDiff = { target in
            store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: target)
        }
        markdownRouter.onOpenMedia = { target, alt, mediaKind in
            store.openMediaPreview(pathOrUrl: target, alt: alt, mediaKind: mediaKind)
        }
        markdownRouter.onOpenLink = { urlStr in
            store.openStageLink(urlStr)
        }
        markdownRouter.onResolveMediaURL = { target in
            await store.resolveMediaURLAsync(pathOrUrl: target)
        }
    }

    private func hydrateFromLoadedFile(force: Bool) {
        guard let file = activeFile else { return }
        let sig = "\(file.path)::\(file.etag ?? "")::\(file.content.utf8.count)::\(file.contentKind)"
        guard force || (!isDirty && hydratedFileSignature != sig) else { return }

        let resolvedModality = OrbitCodeEditorLogic.classifyModality(path: path, file: file)
        if force {
            switch resolvedModality {
            case .markdown:
                markdownViewMode = .preview
                isEditingMode = false
            case .ansiLog:
                isEditingMode = false
            case .code:
                isEditingMode = file.writable
            default:
                isEditingMode = false
            }
        }

        detectedLineEnding = OrbitCodeEditorLogic.detectLineEnding(in: file.content, serverHint: file.lineEnding)
        let normalizedDiskText = OrbitCodeEditorLogic.normalizeToLF(file.content)

        // Restore any in-memory unsaved draft for this file if returning from another tab
        let restoredDraft = store.ui.dirtyFileDraftsByKey[draftKey]
        let effectiveText = restoredDraft ?? normalizedDiskText

        documentBox.activePath = path
        documentBox.preserveUndoOnNextReplace = false
        documentBox.text = effectiveText
        documentBox.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: effectiveText as NSString)
        externalDocumentVersion &+= 1
        loadedEtag = file.etag
        hydratedFileSignature = sig
        isDirty = (restoredDraft != nil && restoredDraft != normalizedDiskText)
        conflictBanner = nil
        clearFimGhost()
        store.ui.staleFileKeys.remove(draftKey)

        if restoredDraft == nil && !file.highlightedLines.isEmpty {
            highlightedLines = file.highlightedLines
            highlightRevision &+= 1
        } else if resolvedModality == .code || resolvedModality == .markdown {
            scheduleSyntaxHighlight(immediate: true)
        }

        if resolvedModality == .markdown {
            if restoredDraft == nil && !file.markdownBlocks.isEmpty {
                markdownBlocks = file.markdownBlocks
            } else {
                refreshMarkdownPreviewBlocks(from: effectiveText)
            }
        }

        applyPendingFocusTargetIfNeeded()
    }

    private func silentlyRevalidateIfClean() {
        guard !isDirty, !isSaving else { return }
        let currentModality = modality
        guard currentModality == .code || currentModality == .markdown || currentModality == .ansiLog else { return }
        let targetPath = path
        Task { @MainActor in
            let refreshed = await store.loadFilePreviewReturning(path: targetPath)
            guard documentBox.activePath == targetPath, !isDirty else { return }
            if let refreshed {
                loadedFile = refreshed
                hydrateFromLoadedFile(force: false)
            }
        }
    }

    private func setEditingMode(_ editing: Bool) {
        if modality == .markdown {
            setMarkdownViewMode(editing ? .edit : .preview)
            return
        }
        guard isEditingMode != editing else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            isEditingMode = editing
        }
        if editing && modality == .code {
            scheduleSyntaxHighlight(immediate: true)
        }
    }

    private func setMarkdownViewMode(_ mode: OrbitMarkdownViewMode) {
        guard markdownViewMode != mode else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            markdownViewMode = mode
            isEditingMode = (mode == .edit || mode == .split)
        }
        if mode == .preview || mode == .split {
            refreshMarkdownPreviewBlocks(from: documentBox.text)
        }
        if mode != .preview {
            scheduleSyntaxHighlight(immediate: true)
        }
    }

    private func toggleEditModeFromShortcut() {
        let writable = activeFile?.writable == true
        switch modality {
        case .markdown:
            if writable {
                setMarkdownViewMode(markdownViewMode == .edit ? .preview : .edit)
            } else {
                setMarkdownViewMode(markdownViewMode == .preview ? .source : .preview)
            }
        case .code, .ansiLog:
            if writable {
                setEditingMode(!isEditingMode)
            }
        default:
            break
        }
    }

    private func handleInspectorFindShortcut() {
        switch modality {
        case .markdown:
            if markdownViewMode == .preview {
                isMarkdownFindBarOpen = true
                markdownFindFieldFocused = true
            } else {
                findBarRequestNonce &+= 1
            }
        case .code, .ansiLog:
            if isCodeCanvasVisible {
                findBarRequestNonce &+= 1
            }
        default:
            break
        }
    }

    // MARK: - Focus Line / Range Jump, Go-to-Line (`⌃G`) & Symbol Outline (`⌘⇧O`)

    private func applyPendingFocusTargetIfNeeded() {
        guard let focus = effectiveFocusTarget else { return }
        let sig = "\(path)::\(focus.line)::\(focus.endLine)::\(focus.col)::\(focus.nonce)"
        guard sig != lastHandledFocusSignature else { return }
        lastHandledFocusSignature = sig
        applyFocusTarget(line: focus.line, endLine: focus.endLine, col: focus.col)
    }

    private func applyFocusTarget(line: Int, endLine: Int, col: Int) {
        if modality == .markdown && markdownViewMode == .preview {
            setMarkdownViewMode(activeFile?.writable == true ? .split : .source)
        }
        let ns = documentBox.text as NSString
        let starts = documentBox.lineStartOffsets.isEmpty
            ? OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
            : documentBox.lineStartOffsets
        let offset = OrbitCodeEditorLogic.utf16Offset(
            line: line,
            column: col,
            lineStarts: starts,
            textLength: ns.length
        )
        requestCursorMove(to: offset, endOffset: nil, centerScroll: true)

        let lo = max(1, line)
        let hi = max(lo, endLine)
        activeFocusRange = lo...hi

        focusClearTask?.cancel()
        focusClearTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 2_600_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            activeFocusRange = nil
        }
    }

    private func openGoToLineBar() {
        guard modality == .code || modality == .markdown || modality == .ansiLog else { return }
        goToLineDraft = "\(cursorState.line)"
        isGoToLineOpen = true
        goToLineFieldFocused = true
    }

    private func commitGoToLine() {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        guard let parsed = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines) else {
            return
        }
        isGoToLineOpen = false
        applyFocusTarget(line: parsed.line, endLine: parsed.line, col: parsed.column)
    }

    private func openSymbolOutline() {
        guard modality == .code || modality == .markdown else { return }
        symbolOutlineQuery = ""
        isSymbolOutlineOpen = true
        symbolOutlineFieldFocused = true

        // Instant pure-Swift fallback extraction so outline works immediately even without an LSP server.
        let snapshotText = documentBox.text
        let targetPath = path
        let lang = resolvedLanguageIdentifier()
        let fallback = OrbitCodeEditorSymbolOutlineLogic.extractFallbackSymbols(
            from: snapshotText,
            path: targetPath,
            language: lang
        )
        symbolOutlineItems = fallback
        symbolOutlineIsFromLsp = false

        isLoadingSymbols = true
        symbolOutlineTask?.cancel()
        symbolOutlineTask = Task { @MainActor in
            defer { isLoadingSymbols = false }
            guard let json = await store.queryLspDocumentSymbolsJson(path: targetPath) else { return }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            let lspSymbols = OrbitCodeEditorSymbolOutlineLogic.parseLspSymbols(fromJson: json, currentPath: targetPath)
            if !lspSymbols.isEmpty {
                symbolOutlineItems = lspSymbols
                symbolOutlineIsFromLsp = true
            }
        }
    }

    private func jumpToDocumentSymbol(_ symbol: OrbitDocumentSymbolItem) {
        isSymbolOutlineOpen = false
        applyFocusTarget(line: symbol.line, endLine: symbol.endLine, col: symbol.col)
    }

    private func requestCursorMove(to offset: Int, endOffset: Int? = nil, centerScroll: Bool = false) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitCodeEditorCursorRequest(
            nonce: nextNonce,
            offset: offset,
            endOffset: endOffset,
            centerScroll: centerScroll
        )
    }

    // MARK: - Edit Handling, Dirty Draft Sync & Syntax Highlighting

    private func applyUndoableProgrammaticEdit(_ nextText: String) {
        documentBox.preserveUndoOnNextReplace = true
        documentBox.text = nextText
        documentBox.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: nextText as NSString)
        externalDocumentVersion &+= 1
    }

    private func handleEditorTextChanged() {
        if !isDirty {
            isDirty = true
        }
        if preserveFimGhostOnNextEdit {
            preserveFimGhostOnNextEdit = false
        } else {
            clearFimGhost()
        }
        scheduleDirtyDraftSync()
        scheduleSyntaxHighlight(immediate: false)
        scheduleDebouncedFimIfEnabled()
        if modality == .markdown && markdownViewMode == .split {
            scheduleDebouncedMarkdownPreviewRefresh()
        }
    }

    private func scheduleDebouncedMarkdownPreviewRefresh() {
        let snapshot = documentBox.text
        let targetPath = path
        markdownPreviewRefreshTask?.cancel()
        markdownPreviewRefreshTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            refreshMarkdownPreviewBlocks(from: snapshot)
        }
    }

    private func scheduleDirtyDraftSync() {
        let key = draftKey
        draftSyncTask?.cancel()
        draftSyncTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isDirty else { return }
            store.ui.dirtyFileDraftsByKey[key] = documentBox.text
        }
    }

    private func flushDirtyDraftImmediatelyIfNeeded() {
        draftSyncTask?.cancel()
        if isDirty {
            store.ui.dirtyFileDraftsByKey[draftKey] = documentBox.text
        }
    }

    private func scheduleSyntaxHighlight(immediate: Bool) {
        guard let core = store.session?.core else { return }
        let targetPath = path
        let language = resolvedLanguageIdentifier()
        let codeSnapshot = documentBox.text
        documentBox.syntaxHighlightGeneration &+= 1
        let gen = documentBox.syntaxHighlightGeneration

        highlightTask?.cancel()
        highlightTask = Task { @MainActor in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: 160_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.syntaxHighlightGeneration == gen else { return }

            let highlighted: FfiHighlightedCode = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.highlightWorkspaceCode(
                    req: FfiHighlightWorkspaceCodeRequest(
                        language: language,
                        code: codeSnapshot,
                        maxLines: 5_000,
                        plainLineNumbers: []
                    )
                )
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.syntaxHighlightGeneration == gen else { return }

            highlightedLines = highlighted.lines
            highlightRevision &+= 1
        }
    }

    private func refreshMarkdownPreviewBlocks(from markdown: String) {
        let targetPath = path
        Task { @MainActor in
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: markdown, streaming: false)
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            markdownBlocks = blocks
        }
    }

    private func resolvedLanguageIdentifier() -> String {
        if let lang = activeFile?.language, !lang.isEmpty {
            return lang
        }
        let ext = OrbitPathLogic.pathExtension(path).lowercased()
        return ext.isEmpty ? "text" : ext
    }

    // MARK: - ETag Optimistic Concurrency Save (`saveWorkspaceFileWithEtag`)

    private func saveFile(forceOverwrite: Bool) {
        let isWritable = activeFile?.writable == true
        guard isWritable, isDirty || forceOverwrite, !isSaving else { return }
        isSaving = true
        let targetPath = path
        let targetDraftKey = draftKey
        let lfSnapshot = documentBox.text
        let wireContent = OrbitCodeEditorLogic.applyLineEnding(lfSnapshot, lineEnding: detectedLineEnding)
        let expectedEtag = forceOverwrite ? nil : loadedEtag

        saveTask?.cancel()
        saveTask = Task { @MainActor in
            defer {
                if documentBox.activePath == targetPath {
                    isSaving = false
                }
            }
            let result = await store.saveWorkspaceFileWithEtag(
                path: targetPath,
                content: wireContent,
                expectedEtag: expectedEtag
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            switch result {
            case let .success(savedFile):
                if savedFile.etagMismatch {
                    conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Force Overwrite.")
                    return
                }
                loadedFile = savedFile
                loadedEtag = savedFile.etag
                hydratedFileSignature = "\(targetPath)::\(savedFile.etag ?? "")::\(wireContent.utf8.count)::\(savedFile.contentKind)"
                if documentBox.text == lfSnapshot {
                    isDirty = false
                    store.ui.dirtyFileDraftsByKey.removeValue(forKey: targetDraftKey)
                }
                conflictBanner = nil
                if modality == .markdown {
                    refreshMarkdownPreviewBlocks(from: lfSnapshot)
                }
                refreshDiagnostics()
                await store.refreshGitReview(staged: false)

            case let .failure(error):
                if case .etagConflict = error as? OrbitWorkbenchFileError {
                    conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Force Overwrite.")
                } else {
                    let desc = error.localizedDescription
                    let lower = desc.lowercased()
                    if lower.contains("etag") || lower.contains("conflict") || lower.contains("mismatch") || lower.contains("changed on disk") {
                        conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Force Overwrite.")
                    } else {
                        store.showToast(desc, style: .error)
                    }
                }
            }
        }
    }

    // MARK: - Interactive LSP Suite (Diagnostics, Quick Fix, Servers, Hover, Def, Refs, Completions, Rename, Format)

    private func refreshDiagnostics() {
        let targetPath = path
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { @MainActor in
            guard let json = await store.fetchLspDiagnosticsJson(path: targetPath) else { return }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            diagnostics = OrbitEditorDiagnostic.parse(fromLspJson: json)
        }
    }

    private func refreshLspServers() {
        isLoadingLspServers = true
        lspServersTask?.cancel()
        lspServersTask = Task { @MainActor in
            defer { isLoadingLspServers = false }
            guard let json = await store.fetchLspServersJson() else { return }
            guard !Task.isCancelled else { return }
            lspServers = OrbitLspServerStatusItem.parse(fromJson: json)
        }
    }

    private func restartLspServer(serverId: String) {
        guard !restartingServerIds.contains(serverId) else { return }
        restartingServerIds.insert(serverId)
        Task { @MainActor in
            defer { restartingServerIds.remove(serverId) }
            let ok = await store.restartLspServerJson(serverId: serverId)
            refreshLspServers()
            if ok {
                refreshDiagnostics()
            }
        }
    }

    private func triggerLspCodeActions(
        line: Int,
        col: Int,
        endLine: Int? = nil,
        endCol: Int? = nil,
        diagnosticsForRange explicitDiags: [OrbitEditorDiagnostic]? = nil
    ) {
        let targetPath = path
        let content = documentBox.text
        let resolvedEndLine = max(line, endLine ?? line)
        let resolvedEndCol = max(1, endCol ?? col)
        let relevantDiags = explicitDiags ?? diagnostics.filter { $0.line <= resolvedEndLine && $0.endLine >= line }
        let diagsJson = OrbitLspCodeActionItem.encodeDiagnosticsJson(relevantDiags, path: targetPath)

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspCodeActionsJson(
                path: targetPath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                endLine: UInt32(max(1, resolvedEndLine)),
                endCol: UInt32(max(1, resolvedEndCol)),
                diagnosticsJson: diagsJson,
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            let actions = json.map(OrbitLspCodeActionItem.parse(fromJson:)) ?? []
            lspCodeActions = actions
            if actions.isEmpty {
                isCodeActionsOpen = false
                store.showToast(OrbitL10n.tr("No quick fixes available at cursor"), style: .info)
            } else {
                isCodeActionsOpen = true
            }
        }
    }

    private func applyLspCodeAction(_ action: OrbitLspCodeActionItem) {
        guard let editJson = action.editJson, !isApplyingCodeAction else { return }
        let targetPath = path
        let targetDraftKey = draftKey
        isApplyingCodeAction = true
        Task { @MainActor in
            defer { isApplyingCodeAction = false }
            let ok = await store.applyLspWorkspaceEditJson(editJson)
            guard documentBox.activePath == targetPath else { return }
            if ok {
                isCodeActionsOpen = false
                lspCodeActions = []
                store.ui.dirtyFileDraftsByKey.removeValue(forKey: targetDraftKey)
                if let reloaded = await store.loadFilePreviewReturning(path: targetPath),
                   documentBox.activePath == targetPath {
                    loadedFile = reloaded
                    hydrateFromLoadedFile(force: true)
                }
                refreshDiagnostics()
            }
        }
    }

    private func triggerLspHover(line: Int, col: Int) {
        let targetPath = path
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspHoverJson(
                path: targetPath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            if let json, let parsed = OrbitLspHoverResult.parse(fromJson: json) {
                lspHoverResult = parsed
            } else {
                lspHoverResult = nil
                store.showToast(OrbitL10n.tr("No hover documentation at cursor"), style: .info)
            }
        }
    }

    private func triggerLspDefinition(line: Int, col: Int) {
        let targetPath = path
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspDefinitionJson(
                path: targetPath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            let locations = json.map(OrbitLspLocationResult.parseLocations(fromJson:)) ?? []
            if locations.isEmpty {
                store.showToast(OrbitL10n.tr("No definition found"), style: .info)
            } else if locations.count == 1, let single = locations.first {
                jumpToLspLocation(single)
            } else {
                lspDefinitions = locations
            }
        }
    }

    private func triggerLspReferences(line: Int, col: Int) {
        let targetPath = path
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspReferencesJson(
                path: targetPath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            lspReferences = json.map(OrbitLspLocationResult.parseLocations(fromJson:)) ?? []
            isReferencesOverlayOpen = true
        }
    }

    private func triggerLspCompletions(line: Int, col: Int) {
        let targetPath = path
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspCompletionsJson(
                path: targetPath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            let items = json.map(OrbitLspCompletionResult.parse(fromJson:)) ?? []
            lspCompletions = items
            if items.isEmpty {
                isCompletionsOverlayOpen = false
                store.showToast(OrbitL10n.tr("No completions at cursor"), style: .info)
            } else {
                isCompletionsOverlayOpen = true
            }
        }
    }

    private func applyLspCompletion(_ item: OrbitLspCompletionResult) {
        isCompletionsOverlayOpen = false
        let ns = documentBox.text as NSString
        let offset = min(max(0, cursorState.utf16Offset), ns.length)
        let wordRange = OrbitCodeEditorLogic.identifierRange(in: ns, around: offset)
        let replaceRange = NSRange(
            location: wordRange.location,
            length: max(0, offset - wordRange.location)
        )
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: replaceRange, with: item.insertText))
        let nextOffset = replaceRange.location + (item.insertText as NSString).length
        cursorState.utf16Offset = nextOffset
        requestCursorMove(to: nextOffset)
        handleEditorTextChanged()
    }

    private func beginLspRename(line: Int, col: Int) {
        renameTargetLine = UInt32(max(1, line))
        renameTargetCol = UInt32(max(1, col))
        let ns = documentBox.text as NSString
        let offset = OrbitCodeEditorLogic.utf16Offset(in: ns, line: line, column: col)
        let identRange = OrbitCodeEditorLogic.identifierRange(in: ns, around: offset)
        renameSymbolDraft = identRange.length > 0 ? ns.substring(with: identRange) : ""
        isRenameSheetPresented = true
    }

    private func executeLspRename() {
        let newName = renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        isRenameSheetPresented = false
        let targetPath = path
        let line = renameTargetLine
        let col = renameTargetCol
        let content = documentBox.text

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspRenameJson(
                path: targetPath,
                line: line,
                col: col,
                newName: newName,
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            guard let json, let result = OrbitLspRenameResult.parse(fromJson: json, currentPath: targetPath) else {
                store.showToast(OrbitL10n.tr("Symbol rename did not produce edits"), style: .warning)
                return
            }
            if result.applied {
                store.ui.dirtyFileDraftsByKey.removeValue(forKey: draftKey)
                let reloaded = await store.loadFilePreviewReturning(path: targetPath)
                guard documentBox.activePath == targetPath else { return }
                if let reloaded {
                    loadedFile = reloaded
                }
                hydrateFromLoadedFile(force: true)
                refreshDiagnostics()
                store.showToast(
                    OrbitL10n.fmt("Renamed across %d file(s)", max(1, result.modifiedFiles.count)),
                    style: .success
                )
            } else if !result.localFileEdits.isEmpty {
                applyUndoableProgrammaticEdit(OrbitLspFormatResult.applyEdits(result.localFileEdits, to: documentBox.text))
                handleEditorTextChanged()
                store.showToast(OrbitL10n.tr("Applied symbol rename edits"), style: .success)
            } else {
                store.showToast(OrbitL10n.tr("No rename edits applied"), style: .info)
            }
        }
    }

    private func triggerLspFormat() {
        guard activeFile?.writable == true else { return }
        let targetPath = path
        let content = documentBox.text
        let savedLine = cursorState.line
        let savedCol = cursorState.column

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspFormatJson(path: targetPath, content: content)
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            guard let json else {
                store.showToast(OrbitL10n.tr("No LSP formatter available for this file"), style: .info)
                return
            }
            guard let parsed = OrbitLspFormatResult.parse(fromJson: json, currentPath: targetPath) else {
                let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == "null" {
                    store.showToast(OrbitL10n.tr("No LSP formatter available for this file"), style: .info)
                } else {
                    store.showToast(OrbitL10n.tr("Formatter returned an unrecognized response"), style: .warning)
                }
                return
            }

            if parsed.appliedOnDisk {
                let reloaded = await store.loadFilePreviewReturning(path: targetPath)
                guard documentBox.activePath == targetPath else { return }
                if let reloaded {
                    loadedFile = reloaded
                }
                hydrateFromLoadedFile(force: true)
                store.showToast(OrbitL10n.tr("Formatted document"), style: .success)
                return
            }

            let nextText: String
            if let formatted = parsed.formattedText {
                nextText = OrbitCodeEditorLogic.normalizeToLF(formatted)
            } else if !parsed.edits.isEmpty {
                nextText = OrbitLspFormatResult.applyEdits(parsed.edits, to: content)
            } else {
                store.showToast(OrbitL10n.tr("Document already formatted"), style: .info)
                return
            }

            guard nextText != documentBox.text else {
                store.showToast(OrbitL10n.tr("Document already formatted"), style: .info)
                return
            }
            applyUndoableProgrammaticEdit(nextText)
            let nextOffset = OrbitCodeEditorLogic.utf16Offset(in: nextText as NSString, line: savedLine, column: savedCol)
            requestCursorMove(to: nextOffset)
            handleEditorTextChanged()
            store.showToast(OrbitL10n.tr("Formatted document"), style: .success)
        }
    }

    private func jumpToLspLocation(_ loc: OrbitLspLocationResult) {
        let normalizedLoc = loc.path.replacingOccurrences(of: "\\", with: "/")
        let normalizedCur = path.replacingOccurrences(of: "\\", with: "/")
        if normalizedLoc == normalizedCur {
            applyFocusTarget(line: loc.line, endLine: loc.endLine, col: loc.col)
        } else {
            openWorkspaceFileAtLine(path: normalizedLoc, line: loc.line, endLine: loc.endLine, col: loc.col)
        }
    }

    private func openWorkspaceFileAtLine(path targetPath: String, line: Int, endLine: Int?, col: Int) {
        let relPath = OrbitPathLogic.stripWorkspacePrefix(targetPath, cwd: store.activeCwd)
        let resolvedPath = relPath.isEmpty ? targetPath : relPath
        guard let scope = store.activeScope else {
            store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(resolvedPath), targetId: resolvedPath)
            return
        }
        let title = OrbitPathLogic.basename(resolvedPath)
        let nonce = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        let tab = OrbitSidePanelTab(
            id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(resolvedPath)",
            kind: .fileViewer,
            title: title.isEmpty ? resolvedPath : title,
            targetId: resolvedPath,
            focusLine: line,
            focusEndLine: endLine ?? line,
            focusColumn: col,
            focusNonce: nonce
        )
        store.sidePanel.openTab(tab, in: scope)
        Task { @MainActor in
            _ = await store.loadFilePreviewReturning(path: resolvedPath)
        }
    }

    // MARK: - Inline AI Edit (`⌘⇧E`)

    private func openInlineAiEdit() {
        let ns = documentBox.text as NSString
        let selStart = min(max(0, cursorState.utf16Offset), ns.length)
        let selEnd = min(max(selStart, selStart + cursorState.selectionLength), ns.length)
        let startLoc = OrbitCodeEditorLogic.lineAndColumn(in: ns, utf16Offset: selStart)
        let endLoc = OrbitCodeEditorLogic.lineAndColumn(in: ns, utf16Offset: selEnd)
        inlineAiStartLine = startLoc.line
        inlineAiEndLine = max(startLoc.line, endLoc.line)
        let range = OrbitCodeEditorLogic.utf16LineRange(in: ns, startLine: inlineAiStartLine, endLine: inlineAiEndLine)
        inlineAiOriginalCode = ns.substring(with: range)
        inlineAiProposedCode = nil
        inlineAiInstruction = ""
        isInlineAiEditOpen = true
        inlineAiInputFocused = true
    }

    private func closeInlineAiEdit() {
        inlineAiTask?.cancel()
        isInlineAiRunning = false
        isInlineAiEditOpen = false
        inlineAiProposedCode = nil
    }

    private func executeInlineAiEdit() {
        let instruction = inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !isInlineAiRunning else { return }
        let targetPath = path
        let code = inlineAiOriginalCode
        let startLine = inlineAiStartLine
        let endLine = inlineAiEndLine

        isInlineAiRunning = true
        inlineAiTask?.cancel()
        inlineAiTask = Task { @MainActor in
            defer { isInlineAiRunning = false }
            let response = await store.runInlineAiEdit(
                path: targetPath,
                selectedCode: code,
                instruction: instruction,
                startLine: startLine,
                endLine: endLine
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            if let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inlineAiProposedCode = OrbitCodeEditorLogic.unwrapInlineAiCodeResponse(response)
            } else {
                store.showToast(OrbitL10n.tr("Inline AI edit returned no changes"), style: .warning)
            }
        }
    }

    private func acceptInlineAiProposal(_ proposed: String) {
        let ns = documentBox.text as NSString
        let range = OrbitCodeEditorLogic.utf16LineRange(in: ns, startLine: inlineAiStartLine, endLine: inlineAiEndLine)
        let normalizedProposal = OrbitCodeEditorLogic.normalizeToLF(proposed)
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: range, with: normalizedProposal))
        let nextOffset = range.location + (normalizedProposal as NSString).length
        cursorState.utf16Offset = nextOffset
        requestCursorMove(to: nextOffset)
        handleEditorTextChanged()
        closeInlineAiEdit()
        store.showToast(OrbitL10n.tr("Applied inline AI edit"), style: .success)
    }

    // MARK: - FIM Ghost Text Engine & Settings Popover

    private func loadFimSettingsFromHost() {
        Task { @MainActor in
            guard let json = await store.fetchFimSettings() else { return }
            fimSettings = OrbitFimSettingsModel.parse(fromJson: json, localDebounceMs: fimSettings.debounceMs)
        }
    }

    private func saveFimSettings(_ next: OrbitFimSettingsModel) {
        guard let json = next.toWireJson() else { return }
        isSavingFimSettings = true
        Task { @MainActor in
            defer { isSavingFimSettings = false }
            let ok = await store.updateFimSettingsJson(json)
            if ok {
                fimSettings = next
                if !next.isEnabled {
                    clearFimGhost()
                }
            }
        }
    }

    private func scheduleDebouncedFimIfEnabled() {
        guard fimSettings.isEnabled, isEditingMode, activeFile?.writable == true else { return }
        let debounceNs = UInt64(fimSettings.effectiveDebounceMs) * 1_000_000
        let targetPath = path
        let expectedOffset = cursorState.utf16Offset
        fimTask?.cancel()
        fimTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: debounceNs)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  cursorState.utf16Offset == expectedOffset else { return }
            requestFimCompletion(manual: false)
        }
    }

    private func requestFimCompletion(manual: Bool) {
        let targetPath = path
        let language = resolvedLanguageIdentifier()
        let content = documentBox.text
        let line = cursorState.line
        let col = cursorState.column
        let anchor = cursorState.utf16Offset

        fimTask?.cancel()
        fimTask = Task { @MainActor in
            let raw = await store.requestFimCompletion(
                path: targetPath,
                language: language,
                content: content,
                cursorLine: line,
                cursorCol: col
            )
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.text == content,
                  cursorState.utf16Offset == anchor else { return }
            if let raw, let telemetry = OrbitFimResponseParser.extractTelemetry(fromRaw: raw), !telemetry.completion.isEmpty {
                lastFimTelemetry = telemetry
                fimGhostAnchorOffset = anchor
                fimGhostText = telemetry.completion
            } else if manual {
                store.showToast(OrbitL10n.tr("No inline edit suggestion available"), style: .info)
            }
        }
    }

    private func clearFimGhost() {
        fimGhostText = nil
        fimGhostAnchorOffset = nil
    }

    private func acceptFimSuggestion(wordOnly: Bool) -> Bool {
        guard let ghost = fimGhostText, !ghost.isEmpty else { return false }
        let chunk = wordOnly ? OrbitCodeEditorLogic.nextWordPrefix(of: ghost) : ghost
        guard !chunk.isEmpty else { return false }

        let remaining = wordOnly ? String(ghost.dropFirst(chunk.count)) : ""
        let ns = documentBox.text as NSString
        let safeLoc = min(max(0, cursorState.utf16Offset), ns.length)
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: NSRange(location: safeLoc, length: 0), with: chunk))

        let nextPos = safeLoc + (chunk as NSString).length
        cursorState.utf16Offset = nextPos
        requestCursorMove(to: nextPos)
        isDirty = true
        scheduleDirtyDraftSync()
        scheduleSyntaxHighlight(immediate: false)

        if !remaining.isEmpty {
            fimGhostAnchorOffset = nextPos
            fimGhostText = remaining
        } else {
            clearFimGhost()
        }
        return true
    }

    private func handleFimTypeThrough(_ typed: String) -> Bool {
        guard let ghost = fimGhostText, ghost.hasPrefix(typed) else {
            preserveFimGhostOnNextEdit = false
            clearFimGhost()
            return false
        }
        let nextRemaining = String(ghost.dropFirst(typed.count))
        if nextRemaining.isEmpty {
            preserveFimGhostOnNextEdit = false
            clearFimGhost()
        } else {
            preserveFimGhostOnNextEdit = true
            fimGhostAnchorOffset = (fimGhostAnchorOffset ?? cursorState.utf16Offset) + (typed as NSString).length
            fimGhostText = nextRemaining
        }
        return true
    }

    private func dismissActiveInlineOverlayOrFim() -> Bool {
        if fimGhostText != nil {
            clearFimGhost()
            return true
        }
        if isGoToLineOpen {
            isGoToLineOpen = false
            return true
        }
        if isSymbolOutlineOpen {
            isSymbolOutlineOpen = false
            return true
        }
        if isCodeActionsOpen {
            isCodeActionsOpen = false
            return true
        }
        if isCompletionsOverlayOpen {
            isCompletionsOverlayOpen = false
            return true
        }
        if lspHoverResult != nil {
            lspHoverResult = nil
            return true
        }
        if !lspDefinitions.isEmpty {
            lspDefinitions = []
            return true
        }
        if gutterDiagnosticPopover != nil {
            gutterDiagnosticPopover = nil
            return true
        }
        if isInlineAiEditOpen {
            closeInlineAiEdit()
            return true
        }
        if isMarkdownFindBarOpen {
            isMarkdownFindBarOpen = false
            markdownFindQuery = ""
            return true
        }
        return false
    }

    // MARK: - Rich Media & ANSI Log Tail Helpers

    private func loadRichMediaAsset(for modality: OrbitFileViewerModality) async {
        isLoadingMedia = true
        mediaLoadError = nil
        let targetPath = path

        guard let url = await store.resolveMediaURLAsync(pathOrUrl: targetPath) else {
            isLoadingMedia = false
            mediaLoadError = OrbitL10n.tr("Could not resolve media URL for this workspace file")
            return
        }
        guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
        resolvedMediaURL = url

        switch modality {
        case .image:
            let fetchURL = OrbitMacMediaURLHelper.imagePreviewURL(from: url, maxEdge: 1920) ?? url
            do {
                let (data, _) = try await URLSession.shared.data(from: fetchURL)
                guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
                if let img = NSImage(data: data) {
                    loadedImage = img
                } else {
                    mediaLoadError = OrbitL10n.tr("Unsupported image format")
                }
            } catch {
                if !Task.isCancelled {
                    mediaLoadError = error.localizedDescription
                }
            }

        case .pdf:
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
                if let doc = PDFDocument(data: data) {
                    loadedPDF = doc
                    pdfPageCount = doc.pageCount
                    pdfCurrentPage = doc.pageCount > 0 ? 1 : 0
                } else {
                    mediaLoadError = OrbitL10n.tr("Unable to parse PDF document")
                }
            } catch {
                if !Task.isCancelled {
                    mediaLoadError = error.localizedDescription
                }
            }

        case .video, .audio:
            teardownAVPlayer()
            let player = AVPlayer(url: url)
            avPlayer = player
            avPlaybackSeconds = 0
            let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
            avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                let secs = CMTimeGetSeconds(time)
                if secs.isFinite && secs >= 0 {
                    Task { @MainActor in
                        avPlaybackSeconds = secs
                    }
                }
            }

        default:
            break
        }
        isLoadingMedia = false
    }

    private func teardownAVPlayer() {
        if let player = avPlayer, let observer = avTimeObserver {
            player.removeTimeObserver(observer)
        }
        avTimeObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
        avPlaybackSeconds = 0
    }

    private func updateAnsiTailPolling(enabled: Bool) {
        ansiTailTask?.cancel()
        ansiTailTask = nil
        guard enabled else { return }
        let targetPath = path
        ansiTailTask = Task { @MainActor in
            while !Task.isCancelled && isAnsiTailFollow && documentBox.activePath == targetPath {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, isAnsiTailFollow, documentBox.activePath == targetPath else { return }
                pollAnsiTailOnce()
            }
        }
    }

    private func pollAnsiTailOnce() {
        guard let core = store.session?.core, let hostId = store.fleet.selectedHostId else { return }
        let cwd = store.activeCwd
        let targetPath = path
        Task { @MainActor in
            let fetched: FfiWorkspaceFile? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                do {
                    return try core.readWorkspaceFileRequest(
                        req: FfiReadWorkspaceFileRequest(
                            hostId: hostId,
                            cwd: cwd,
                            path: targetPath,
                            offsetBytes: nil,
                            maxBytes: 512_000,
                            expectedEtag: nil
                        )
                    )
                } catch {
                    return nil
                }
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath, let fetched else { return }
            loadedFile = fetched
            let normalized = OrbitCodeEditorLogic.normalizeToLF(fetched.content)
            if documentBox.text != normalized {
                documentBox.preserveUndoOnNextReplace = false
                documentBox.text = normalized
                externalDocumentVersion &+= 1
                loadedEtag = fetched.etag
            }
        }
    }

    // MARK: - Secondary File Actions

    private func askSideQuestionAboutFile() {
        let snippet = OrbitCodeEditorLogic.sideQuestionContextSnippet(
            path: path,
            text: documentBox.text,
            selectionStart: cursorState.utf16Offset,
            selectionLength: cursorState.selectionLength,
            lineStarts: documentBox.lineStartOffsets
        )
        store.openSideQuestionWithContext(
            title: OrbitL10n.tr("Side Question"),
            contextSnippet: snippet,
            seedQuestion: nil
        )
    }

    private func saveFileAsWithPanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = OrbitPathLogic.basename(path)
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        guard let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else {
            return
        }
        let currentModality = modality
        let textSnapshot = documentBox.text
        let lineEndingSnapshot = detectedLineEnding
        let targetPath = path

        panel.beginSheetModal(for: hostWindow) { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            Task { @MainActor in
                if currentModality == .code || currentModality == .markdown || currentModality == .ansiLog {
                    let content = OrbitCodeEditorLogic.applyLineEnding(textSnapshot, lineEnding: lineEndingSnapshot)
                    do {
                        try content.write(to: destinationURL, atomically: true, encoding: .utf8)
                        store.showToast(OrbitL10n.fmt("Saved to %@", destinationURL.lastPathComponent), style: .success)
                    } catch {
                        store.showToast(error.localizedDescription, style: .error)
                    }
                    return
                }

                guard let desktop = store.desktopBridge,
                      let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
                    store.showToast(OrbitL10n.tr("Connect a host to download remote media"), style: .warning)
                    return
                }
                let cwd = store.activeCwd
                let destPath = destinationURL.path
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.saveMediaFile(hostId: hostId, cwd: cwd, path: targetPath, destinationPath: destPath)
                    }
                    store.showToast(OrbitL10n.fmt("Saved to %@", destinationURL.lastPathComponent), style: .success)
                } catch {
                    store.showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    private func openCurrentFileExternally() {
        if isLocalHost {
            let abs = OrbitMacFilesExplorerTreeLogic.absolutePath(for: path, cwd: store.activeCwd, expandTilde: true)
            let preferred = preferences.preferredExternalEditor
            if OrbitExternalEditorService.open(
                path: abs,
                line: cursorState.line,
                preferredEditorId: preferred.isEmpty ? nil : preferred
            ) {
                return
            }
            if OrbitExternalEditorService.openLocalFileExternally(abs) {
                return
            }
        }
        guard let desktop = store.desktopBridge,
              let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId else {
            store.showToast(OrbitL10n.tr("Unable to open file externally"), style: .warning)
            return
        }
        let cwd = store.activeCwd
        let targetPath = path
        Task { @MainActor in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openLocalFileExternally(hostId: hostId, cwd: cwd, rawPath: targetPath)
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func revealCurrentFileInFinder() {
        guard isLocalHost else { return }
        let abs = OrbitMacFilesExplorerTreeLogic.absolutePath(for: path, cwd: store.activeCwd, expandTilde: true)
        if !OrbitExternalEditorService.revealInFinder(abs) {
            store.showToast(OrbitL10n.tr("File not found on local disk"), style: .warning)
        }
    }

    private func reloadFileFromDisk() {
        if isDirty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = OrbitL10n.tr("Discard unsaved changes?")
            alert.informativeText = OrbitL10n.fmt("Reloading %@ from disk will discard your unsaved edits.", OrbitPathLogic.basename(path))
            alert.addButton(withTitle: OrbitL10n.tr("Reload & Discard"))
            alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
            if let destructive = alert.buttons.first {
                destructive.hasDestructiveAction = true
            }
            guard let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else {
                return
            }
            alert.beginSheetModal(for: hostWindow) { response in
                guard response == .alertFirstButtonReturn else { return }
                Task { @MainActor in
                    await performReloadFromDisk()
                }
            }
            return
        }
        Task { @MainActor in
            await performReloadFromDisk()
        }
    }

    private func performReloadFromDisk() async {
        let targetPath = path
        let targetDraftKey = draftKey
        store.ui.dirtyFileDraftsByKey.removeValue(forKey: targetDraftKey)
        let reloaded = await store.loadFilePreviewReturning(path: targetPath)
        guard documentBox.activePath == targetPath else { return }
        if let reloaded {
            loadedFile = reloaded
        }
        hydrateFromLoadedFile(force: true)
        refreshDiagnostics()
    }

    private func cancelAllTasks() {
        diagnosticsTask?.cancel()
        fimTask?.cancel()
        saveTask?.cancel()
        highlightTask?.cancel()
        draftSyncTask?.cancel()
        lspActionTask?.cancel()
        inlineAiTask?.cancel()
        focusClearTask?.cancel()
        ansiTailTask?.cancel()
        symbolOutlineTask?.cancel()
        lspServersTask?.cancel()
        markdownPreviewRefreshTask?.cancel()
    }
}
