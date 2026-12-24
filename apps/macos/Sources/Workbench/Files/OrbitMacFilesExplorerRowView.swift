import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Inline Entry Editor Mode (New File / New Folder / Rename)

enum OrbitExplorerInlineAction: Equatable {
    case createFile(parentDir: String)
    case createFolder(parentDir: String)
    case rename(oldPath: String, isDirectory: Bool)

    var title: String {
        switch self {
        case .createFile: return OrbitL10n.tr("New File")
        case .createFolder: return OrbitL10n.tr("New Folder")
        case .rename: return OrbitL10n.tr("Rename")
        }
    }

    var placeholder: String {
        switch self {
        case .createFile: return OrbitL10n.tr("path/to/file.swift")
        case .createFolder: return OrbitL10n.tr("folder-name")
        case .rename: return OrbitL10n.tr("New path or name")
        }
    }

    var systemImage: String {
        switch self {
        case .createFile: return "doc.badge.plus"
        case .createFolder: return "folder.badge.plus"
        case .rename: return "pencil"
        }
    }
}

// MARK: - Equatable Leaf Row View (Zero Parent Re-renders at 120Hz)

struct OrbitMacFileExplorerRowView: View, Equatable {
    let row: OrbitFileExplorerRow
    let isKeyboardSelected: Bool
    let isSelectedDirectory: Bool
    let isActiveOpenFile: Bool
    let isDropTarget: Bool
    let isSearchMode: Bool
    let isLocalHost: Bool
    let palette: OrbitPalette
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onOpenInEditor: () -> Void
    let onInsertMention: () -> Void
    let onStartRename: () -> Void
    let onStartCreateChild: (Bool) -> Void
    let onCopyRelativePath: () -> Void
    let onCopyAbsolutePath: () -> Void
    let onOpenExternal: () -> Void
    let onRevealInFinder: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered = false

    static func == (lhs: OrbitMacFileExplorerRowView, rhs: OrbitMacFileExplorerRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isKeyboardSelected == rhs.isKeyboardSelected
            && lhs.isSelectedDirectory == rhs.isSelectedDirectory
            && lhs.isActiveOpenFile == rhs.isActiveOpenFile
            && lhs.isDropTarget == rhs.isDropTarget
            && lhs.isSearchMode == rhs.isSearchMode
            && lhs.isLocalHost == rhs.isLocalHost
            && lhs.palette == rhs.palette
    }

    var body: some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(
            forPath: row.path,
            isDirectory: row.isDirectory,
            isExpanded: row.isExpanded
        )
        let gitBadge = OrbitMacFilesExplorerTreeLogic.gitStatusBadge(for: row.gitStatus)
        let iconTint = (isActiveOpenFile || isKeyboardSelected) ? palette.fgPrimary : iconInfo.tone.color(in: palette)

        HStack(spacing: 5) {
            if !isSearchMode && row.depth > 0 {
                Spacer()
                    .frame(width: CGFloat(row.depth) * 13)
            }

            if !isSearchMode {
                if row.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                } else {
                    Spacer().frame(width: 12)
                }
            }

            Image(systemName: iconInfo.symbol)
                .font(.system(size: 11, weight: row.isDirectory ? .medium : .regular))
                .foregroundStyle(iconTint)
                .frame(width: 15)

            if isSearchMode {
                highlightedPathLabel
            } else {
                Text(row.name)
                    .font(.system(size: 13, weight: (row.isDirectory || isActiveOpenFile) ? .medium : .regular))
                    .foregroundStyle((isActiveOpenFile || isKeyboardSelected) ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if row.isDirtyDraft {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Unsaved changes"))
            } else if row.isDirectory && !row.isExpanded && row.hasDirtyDescendants {
                Circle()
                    .fill(palette.warning.opacity(0.85))
                    .frame(width: 5, height: 5)
                    .help(OrbitL10n.tr("Contains modified files"))
            }

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 2) {
                    Button(action: onInsertMention) {
                        Image(systemName: "at")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Mention in Composer (@)"))

                    Button(action: onCopyRelativePath) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Copy Relative Path"))
                }
            }

            if let gitBadge {
                Text(gitBadge.label)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(gitBadge.tone.color(in: palette))
                    .frame(minWidth: 14, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1.0)
            } else if isKeyboardSelected && !isActiveOpenFile {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            if row.isDirectory {
                Button {
                    onStartCreateChild(false)
                } label: {
                    Label(OrbitL10n.tr("New File Here…"), systemImage: "doc.badge.plus")
                }
                Button {
                    onStartCreateChild(true)
                } label: {
                    Label(OrbitL10n.tr("New Folder Here…"), systemImage: "folder.badge.plus")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Mention in Composer (@)"), systemImage: "at")
                }
            } else {
                Button(action: onOpenInEditor) {
                    Label(OrbitL10n.tr("Open File"), systemImage: "doc.text")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Mention in Composer (@)"), systemImage: "at")
                }
            }

            Divider()

            Button(action: onStartRename) {
                Label(OrbitL10n.tr("Rename…"), systemImage: "pencil")
            }
            Button(action: onCopyRelativePath) {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }
            Button(action: onCopyAbsolutePath) {
                Label(OrbitL10n.tr("Copy Absolute Path"), systemImage: "folder")
            }

            Divider()

            if !row.isDirectory {
                Button(action: onOpenExternal) {
                    Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
                }
            }
            if isLocalHost {
                Button(action: onRevealInFinder) {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "magnifyingglass.circle")
                }
            }

            Divider()

            Button(role: .destructive, action: onRequestDelete) {
                Label(OrbitL10n.tr("Delete…"), systemImage: "trash")
            }
        }
    }

    private var rowBackground: Color {
        if isDropTarget || isActiveOpenFile {
            return palette.activeRowFill
        }
        if isKeyboardSelected {
            return palette.subtleFill.opacity(0.95)
        }
        if isSelectedDirectory {
            return palette.subtleFill.opacity(0.75)
        }
        if isHovered {
            return palette.subtleFill.opacity(0.6)
        }
        return Color.clear
    }

    private var highlightedPathLabel: some View {
        let segments = OrbitFuzzyMatcher.splitHighlightSegments(row.path, indices: row.matchedIndices)
        var out = AttributedString()
        for seg in segments where !seg.text.isEmpty {
            var piece = AttributedString(seg.text)
            if seg.matched {
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: 13, weight: .semibold, design: .monospaced)
                piece.swiftUI.backgroundColor = palette.activeRowFill
            } else {
                piece.swiftUI.foregroundColor = palette.fgMuted
                piece.swiftUI.font = .system(size: 13, design: .monospaced)
            }
            out.append(piece)
        }
        return Text(out)
            .lineLimit(1)
            .truncationMode(.head)
    }
}
