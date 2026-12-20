import Foundation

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
                // Raw code completion starting with '{'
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
            let preview = (entry["preview_line"] as? String) ?? (entry["preview"] as? String)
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
