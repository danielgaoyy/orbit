import Foundation

// MARK: - Canonical Shortcut Scopes & 26 Action IDs (`apps/desktop/src/lib/shortcut-registry.ts`)

public enum OrbitShortcutScope: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case global
    case stage
    case approvals
    case panels
    case composer
}

public enum OrbitShortcutActionId: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    // Global / Navigation (10)
    case commandPalette = "command_palette"
    case openWorkspaceDirectory = "open_workspace_directory"
    case prevWorkspaceSession = "prev_workspace_session"
    case nextWorkspaceSession = "next_workspace_session"
    case find = "find"
    case sidebarFilter = "sidebar_filter"
    case openSettings = "open_settings"
    case newConversation = "new_conversation"
    case openGlobalOverview = "open_global_overview"
    case nextAttention = "next_attention"

    // Panels (10)
    case toggleSidebar = "toggle_sidebar"
    case toggleSidePanel = "toggle_side_panel"
    case newSideTab = "new_side_tab"
    case reopenClosedSideTab = "reopen_closed_side_tab"
    case toggleOverviewHud = "toggle_overview_hud"
    case quickOpenFile = "quick_open_file"
    case toggleDiff = "toggle_diff"
    case toggleTerminal = "toggle_terminal"
    case toggleSideQuestion = "toggle_side_question"
    case openExternalEditor = "open_external_editor"

    // Composer (1)
    case cycleMode = "cycle_mode"

    // Approvals (5)
    case approveAllow = "approve_allow"
    case approveAlways = "approve_always"
    case approveDeny = "approve_deny"
    case approvalPrev = "approval_prev"
    case approvalNext = "approval_next"
}

// MARK: - Key Modifiers & Key Chord

public struct OrbitKeyModifiers: OptionSet, Codable, Equatable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Command (`⌘`) on macOS, Ctrl on Windows/Linux.
    public static let mod = OrbitKeyModifiers(rawValue: 1 << 0)
    /// Control (`⌃`).
    public static let control = OrbitKeyModifiers(rawValue: 1 << 1)
    /// Option / Alt (`⌥`).
    public static let option = OrbitKeyModifiers(rawValue: 1 << 2)
    /// Shift (`⇧`).
    public static let shift = OrbitKeyModifiers(rawValue: 1 << 3)
}

public struct OrbitKeyChord: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public let modifiers: OrbitKeyModifiers

    public init(key: String, modifiers: OrbitKeyModifiers) {
        self.key = key
        self.modifiers = modifiers
    }

    /// Parses canonical or user-authored chords such as `"Mod+Shift+F"`, `"cmd+alt+arrowleft"`,
    /// or macOS glyph chords such as `"⌘⇧F"`. Returns `nil` if invalid or modifier-only.
    public init?(rawChord: String) {
        guard let parsed = OrbitShortcutRegistryLogic.parseChord(rawChord) else {
            return nil
        }
        self = parsed
    }

    public var canonicalString: String {
        var tokens: [String] = []
        if modifiers.contains(.mod) { tokens.append("Mod") }
        if modifiers.contains(.control) { tokens.append("Ctrl") }
        if modifiers.contains(.option) { tokens.append("Alt") }
        if modifiers.contains(.shift) { tokens.append("Shift") }
        tokens.append(key)
        return tokens.joined(separator: "+")
    }

    public var macDisplayString: String {
        displayString(isMac: true)
    }

    public func displayString(isMac: Bool = true) -> String {
        var parts: [String] = []
        if modifiers.contains(.mod) { parts.append(isMac ? "⌘" : "Ctrl+") }
        if modifiers.contains(.control) { parts.append(isMac ? "⌃" : "Ctrl+") }
        if modifiers.contains(.option) { parts.append(isMac ? "⌥" : "Alt+") }
        if modifiers.contains(.shift) { parts.append(isMac ? "⇧" : "Shift+") }

        let keyDisplay: String
        switch key {
        case "Backspace":
            keyDisplay = isMac ? "⌫" : "Backspace"
        case "Delete":
            keyDisplay = isMac ? "⌦" : "Del"
        case "Enter":
            keyDisplay = isMac ? "↵" : "Enter"
        case "Escape":
            keyDisplay = "Esc"
        case "ArrowUp":
            keyDisplay = "↑"
        case "ArrowDown":
            keyDisplay = "↓"
        case "ArrowLeft":
            keyDisplay = "←"
        case "ArrowRight":
            keyDisplay = "→"
        default:
            keyDisplay = key
        }
        parts.append(keyDisplay)

        if isMac {
            return parts.joined()
        }
        var out = ""
        for (idx, part) in parts.enumerated() {
            out += part
            if idx < parts.count - 1 && !part.hasSuffix("+") {
                out += "+"
            }
        }
        return out
    }

    public func isOsReserved(isMac: Bool = true) -> Bool {
        OrbitShortcutRegistryLogic.isOsReservedChord(self, isMac: isMac)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = OrbitKeyChord(rawChord: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid OrbitKeyChord: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(canonicalString)
    }
}

public struct OrbitShortcutActionDefinition: Identifiable, Equatable, Hashable, Sendable {
    public let id: OrbitShortcutActionId
    public let scope: OrbitShortcutScope
    public let groupKey: String
    public let labelKey: String
    public let defaultChord: OrbitKeyChord
    public let altDefaultChord: OrbitKeyChord?

    public init(
        id: OrbitShortcutActionId,
        scope: OrbitShortcutScope,
        groupKey: String,
        labelKey: String,
        defaultChord: OrbitKeyChord,
        altDefaultChord: OrbitKeyChord? = nil
    ) {
        self.id = id
        self.scope = scope
        self.groupKey = groupKey
        self.labelKey = labelKey
        self.defaultChord = defaultChord
        self.altDefaultChord = altDefaultChord
    }
}

// MARK: - Shortcut Registry Logic

public enum OrbitShortcutRegistryLogic {
    private static let modifierOnlyKeys: Set<String> = [
        "Meta", "Control", "Alt", "Shift", "OS", "AltGraph",
    ]

    private static let codeToKeyFallback: [String: String] = [
        "Backquote": "`",
        "Minus": "-",
        "Equal": "=",
        "BracketLeft": "[",
        "BracketRight": "]",
        "Backslash": "\\",
        "Semicolon": ";",
        "Quote": "'",
        "Comma": ",",
        "Period": ".",
        "Slash": "/",
        "Space": "Space",
    ]

    /// Core OS-reserved chords forbidden for user rebinding on macOS & desktop.
    public static let osReservedChords: Set<String> = [
        "Mod+Q",
        "Mod+W",
        "Mod+H",
        "Mod+M",
        "Mod+C",
        "Mod+V",
        "Mod+X",
        "Mod+A",
        "Mod+Z",
        "Mod+=",
        "Mod+-",
        "Mod+0",
        "Mod+Shift+D",
        "Mod+Alt+D",
        "Mod+Enter",
        "Shift+Enter",
        "Mod+Shift+Enter",
    ]

    private static let nonMacExtraReservedChords: Set<String> = [
        "Mod+R",
        "Mod+U",
        "Alt+ArrowLeft",
        "Alt+ArrowRight",
        "Mod+Shift+C",
        "Mod+Shift+V",
        "Mod+Shift+K",
    ]

    /// All 26 canonical Orbit shortcut definitions in exact Desktop registry order.
    public static let actions: [OrbitShortcutActionDefinition] = [
        // Global / Navigation
        OrbitShortcutActionDefinition(
            id: .commandPalette,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scCommandPalette",
            defaultChord: OrbitKeyChord(key: "K", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .openWorkspaceDirectory,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scWorkspaceDirectory",
            defaultChord: OrbitKeyChord(key: "E", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .prevWorkspaceSession,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scPrevWorkspaceSession",
            defaultChord: OrbitKeyChord(key: "ArrowLeft", modifiers: [.mod, .option]),
            altDefaultChord: OrbitKeyChord(key: "Tab", modifiers: [.control, .shift])
        ),
        OrbitShortcutActionDefinition(
            id: .nextWorkspaceSession,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scNextWorkspaceSession",
            defaultChord: OrbitKeyChord(key: "ArrowRight", modifiers: [.mod, .option]),
            altDefaultChord: OrbitKeyChord(key: "Tab", modifiers: [.control])
        ),
        OrbitShortcutActionDefinition(
            id: .find,
            scope: .stage,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scFilterConversations",
            defaultChord: OrbitKeyChord(key: "F", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .sidebarFilter,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scFilterSidebar",
            defaultChord: OrbitKeyChord(key: "F", modifiers: [.mod, .shift])
        ),
        OrbitShortcutActionDefinition(
            id: .openSettings,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scSettings",
            defaultChord: OrbitKeyChord(key: ",", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .newConversation,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scNewConversation",
            defaultChord: OrbitKeyChord(key: "N", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .openGlobalOverview,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scGlobalOverview",
            defaultChord: OrbitKeyChord(key: "O", modifiers: [.mod, .shift])
        ),
        OrbitShortcutActionDefinition(
            id: .nextAttention,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: "settings.scNextApproval",
            defaultChord: OrbitKeyChord(key: "A", modifiers: [.mod, .shift])
        ),

        // Panels
        OrbitShortcutActionDefinition(
            id: .toggleSidebar,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scToggleSidebar",
            defaultChord: OrbitKeyChord(key: "B", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .toggleSidePanel,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scToggleSidePanel",
            defaultChord: OrbitKeyChord(key: "\\", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .newSideTab,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scNewSideTab",
            defaultChord: OrbitKeyChord(key: "T", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .reopenClosedSideTab,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scReopenClosedSideTab",
            defaultChord: OrbitKeyChord(key: "T", modifiers: [.mod, .shift])
        ),
        OrbitShortcutActionDefinition(
            id: .toggleOverviewHud,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scToggleOverview",
            defaultChord: OrbitKeyChord(key: "O", modifiers: [.mod, .option])
        ),
        OrbitShortcutActionDefinition(
            id: .quickOpenFile,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scQuickOpenFile",
            defaultChord: OrbitKeyChord(key: "P", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .toggleDiff,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scToggleDiff",
            defaultChord: OrbitKeyChord(key: "D", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .toggleTerminal,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scToggleTerminal",
            defaultChord: OrbitKeyChord(key: "J", modifiers: [.mod]),
            altDefaultChord: OrbitKeyChord(key: "`", modifiers: [.control])
        ),
        OrbitShortcutActionDefinition(
            id: .toggleSideQuestion,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scSideQuestion",
            defaultChord: OrbitKeyChord(key: ";", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .openExternalEditor,
            scope: .panels,
            groupKey: "settings.groupPanels",
            labelKey: "settings.scExternalEditor",
            defaultChord: OrbitKeyChord(key: "O", modifiers: [.mod])
        ),

        // Composer
        OrbitShortcutActionDefinition(
            id: .cycleMode,
            scope: .composer,
            groupKey: "settings.groupComposer",
            labelKey: "settings.scCyclePermissions",
            defaultChord: OrbitKeyChord(key: "Tab", modifiers: [.shift])
        ),

        // Approvals
        OrbitShortcutActionDefinition(
            id: .approveAllow,
            scope: .approvals,
            groupKey: "settings.groupApprovals",
            labelKey: "settings.scAllow",
            defaultChord: OrbitKeyChord(key: "Y", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .approveAlways,
            scope: .approvals,
            groupKey: "settings.groupApprovals",
            labelKey: "settings.scAlwaysAllow",
            defaultChord: OrbitKeyChord(key: "Y", modifiers: [.mod, .shift])
        ),
        OrbitShortcutActionDefinition(
            id: .approveDeny,
            scope: .approvals,
            groupKey: "settings.groupApprovals",
            labelKey: "settings.scDeny",
            defaultChord: OrbitKeyChord(key: "Backspace", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .approvalPrev,
            scope: .approvals,
            groupKey: "settings.groupApprovals",
            labelKey: "settings.scPrevApproval",
            defaultChord: OrbitKeyChord(key: "[", modifiers: [.mod])
        ),
        OrbitShortcutActionDefinition(
            id: .approvalNext,
            scope: .approvals,
            groupKey: "settings.groupApprovals",
            labelKey: "settings.scNextApprovalInQueue",
            defaultChord: OrbitKeyChord(key: "]", modifiers: [.mod])
        ),
    ]

    public static let actionMap: [OrbitShortcutActionId: OrbitShortcutActionDefinition] = {
        var map: [OrbitShortcutActionId: OrbitShortcutActionDefinition] = [:]
        map.reserveCapacity(actions.count)
        for def in actions {
            map[def.id] = def
        }
        return map
    }()

    public static func definition(for id: OrbitShortcutActionId) -> OrbitShortcutActionDefinition {
        if let found = actionMap[id] {
            return found
        }
        return OrbitShortcutActionDefinition(
            id: id,
            scope: .global,
            groupKey: "settings.groupNavigation",
            labelKey: id.rawValue,
            defaultChord: OrbitKeyChord(key: "K", modifiers: [.mod])
        )
    }

    private static func isFunctionKey(_ key: String) -> Bool {
        guard key.hasPrefix("F") || key.hasPrefix("f") else { return false }
        guard let num = Int(key.dropFirst()), (1...12).contains(num) else { return false }
        return key.count == (num >= 10 ? 3 : 2)
    }

    public static func normalizeBaseKey(_ rawKey: String, rawCode: String? = nil) -> String? {
        if rawKey.isEmpty || modifierOnlyKeys.contains(rawKey) {
            return nil
        }

        if let rawCode {
            if rawCode.hasPrefix("Key"), rawCode.count == 4,
               let letter = rawCode.last, letter.isASCII && letter.isUppercase,
               !(rawKey.count == 1 && rawKey.first?.isASCII == true && rawKey.first?.isLetter == true)
            {
                return String(letter)
            }
            if rawCode.hasPrefix("Digit"), rawCode.count == 6,
               let digit = rawCode.last, digit.isASCII && digit.isNumber,
               !(rawKey.count == 1 && rawKey.first?.isASCII == true && rawKey.first?.isNumber == true)
            {
                return String(digit)
            }
            if let fallback = codeToKeyFallback[rawCode] {
                let isPrintableAscii = rawKey.count == 1 && (rawKey.unicodeScalars.first.map { $0.value >= 0x20 && $0.value <= 0x7E } ?? false)
                if !isPrintableAscii {
                    return fallback
                }
            }
        }

        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return rawKey == " " ? "Space" : nil
        }

        switch trimmed.lowercased() {
        case "space", "spacebar": return "Space"
        case "esc", "escape": return "Escape"
        case "return", "enter", "↵": return "Enter"
        case "backspace", "⌫": return "Backspace"
        case "delete", "del", "⌦": return "Delete"
        case "tab": return "Tab"
        case "arrowup", "up", "↑": return "ArrowUp"
        case "arrowdown", "down", "↓": return "ArrowDown"
        case "arrowleft", "left", "←": return "ArrowLeft"
        case "arrowright", "right", "→": return "ArrowRight"
        default: break
        }

        if isFunctionKey(trimmed) {
            return trimmed.uppercased()
        }
        if trimmed.count == 1, let ch = trimmed.first {
            if ch.isASCII && ch.isLetter {
                return String(ch).uppercased()
            }
            return trimmed
        }
        return trimmed
    }

    public static func parseChord(_ raw: String) -> OrbitKeyChord? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Support compact macOS glyph notation such as "⌘⇧F" or "⌃⌥Space" without "+".
        let rawParts: [String]
        if !trimmed.contains("+") && trimmed.contains(where: { $0 == "⌘" || $0 == "⌃" || $0 == "⌥" || $0 == "⇧" }) {
            var expanded: [String] = []
            var rest = ""
            for ch in trimmed {
                if ch == "⌘" || ch == "⌃" || ch == "⌥" || ch == "⇧" {
                    if !rest.isEmpty {
                        expanded.append(rest)
                        rest = ""
                    }
                    expanded.append(String(ch))
                } else {
                    rest.append(ch)
                }
            }
            if !rest.isEmpty { expanded.append(rest) }
            rawParts = expanded
        } else {
            var splitParts = trimmed
                .split(separator: "+", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            // Preserve literal `+` base key in chords such as `"Mod++"` or `"Mod+Shift++"`.
            if splitParts.count >= 3,
               splitParts[splitParts.count - 1].isEmpty,
               splitParts[splitParts.count - 2].isEmpty {
                splitParts.removeLast(2)
                splitParts.append("+")
            }
            if splitParts.contains(where: \.isEmpty) {
                return nil
            }
            rawParts = splitParts
        }

        guard !rawParts.isEmpty else { return nil }

        var modifiers: OrbitKeyModifiers = []
        var baseKey: String?

        for part in rawParts {
            switch part.lowercased() {
            case "mod", "cmd", "command", "meta", "⌘":
                modifiers.insert(.mod)
            case "ctrl", "control", "⌃":
                modifiers.insert(.control)
            case "alt", "opt", "option", "⌥":
                modifiers.insert(.option)
            case "shift", "⇧":
                modifiers.insert(.shift)
            default:
                // Reject multi-key chords such as "Mod+A+B" (only a single base key is valid).
                guard baseKey == nil, let normalized = normalizeBaseKey(part) else {
                    return nil
                }
                baseKey = normalized
            }
        }

        guard let key = baseKey else { return nil }
        if modifiers.isEmpty && !isFunctionKey(key) {
            return nil
        }
        return OrbitKeyChord(key: key, modifiers: modifiers)
    }

    public static func normalizeChord(_ raw: String) -> String? {
        parseChord(raw)?.canonicalString
    }

    private static func physicalCanonical(_ chord: OrbitKeyChord, isMac: Bool) -> String {
        if isMac {
            return chord.canonicalString
        }
        var mods = chord.modifiers
        if mods.contains(.control) {
            mods.remove(.control)
            mods.insert(.mod)
        }
        return OrbitKeyChord(key: chord.key, modifiers: mods).canonicalString
    }

    public static func isOsReservedChord(_ chord: OrbitKeyChord, isMac: Bool = true) -> Bool {
        let key = physicalCanonical(chord, isMac: isMac)
        if osReservedChords.contains(key) {
            return true
        }
        // Mod+1 ... Mod+9 (tab/window switching reserved)
        if key.hasPrefix("Mod+"), key.count == 5,
           let last = key.last, last >= "1" && last <= "9"
        {
            return true
        }
        if !isMac {
            if nonMacExtraReservedChords.contains(key) {
                return true
            }
            if chord.key == "F5" || chord.key == "F7" || chord.key == "F11" {
                return true
            }
        }
        return false
    }

    public static func isOsReservedChord(_ rawChord: String, isMac: Bool = true) -> Bool {
        guard let parsed = parseChord(rawChord) else { return false }
        return isOsReservedChord(parsed, isMac: isMac)
    }

    public static func sanitizeCustomKeybindings(
        _ raw: [String: String],
        isMac: Bool = true
    ) -> [String: String] {
        var out: [String: String] = [:]
        for (rawAction, rawChord) in raw {
            guard let actionId = OrbitShortcutActionId(rawValue: rawAction),
                  let def = actionMap[actionId],
                  let parsed = parseChord(rawChord),
                  !isOsReservedChord(parsed, isMac: isMac)
            else {
                continue
            }
            if parsed != def.defaultChord {
                out[actionId.rawValue] = parsed.canonicalString
            }
        }
        return out
    }

    public static func effectiveChord(
        for actionId: OrbitShortcutActionId,
        customKeybindings: [String: String] = [:],
        isMac: Bool = true
    ) -> OrbitKeyChord {
        let def = definition(for: actionId)
        if let rawOverride = customKeybindings[actionId.rawValue],
           let parsed = parseChord(rawOverride),
           !isOsReservedChord(parsed, isMac: isMac)
        {
            return parsed
        }
        return def.defaultChord
    }

    public static func displayString(
        for actionId: OrbitShortcutActionId,
        customKeybindings: [String: String] = [:],
        isMac: Bool = true
    ) -> String {
        effectiveChord(for: actionId, customKeybindings: customKeybindings, isMac: isMac)
            .displayString(isMac: isMac)
    }

    public static func findConflicts(
        for actionId: OrbitShortcutActionId,
        candidateChord: String,
        customKeybindings: [String: String] = [:],
        isMac: Bool = true
    ) -> [OrbitShortcutActionDefinition] {
        guard let parsedCandidate = parseChord(candidateChord) else { return [] }
        let candidatePhysical = physicalCanonical(parsedCandidate, isMac: isMac)
        var conflicts: [OrbitShortcutActionDefinition] = []

        for def in actions where def.id != actionId {
            let eff = effectiveChord(for: def.id, customKeybindings: customKeybindings, isMac: isMac)
            if physicalCanonical(eff, isMac: isMac) == candidatePhysical {
                conflicts.append(def)
                continue
            }
            if customKeybindings[def.id.rawValue] == nil,
               let alt = def.altDefaultChord,
               physicalCanonical(alt, isMac: isMac) == candidatePhysical
            {
                conflicts.append(def)
            }
        }
        return conflicts
    }

    /// Produces a new `custom_keybindings` map swapping `actionId` and `conflictActionId` cleanly.
    public static func swapBinding(
        actionId: OrbitShortcutActionId,
        candidateChord: String,
        conflictActionId: OrbitShortcutActionId,
        customKeybindings: [String: String] = [:],
        isMac: Bool = true
    ) -> [String: String] {
        guard let normCandidate = parseChord(candidateChord) else {
            return customKeybindings
        }
        let prevChordForTarget = effectiveChord(
            for: actionId,
            customKeybindings: customKeybindings,
            isMac: isMac
        )
        if isOsReservedChord(normCandidate, isMac: isMac)
            || isOsReservedChord(prevChordForTarget, isMac: isMac)
        {
            return customKeybindings
        }

        var next = customKeybindings
        let targetDef = definition(for: actionId)
        if normCandidate == targetDef.defaultChord {
            next.removeValue(forKey: actionId.rawValue)
        } else {
            next[actionId.rawValue] = normCandidate.canonicalString
        }

        let conflictDef = definition(for: conflictActionId)
        if prevChordForTarget == conflictDef.defaultChord {
            next.removeValue(forKey: conflictActionId.rawValue)
        } else {
            next[conflictActionId.rawValue] = prevChordForTarget.canonicalString
        }
        return next
    }

    // MARK: - JSON Round-Trip (`custom_keybindings`)

    public static func encodeCustomKeybindingsJSON(
        _ bindings: [String: String],
        isMac: Bool = true
    ) throws -> String {
        let sanitized = sanitizeCustomKeybindings(bindings, isMac: isMac)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(sanitized)
        return String(decoding: data, as: UTF8.self)
    }

    public static func decodeCustomKeybindingsJSON(
        _ json: String,
        isMac: Bool = true
    ) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            return [:]
        }
        return sanitizeCustomKeybindings(decoded, isMac: isMac)
    }
}
