import SwiftUI

// MARK: - Complete Slash & Mention Icon Parity (iOS 16.4+ SF Symbols)

private enum ComposerAutocompleteIcons {
    static func slashIcon(for cmd: FfiSlashCommand) -> String {
        let iconKey = cmd.iconKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let mapped = iconForKey(iconKey) {
            return mapped
        }
        let id = cmd.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let mapped = iconForKey(id) {
            return mapped
        }
        return OrbitComposerLogic.iconName(forSlashCommandId: cmd.id)
    }

    private static func iconForKey(_ key: String) -> String? {
        switch key {
        case "fork":
            return "arrow.triangle.branch"
        case "question", "btw":
            return "bubble.left.and.bubble.right"
        case "plan":
            return "list.bullet.clipboard"
        case "goal":
            return "target"
        case "review":
            return "doc.text.magnifyingglass"
        case "diff":
            return "arrow.left.arrow.right"
        case "files", "file":
            return "folder"
        case "browser":
            return "globe"
        case "compact":
            return "arrow.down.right.and.arrow.up.left"
        case "export":
            return "square.and.arrow.up"
        case "copy":
            return "doc.on.doc"
        case "zap", "fast":
            return "bolt.fill"
        case "orbit":
            return "square.3.layers.3d"
        case "orbit-handoff":
            return "paperplane"
        case "orbit-committee":
            return "person.3"
        case "orbit-advisor":
            return "sparkles"
        case "shield", "ask", "supervised":
            return "shield"
        case "shield_check", "auto":
            return "checkmark.shield"
        case "file_pen", "edits":
            return "square.and.pencil"
        case "shield_off", "full", "full_access", "bypass", "yolo":
            return "shield.slash"
        case "terminal", "pty":
            return "terminal"
        case "new":
            return "plus.bubble"
        case "settings":
            return "gearshape"
        case "clear":
            return "trash"
        case "board":
            return "rectangle.3.group"
        case "subagents":
            return "person.2"
        case "model":
            return "cpu"
        case "effort":
            return "dial.medium"
        default:
            return nil
        }
    }

    static func mentionIcon(for item: FfiMentionCandidate) -> String {
        if OrbitComposerLogic.isPeerMentionCandidate(kind: item.kind, key: item.key) {
            return OrbitComposerLogic.isAllPeerMention(key: item.key, handle: item.title) ? "person.3" : "at"
        }
        switch item.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "staged":
            return "arrow.left.arrow.right"
        case "git_diff":
            return "doc.badge.plus"
        case "terminal":
            return "terminal"
        case "folder", "folder_hint":
            return "folder"
        case "web", "web_hint":
            return "globe"
        case "path_rule":
            return "book.closed"
        case "pr":
            return "arrow.triangle.pull"
        case "symbol":
            return "curlybraces"
        default:
            return OrbitFormatters.semanticFileIcon(for: item.title)
        }
    }
}

// MARK: - Shared Liquid Glass Autocomplete Container & Row Button Style

private struct ComposerAutocompleteRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    let activeFill: Color
    let pressedFill: Color

    private static let innerCornerRadius: CGFloat = 14

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: Self.innerCornerRadius, style: .continuous)
                    .fill(
                        configuration.isPressed
                            ? pressedFill
                            : (isSelected ? activeFill : Color.clear)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: Self.innerCornerRadius, style: .continuous))
    }
}

private struct ComposerAutocompleteContainer<Content: View>: View {
    private static var outerCornerRadius: CGFloat { 18 }
    private static var outerInset: CGFloat { 4 }

    let rowCount: Int
    let rowHeight: CGFloat
    let maxHeight: CGFloat
    let scrollTargetId: String?
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let padding = Self.outerInset * 2
        let layout = OrbitDockLayoutLogic.computeAutocompleteListHeight(
            rowCount: rowCount,
            rowHeight: rowHeight,
            padding: padding,
            maxHeight: maxHeight
        )
        let snappedHeight: CGFloat = {
            guard layout.scrollEnabled, rowHeight > 1, maxHeight >= rowHeight + padding else {
                return layout.height
            }
            let wholeRows = max(1, floor((maxHeight - padding) / rowHeight))
            return min(layout.height, wholeRows * rowHeight + padding)
        }()
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    content()
                }
                .padding(Self.outerInset)
            }
            .scrollDismissesKeyboard(.never)
            .scrollDisabled(!layout.scrollEnabled)
            .orbitSoftScrollEdgeEffect()
            .frame(height: snappedHeight)
            .orbitGlassSurface(
                in: RoundedRectangle(cornerRadius: Self.outerCornerRadius, style: .continuous),
                interactive: false,
                fallbackFill: palette.elevated,
                fallbackBorder: palette.hairline,
                fallbackShadowOpacity: palette.isDark ? 0.28 : 0.08
            )
            .onChange(of: scrollTargetId) { _, targetId in
                guard let targetId else { return }
                proxy.scrollTo(targetId)
            }
        }
    }
}

// MARK: - `/` Slash Command Panel

private struct SlashCommandRowView: View, Equatable {
    let command: FfiSlashCommand
    let iconName: String
    let isSelected: Bool
    let showsDivider: Bool
    let rowHeight: CGFloat
    let dividerThickness: CGFloat
    let palette: OrbitPalette

    @ScaledMetric(relativeTo: .body) private var iconPointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var commandPointSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .footnote) private var descriptionPointSize: CGFloat = 12.5

    static func == (lhs: SlashCommandRowView, rhs: SlashCommandRowView) -> Bool {
        lhs.command == rhs.command
            && lhs.iconName == rhs.iconName
            && lhs.isSelected == rhs.isSelected
            && lhs.showsDivider == rhs.showsDivider
            && lhs.rowHeight == rhs.rowHeight
            && lhs.dividerThickness == rhs.dividerThickness
            && lhs.palette == rhs.palette
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: min(iconPointSize, 22), weight: .medium))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                .frame(width: 22, alignment: .center)
                .accessibilityHidden(true)

            Text(command.command)
                .font(.system(size: min(commandPointSize, 22), weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)

            if !command.description.isEmpty {
                let cleanDesc = OrbitL10n.tr(
                    command.description.replacingOccurrences(of: "`", with: "")
                )
                Text(cleanDesc)
                    .font(.system(size: min(descriptionPointSize, 20), weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(minHeight: rowHeight, alignment: .center)
        .overlay(alignment: .bottom) {
            if showsDivider {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: dividerThickness)
                    .padding(.leading, 42)
                    .padding(.trailing, 10)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Lightweight Liquid Glass `/` command panel aligned with Desktop `SlashCommandMenu`.
struct ComposerSlashCommandPanel: View, Equatable {
    let commands: [FfiSlashCommand]
    var maxHeight: CGFloat = 176
    var selectedIndex: Int? = nil
    let onSelect: (FfiSlashCommand) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var scaledRowHeight: CGFloat = 44

    static func == (lhs: ComposerSlashCommandPanel, rhs: ComposerSlashCommandPanel) -> Bool {
        lhs.commands == rhs.commands
            && lhs.maxHeight == rhs.maxHeight
            && lhs.selectedIndex == rhs.selectedIndex
    }

    private var rowHeight: CGFloat {
        max(OrbitSpacing.hitTarget, ceil(min(scaledRowHeight, 60)))
    }

    private var activeCommandId: String? {
        guard let selectedIndex, commands.indices.contains(selectedIndex) else { return nil }
        return commands[selectedIndex].id
    }

    var body: some View {
        let dividerThickness = 1.0 / max(displayScale, 1.0)
        ComposerAutocompleteContainer(
            rowCount: commands.count,
            rowHeight: rowHeight,
            maxHeight: maxHeight,
            scrollTargetId: activeCommandId
        ) {
            ForEach(Array(commands.enumerated()), id: \.element.id) { index, cmd in
                let isSelected = selectedIndex == index
                let showsDivider = index < commands.count - 1
                    && !isSelected
                    && selectedIndex != index + 1
                Button {
                    onSelect(cmd)
                } label: {
                    SlashCommandRowView(
                        command: cmd,
                        iconName: ComposerAutocompleteIcons.slashIcon(for: cmd),
                        isSelected: isSelected,
                        showsDivider: showsDivider,
                        rowHeight: rowHeight,
                        dividerThickness: dividerThickness,
                        palette: palette
                    )
                    .equatable()
                }
                .buttonStyle(
                    ComposerAutocompleteRowButtonStyle(
                        isSelected: isSelected,
                        activeFill: palette.activeRowFill,
                        pressedFill: palette.subtleFill
                    )
                )
                .id(cmd.id)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    cmd.description.isEmpty
                        ? cmd.command
                        : "\(cmd.command), \(OrbitL10n.tr(cmd.description.replacingOccurrences(of: "`", with: "")))"
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

// MARK: - `@` Mention Panel

private struct MentionCandidateRowView: View, Equatable {
    let item: FfiMentionCandidate
    let iconName: String
    let isSelected: Bool
    let showsDivider: Bool
    let rowHeight: CGFloat
    let dividerThickness: CGFloat
    let palette: OrbitPalette

    @ScaledMetric(relativeTo: .body) private var iconPointSize: CGFloat = 15
    @ScaledMetric(relativeTo: .subheadline) private var titlePointSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .footnote) private var subtitlePointSize: CGFloat = 12.5
    @ScaledMetric(relativeTo: .caption) private var fileSubtitlePointSize: CGFloat = 12
    @ScaledMetric(relativeTo: .caption2) private var badgePointSize: CGFloat = 10.5

    static func == (lhs: MentionCandidateRowView, rhs: MentionCandidateRowView) -> Bool {
        lhs.item == rhs.item
            && lhs.iconName == rhs.iconName
            && lhs.isSelected == rhs.isSelected
            && lhs.showsDivider == rhs.showsDivider
            && lhs.rowHeight == rhs.rowHeight
            && lhs.dividerThickness == rhs.dividerThickness
            && lhs.palette == rhs.palette
    }

    private var normalizedKind: String {
        item.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        let kind = normalizedKind
        let isFile = kind == "file"
        let usesMiddleTruncationForTitle = isFile || kind == "folder" || kind == "web"
        let usesMiddleTruncationForSubtitle = isFile || kind == "web"

        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: min(iconPointSize, 22), weight: .medium))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgSecondary)
                .frame(width: 22, alignment: .center)
                .accessibilityHidden(true)

            let displayTitle: String = {
                switch kind {
                case "staged", "git_diff", "terminal", "folder_hint", "web_hint":
                    return OrbitL10n.tr(item.title)
                default:
                    return item.title
                }
            }()
            Text(displayTitle)
                .font(
                    .system(
                        size: min(titlePointSize, 22),
                        weight: .medium,
                        design: isFile ? .monospaced : .default
                    )
                )
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(usesMiddleTruncationForTitle ? .middle : .tail)
                .layoutPriority(1)

            if !item.subtitle.isEmpty {
                let displaySubtitle = isFile
                    ? item.subtitle
                    : OrbitL10n.tr(item.subtitle.replacingOccurrences(of: "`", with: ""))
                Text(displaySubtitle)
                    .font(
                        .system(
                            size: isFile ? min(fileSubtitlePointSize, 19) : min(subtitlePointSize, 20),
                            weight: .regular,
                            design: isFile ? .monospaced : .default
                        )
                    )
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(usesMiddleTruncationForSubtitle ? .middle : .tail)
            }

            Spacer(minLength: item.gitStatus.isEmpty ? 0 : 4)

            if !item.gitStatus.isEmpty {
                Text(item.gitStatus)
                    .font(.system(size: min(badgePointSize, 16), weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .fixedSize()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(minHeight: rowHeight, alignment: .center)
        .overlay(alignment: .bottom) {
            if showsDivider {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: dividerThickness)
                    .padding(.leading, 42)
                    .padding(.trailing, 10)
                    .allowsHitTesting(false)
            }
        }
    }
}

/// Lightweight Liquid Glass `@` mention panel aligned with Desktop `MentionMenu`.
struct ComposerMentionPanel: View, Equatable {
    let candidates: [FfiMentionCandidate]
    var maxHeight: CGFloat = 176
    var selectedIndex: Int? = nil
    let onSelect: (FfiMentionCandidate) -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var scaledRowHeight: CGFloat = 44

    static func == (lhs: ComposerMentionPanel, rhs: ComposerMentionPanel) -> Bool {
        lhs.candidates == rhs.candidates
            && lhs.maxHeight == rhs.maxHeight
            && lhs.selectedIndex == rhs.selectedIndex
    }

    private var rowHeight: CGFloat {
        max(OrbitSpacing.hitTarget, ceil(min(scaledRowHeight, 60)))
    }

    private var activeCandidateId: String? {
        guard let selectedIndex, candidates.indices.contains(selectedIndex) else { return nil }
        return candidates[selectedIndex].id
    }

    private func accessibilityLabel(for item: FfiMentionCandidate) -> String {
        var parts = [item.title]
        if !item.subtitle.isEmpty {
            parts.append(item.subtitle)
        }
        if !item.gitStatus.isEmpty {
            parts.append(item.gitStatus)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let dividerThickness = 1.0 / max(displayScale, 1.0)
        ComposerAutocompleteContainer(
            rowCount: candidates.count,
            rowHeight: rowHeight,
            maxHeight: maxHeight,
            scrollTargetId: activeCandidateId
        ) {
            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, item in
                let isSelected = selectedIndex == index
                let showsDivider = index < candidates.count - 1
                    && !isSelected
                    && selectedIndex != index + 1
                Button {
                    OrbitHaptics.trigger(.selection)
                    onSelect(item)
                } label: {
                    MentionCandidateRowView(
                        item: item,
                        iconName: ComposerAutocompleteIcons.mentionIcon(for: item),
                        isSelected: isSelected,
                        showsDivider: showsDivider,
                        rowHeight: rowHeight,
                        dividerThickness: dividerThickness,
                        palette: palette
                    )
                    .equatable()
                }
                .buttonStyle(
                    ComposerAutocompleteRowButtonStyle(
                        isSelected: isSelected,
                        activeFill: palette.activeRowFill,
                        pressedFill: palette.subtleFill
                    )
                )
                .id(item.id)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(accessibilityLabel(for: item))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}
