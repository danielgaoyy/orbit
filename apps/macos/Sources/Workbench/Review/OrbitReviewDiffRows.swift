import AppKit
import Foundation
import SwiftUI

// MARK: - Equatable 120Hz Unified Diff Line Row

struct OrbitUnifiedDiffLineRow: View, Equatable {
    let filePath: String
    let lineIndex: Int
    let line: FfiDiffLine
    let prefix: String
    let attributedContent: AttributedString
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let isSelectedForComment: Bool
    let isActiveFindMatch: Bool
    let hasFindMatch: Bool
    let isExpandedContext: Bool
    let palette: OrbitPalette
    let onAction: (OrbitDiffRowAction) -> Void

    @State private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filePath == rhs.filePath
            && lhs.lineIndex == rhs.lineIndex
            && lhs.line == rhs.line
            && lhs.prefix == rhs.prefix
            && lhs.attributedContent == rhs.attributedContent
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.wrapLines == rhs.wrapLines
            && lhs.isSelectedForComment == rhs.isSelectedForComment
            && lhs.isActiveFindMatch == rhs.isActiveFindMatch
            && lhs.hasFindMatch == rhs.hasFindMatch
            && lhs.isExpandedContext == rhs.isExpandedContext
            && lhs.palette == rhs.palette
    }

    private var lineSide: OrbitDiffSide {
        line.kind == .removed ? .old : .new
    }

    private var primaryLineNumber: Int? {
        (lineSide == .old ? line.oldLine : line.newLine).map(Int.init)
    }

    private var rowBackground: Color {
        if isSelectedForComment {
            return palette.accentSky.opacity(palette.isDark ? 0.16 : 0.12)
        }
        if isActiveFindMatch {
            return palette.warning.opacity(palette.isDark ? 0.14 : 0.12)
        }
        if isExpandedContext {
            return palette.drawer.opacity(0.45)
        }
        switch line.kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.subtleFill.opacity(0.55)
        case .meta, .context: return Color.clear
        }
    }

    var body: some View {
        let signGlyph: String = switch line.kind {
        case .added: "+"
        case .removed: "−"
        default: " "
        }
        let signColor: Color = switch line.kind {
        case .added: palette.added
        case .removed: palette.removed
        default: palette.fgFaint
        }

        HStack(alignment: .top, spacing: 0) {
            Rectangle()
                .fill(isSelectedForComment ? palette.accentSky : Color.clear)
                .frame(width: 2.5)

            Button {
                guard line.kind != .meta && !isExpandedContext else { return }
                let isShift = NSEvent.modifierFlags.contains(.shift)
                onAction(
                    .comment(
                        filePath: filePath,
                        lineIndex: lineIndex,
                        side: lineSide,
                        lineNumber: primaryLineNumber,
                        isShift: isShift
                    )
                )
            } label: {
                HStack(spacing: 4) {
                    Text(line.oldLine.map(String.init) ?? "")
                        .font(.system(size: 10.5, weight: isSelectedForComment ? .semibold : .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isSelectedForComment ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 30, alignment: .trailing)

                    Text(line.newLine.map(String.init) ?? "")
                        .font(.system(size: 10.5, weight: isSelectedForComment ? .semibold : .regular, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isSelectedForComment ? palette.fgPrimary : palette.fgFaint)
                        .frame(width: 30, alignment: .trailing)
                }
                .padding(.leading, 4)
                .padding(.trailing, 6)
            }
            .buttonStyle(.plain)
            .overlay(alignment: .leading) {
                if line.kind != .meta && !isExpandedContext && (isHovered || isSelectedForComment) {
                    Button {
                        let isShift = NSEvent.modifierFlags.contains(.shift)
                        onAction(
                            .comment(
                                filePath: filePath,
                                lineIndex: lineIndex,
                                side: lineSide,
                                lineNumber: primaryLineNumber,
                                isShift: isShift
                            )
                        )
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(isSelectedForComment ? palette.onPrimary : palette.fgPrimary)
                            .frame(width: 16, height: 16)
                            .background(
                                isSelectedForComment ? palette.accentSky : palette.elevated,
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(isSelectedForComment ? Color.clear : palette.borderStrong, lineWidth: 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, 2)
                    .help(OrbitL10n.tr("Add Inline Review Comment (⇧Click for multi-line range)"))
                }
            }
            .help(OrbitL10n.tr("Click line to comment, ⇧Click to extend range"))

            Rectangle()
                .fill(palette.hairline.opacity(0.65))
                .frame(width: 0.5)

            Text(signGlyph)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(signColor)
                .frame(width: 16, alignment: .center)

            Text(attributedContent)
                .lineLimit(wrapLines ? nil : 1)
                .fixedSize(horizontal: !wrapLines, vertical: wrapLines)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 2)
                .textSelection(.enabled)
        }
        .padding(.trailing, 8)
        .padding(.vertical, 2)
        .background(rowBackground)
        .overlay(alignment: .trailing) {
            if isHovered && line.kind != .meta {
                HStack(spacing: 3) {
                    Button {
                        onAction(
                            .quote(
                                filePath: filePath,
                                lineNumber: primaryLineNumber,
                                prefix: prefix,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "text.quote")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Quote to Composer"))

                    Button {
                        onAction(
                            .askBtw(
                                filePath: filePath,
                                lineNumber: primaryLineNumber,
                                prefix: prefix,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 20, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this line"))
                }
                .padding(.horizontal, 4)
                .background(palette.elevated.opacity(0.94), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 6)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Equatable 120Hz Side-by-Side Diff Line Row

struct OrbitSideBySideDiffLineRow: View, Equatable {
    let filePath: String
    let row: OrbitSideBySideDiffRow
    let leftAttributed: AttributedString?
    let rightAttributed: AttributedString?
    let columnWidth: CGFloat
    let horizontalOffset: CGFloat
    let codeFontSize: CGFloat
    let wrapLines: Bool
    let isLeftSelectedForComment: Bool
    let isRightSelectedForComment: Bool
    let isLeftActiveFindMatch: Bool
    let isRightActiveFindMatch: Bool
    let isExpandedContext: Bool
    let palette: OrbitPalette
    let onAction: (OrbitDiffRowAction) -> Void

    @State private var isLeftHovered: Bool = false
    @State private var isRightHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.filePath == rhs.filePath
            && lhs.row == rhs.row
            && lhs.leftAttributed == rhs.leftAttributed
            && lhs.rightAttributed == rhs.rightAttributed
            && lhs.columnWidth == rhs.columnWidth
            && lhs.horizontalOffset == rhs.horizontalOffset
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.wrapLines == rhs.wrapLines
            && lhs.isLeftSelectedForComment == rhs.isLeftSelectedForComment
            && lhs.isRightSelectedForComment == rhs.isRightSelectedForComment
            && lhs.isLeftActiveFindMatch == rhs.isLeftActiveFindMatch
            && lhs.isRightActiveFindMatch == rhs.isRightActiveFindMatch
            && lhs.isExpandedContext == rhs.isExpandedContext
            && lhs.palette == rhs.palette
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            sideCell(
                line: row.leftLine,
                attributed: leftAttributed,
                sourceIndex: row.leftSourceIndex,
                side: .old,
                isSelected: isLeftSelectedForComment,
                isHovered: isLeftHovered,
                onHoverChange: { hovering in
                    if isLeftHovered != hovering { isLeftHovered = hovering }
                }
            )
            .frame(width: columnWidth, alignment: .topLeading)

            Color.clear
                .frame(width: 1)

            sideCell(
                line: row.rightLine,
                attributed: rightAttributed,
                sourceIndex: row.rightSourceIndex,
                side: .new,
                isSelected: isRightSelectedForComment,
                isHovered: isRightHovered,
                onHoverChange: { hovering in
                    if isRightHovered != hovering { isRightHovered = hovering }
                }
            )
            .frame(width: columnWidth, alignment: .topLeading)
        }
        .background {
            HStack(spacing: 0) {
                cellBackground(
                    line: row.leftLine,
                    isSelected: isLeftSelectedForComment,
                    isActiveFind: isLeftActiveFindMatch
                )
                .frame(width: columnWidth)

                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 1)

                cellBackground(
                    line: row.rightLine,
                    isSelected: isRightSelectedForComment,
                    isActiveFind: isRightActiveFindMatch
                )
                .frame(width: columnWidth)
            }
        }
    }

    private func cellBackground(line: FfiDiffLine?, isSelected: Bool, isActiveFind: Bool) -> Color {
        if isSelected {
            return palette.accentSky.opacity(palette.isDark ? 0.16 : 0.12)
        }
        if isActiveFind {
            return palette.warning.opacity(palette.isDark ? 0.14 : 0.12)
        }
        if isExpandedContext {
            return palette.drawer.opacity(0.45)
        }
        guard let line else {
            return palette.drawer.opacity(0.28)
        }
        switch line.kind {
        case .added: return palette.added.opacity(0.10)
        case .removed: return palette.removed.opacity(0.10)
        case .hunkHeader: return palette.subtleFill.opacity(0.55)
        case .meta, .context: return Color.clear
        }
    }

    @ViewBuilder
    private func sideCell(
        line: FfiDiffLine?,
        attributed: AttributedString?,
        sourceIndex: Int?,
        side: OrbitDiffSide,
        isSelected: Bool,
        isHovered: Bool,
        onHoverChange: @escaping (Bool) -> Void
    ) -> some View {
        let lineNum: Int? = (side == .new ? line?.newLine : line?.oldLine).map(Int.init)
        let prefixStr: String = {
            guard let line else { return "" }
            switch line.kind {
            case .added: return "+"
            case .removed: return "-"
            case .context: return " "
            case .hunkHeader, .meta: return ""
            }
        }()

        HStack(alignment: .top, spacing: 4) {
            Rectangle()
                .fill(isSelected ? palette.accentSky : Color.clear)
                .frame(width: 2)

            if let sourceIndex, let line, line.kind != .meta && !isExpandedContext {
                Button {
                    let isShift = NSEvent.modifierFlags.contains(.shift)
                    onAction(
                        .comment(
                            filePath: filePath,
                            lineIndex: sourceIndex,
                            side: side,
                            lineNumber: lineNum,
                            isShift: isShift
                        )
                    )
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle((isHovered || isSelected) ? palette.fgPrimary : Color.clear)
                        .frame(width: 15, height: 15)
                        .background(
                            (isHovered || isSelected) ? palette.activeRowFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Add Inline Review Comment (⇧Click for multi-line range)"))
            } else {
                Spacer().frame(width: 15)
            }

            Button {
                guard let sourceIndex, let line, line.kind != .meta && !isExpandedContext else { return }
                let isShift = NSEvent.modifierFlags.contains(.shift)
                onAction(
                    .comment(
                        filePath: filePath,
                        lineIndex: sourceIndex,
                        side: side,
                        lineNumber: lineNum,
                        isShift: isShift
                    )
                )
            } label: {
                Text(lineNum.map(String.init) ?? "")
                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced).monospacedDigit())
                    .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 32, alignment: .trailing)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Click line to comment, ⇧Click to extend range"))

            let codeViewportWidth = max(80, columnWidth - 70)
            if let attributed {
                if wrapLines {
                    Text(attributed)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: codeViewportWidth, alignment: .leading)
                        .textSelection(.enabled)
                } else {
                    Text(attributed)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .offset(x: -horizontalOffset)
                        .frame(width: codeViewportWidth, alignment: .leading)
                        .clipped()
                        .textSelection(.enabled)
                }
            } else {
                Color.clear
                    .frame(width: codeViewportWidth, height: 1)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .overlay(alignment: .trailing) {
            if isHovered, let line, line.kind != .meta {
                HStack(spacing: 3) {
                    Button {
                        onAction(
                            .quote(
                                filePath: filePath,
                                lineNumber: lineNum,
                                prefix: prefixStr,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "text.quote")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 19, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Quote line to Composer"))

                    Button {
                        onAction(
                            .askBtw(
                                filePath: filePath,
                                lineNumber: lineNum,
                                prefix: prefixStr,
                                content: line.content
                            )
                        )
                    } label: {
                        Image(systemName: "bubble.left.and.text.bubble.right")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 19, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Ask /btw about this line"))
                }
                .padding(.horizontal, 4)
                .background(palette.elevated.opacity(0.94), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            onHoverChange(hovering)
        }
    }
}

// MARK: - Compact Find-in-Diff Bar (`⌘F`, <= 278pt)

struct OrbitMacDiffFindBar: View {
    @Binding var query: String
    @Binding var caseSensitive: Bool
    let activeIndex: Int
    let totalMatches: Int
    let focusNonce: UInt64
    let palette: OrbitPalette
    let onStep: (Int) -> Void
    let onClose: () -> Void

    @FocusState private var isFieldFocused: Bool

    private var counterLabel: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if totalMatches == 0 {
            return OrbitL10n.tr("0/0")
        }
        let pos = min(max(activeIndex, 0) + 1, totalMatches)
        return "\(pos)/\(totalMatches)"
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Find in diff…"), text: $query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isFieldFocused)
                .onSubmit {
                    let shiftPressed = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    onStep(shiftPressed ? -1 : 1)
                }
                .onKeyPress(.upArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    guard totalMatches > 0 else { return .ignored }
                    onStep(1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    onClose()
                    return .handled
                }
                .onExitCommand {
                    onClose()
                }
                .frame(minWidth: 96, maxWidth: 148)

            if !counterLabel.isEmpty {
                Text(counterLabel)
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(totalMatches == 0 ? palette.danger : palette.fgMuted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            Button {
                caseSensitive.toggle()
            } label: {
                Text("Aa")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(caseSensitive ? palette.fgPrimary : palette.fgMuted)
                    .padding(.horizontal, 4)
                    .frame(height: 20)
                    .background(
                        caseSensitive ? palette.activeRowFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Match Case"))

            Button {
                onStep(-1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(totalMatches > 0 ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0)
            .help(OrbitL10n.tr("Previous match (⇧↵)"))

            Button {
                onStep(1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(totalMatches > 0 ? palette.fgPrimary : palette.fgFaint)
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(.plain)
            .disabled(totalMatches == 0)
            .help(OrbitL10n.tr("Next match (↵)"))

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 18, height: 20)
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Close (Esc)"))
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .frame(maxWidth: 278)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(palette.isDark ? 0.30 : 0.08), radius: 8, y: 3)
        .onAppear {
            isFieldFocused = true
        }
        .onChange(of: focusNonce) { _, _ in
            isFieldFocused = true
        }
    }
}
