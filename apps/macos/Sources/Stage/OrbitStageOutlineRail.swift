import AppKit
import Foundation
import SwiftUI

// MARK: - Inline Outline Jump Rail Data Model (`apple-native-client-rfc.md` §7.2 Phase 2)

public struct OrbitStageOutlineEntry: Identifiable, Equatable, Sendable {
    public var id: String { turnKey }
    public let index: Int
    public let turnKey: String
    public let firstBlockKey: String
    public let title: String
    public let hasDiff: Bool
    public let hasError: Bool

    public init(
        index: Int,
        turnKey: String,
        firstBlockKey: String,
        title: String,
        hasDiff: Bool,
        hasError: Bool
    ) {
        self.index = index
        self.turnKey = turnKey
        self.firstBlockKey = firstBlockKey
        self.title = title
        self.hasDiff = hasDiff
        self.hasError = hasError
    }
}

public enum OrbitStageOutlineBuilder {
    /// Extracts a compact jump-rail outline from stage turns and flattened render entries.
    public static func build(
        turns: [FfiStageTurn],
        entries: [OrbitStageRenderEntry]
    ) -> [OrbitStageOutlineEntry] {
        var firstBlockByTurn: [String: String] = Dictionary(minimumCapacity: turns.count)
        for entry in entries where firstBlockByTurn[entry.turnKey] == nil {
            firstBlockByTurn[entry.turnKey] = entry.blockKey
        }

        var result: [OrbitStageOutlineEntry] = []
        result.reserveCapacity(turns.count)

        for (idx, turn) in turns.enumerated() {
            guard let firstBlockKey = firstBlockByTurn[turn.key] else { continue }
            let rawPrompt: String = {
                if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
                    let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                    return cleanDisplay.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : cleanDisplay
                }
                return ""
            }()
            let compactTitle: String = {
                let singleLine = rawPrompt
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty } ?? ""
                if singleLine.isEmpty {
                    return "Turn \(idx + 1)"
                }
                if singleLine.count > 52 {
                    return String(singleLine.prefix(51)) + "…"
                }
                return singleLine
            }()
            let hasDiff = !turn.turnDiffs.isEmpty
            let hasError = turn.hasError || turn.workSummaryIncludesFailure

            result.append(
                OrbitStageOutlineEntry(
                    index: idx + 1,
                    turnKey: turn.key,
                    firstBlockKey: firstBlockKey,
                    title: compactTitle,
                    hasDiff: hasDiff,
                    hasError: hasError
                )
            )
        }
        return result
    }
}

// MARK: - Raycast-Style Serene Trailing-Edge Jump Rail

struct OrbitStageOutlineRailView: View {
    let entries: [OrbitStageOutlineEntry]
    let activeTurnKey: String?
    @Bindable var preferences: OrbitMacWindowPreferences
    let onJumpToBlock: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered: Bool = false
    @State private var hoveredTurnKey: String?

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        if entries.count >= 2 {
            HStack(alignment: .center, spacing: 8) {
                if isHovered {
                    expandedPopover(palette: palette)
                        .transition(.opacity.combined(with: .move(edge: .trailing)))
                }

                VStack(alignment: .trailing, spacing: 5) {
                    ForEach(visibleTickEntries) { entry in
                        let isActive = entry.turnKey == activeTurnKey
                        let isTickHovered = entry.turnKey == hoveredTurnKey
                        Button {
                            onJumpToBlock(entry.firstBlockKey)
                        } label: {
                            Capsule(style: .continuous)
                                .fill(tickColor(entry: entry, isActive: isActive, isTickHovered: isTickHovered, palette: palette))
                                .frame(width: isActive ? 16 : (isTickHovered ? 13 : 9), height: isActive ? 3 : 2)
                                .padding(.vertical, 2)
                                .padding(.leading, 6)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            if hovering {
                                hoveredTurnKey = entry.turnKey
                            } else if hoveredTurnKey == entry.turnKey {
                                hoveredTurnKey = nil
                            }
                        }
                        .help("#\(entry.index) \(entry.title)")
                    }
                }
                .padding(.vertical, 10)
                .padding(.trailing, 8)
            }
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) {
                    isHovered = hovering
                }
            }
        }
    }

    /// Caps visible tick count to keep 1,000-turn sessions ultra-clean while keeping full scrollable popover.
    private var visibleTickEntries: [OrbitStageOutlineEntry] {
        guard entries.count > 36 else { return entries }
        let step = Double(entries.count - 1) / 35.0
        var sampled: [OrbitStageOutlineEntry] = []
        sampled.reserveCapacity(36)
        var lastIdx = -1
        for i in 0..<36 {
            let idx = min(entries.count - 1, Int((Double(i) * step).rounded()))
            if idx != lastIdx {
                sampled.append(entries[idx])
                lastIdx = idx
            }
        }
        return sampled
    }

    private func tickColor(
        entry: OrbitStageOutlineEntry,
        isActive: Bool,
        isTickHovered: Bool,
        palette: OrbitPalette
    ) -> Color {
        if isActive { return palette.accentSky }
        if isTickHovered { return palette.fgPrimary }
        if entry.hasError { return palette.danger.opacity(0.75) }
        if entry.hasDiff { return palette.direct.opacity(0.65) }
        return palette.fgMuted.opacity(0.38)
    }

    private func expandedPopover(palette: OrbitPalette) -> some View {
        OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.elevated) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(OrbitL10n.tr("Conversation Outline"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                    Spacer()
                    Text("\(entries.count)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)

                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 0.5)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in
                            let isActive = entry.turnKey == activeTurnKey
                            Button {
                                onJumpToBlock(entry.firstBlockKey)
                            } label: {
                                HStack(spacing: 6) {
                                    Text("\(entry.index)")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(isActive ? palette.accentSky : palette.fgMuted)
                                        .frame(width: 22, alignment: .trailing)
                                    Text(entry.title)
                                        .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                                        .foregroundStyle(isActive ? palette.fgPrimary : palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    if entry.hasError {
                                        Circle()
                                            .fill(palette.danger)
                                            .frame(width: 5, height: 5)
                                    } else if entry.hasDiff {
                                        Circle()
                                            .fill(palette.direct)
                                            .frame(width: 5, height: 5)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isActive ? palette.accentSky.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(5)
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(width: 244)
        .shadow(color: Color.black.opacity(0.28), radius: 14, y: 6)
    }
}
