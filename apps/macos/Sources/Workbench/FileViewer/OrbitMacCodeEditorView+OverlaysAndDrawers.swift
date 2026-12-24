import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Quiet Hover Row Button for Code Editor Overlays & Drawers

private struct OrbitCodeEditorHoverRowButton<Content: View>: View {
    let palette: OrbitPalette
    var cornerRadius: CGFloat = 6
    var defaultFill: Color = .clear
    var isDisabled: Bool = false
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .background(
                    (isHovered && !isDisabled ? palette.subtleFill : defaultFill),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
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

// MARK: - Conflict Banner, Inline AI Edit, Responsive `<= 280pt` Floating Overlays & Drawers

extension OrbitMacCodeEditorView {

    @ViewBuilder
    func conflictBannerStrip(message: String, palette: OrbitPalette) -> some View {
        let messageContent = HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        let buttons = HStack(spacing: 6) {
            Button(OrbitL10n.tr("Copy Mine")) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(
                    OrbitCodeEditorLogic.applyLineEnding(documentBox.text, lineEnding: detectedLineEnding),
                    forType: .string
                )
                store.showToast(OrbitL10n.tr("Copied your edits to clipboard"), style: .info)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Reload")) {
                self.conflictBanner = nil
                Task { @MainActor in
                    await performReloadFromDisk()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Overwrite")) {
                saveFile(forceOverwrite: true)
            }
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle(tint: palette.warning))
        }
        .fixedSize()

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                messageContent
                Spacer(minLength: 6)
                buttons
            }
            VStack(alignment: .leading, spacing: 6) {
                messageContent
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    buttons
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.warning.opacity(0.11))
    }

    @ViewBuilder
    func inlineAiEditBar(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(
                    inlineAiStartLine == inlineAiEndLine
                        ? OrbitL10n.fmt("Inline AI Edit · Line %d", inlineAiStartLine)
                        : OrbitL10n.fmt("Inline AI Edit · Lines %d–%d", inlineAiStartLine, inlineAiEndLine)
                )
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(
                    systemName: "xmark",
                    palette: palette,
                    size: 18,
                    iconSize: 9,
                    tooltip: OrbitL10n.tr("Close")
                ) {
                    closeInlineAiEdit()
                }
            }

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Describe edit for selected code…"), text: $inlineAiInstruction)
                    .font(.system(size: 13))
                    .focused($inlineAiInputFocused)
                    .onSubmit { executeInlineAiEdit() }
                    .onExitCommand { closeInlineAiEdit() }
                    .disabled(isInlineAiRunning)
                    .orbitQuietFieldChrome(
                        palette: palette,
                        height: 26,
                        cornerRadius: 6,
                        isFocused: inlineAiInputFocused
                    )

                Button {
                    executeInlineAiEdit()
                } label: {
                    if isInlineAiRunning {
                        OrbitMacActivitySpinner(.inline)
                    } else {
                        Text(OrbitL10n.tr("Generate"))
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isInlineAiRunning || inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let proposed = inlineAiProposedCode {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(inlineAiDiffRows) { row in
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
                        inlineAiDiffRows = []
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Accept Edit")) {
                        acceptInlineAiProposal(proposed)
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .padding(10)
        .background(palette.drawer)
    }

    // MARK: - Responsive `maxWidth: 280` Floating Overlays (Zero Clipping at `320pt` & `~236pt` Dual-Split)

    @ViewBuilder
    func goToLineFloatingBar(palette: OrbitPalette) -> some View {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        let parsedTarget = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines)
        HStack(spacing: 6) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Line[:col]"), text: $goToLineDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .monospaced))
                .focused($goToLineFieldFocused)
                .onSubmit { commitGoToLine() }
                .onExitCommand { isGoToLineOpen = false }
                .frame(minWidth: 56, maxWidth: 110)

            Text("/ \(totalLines)")
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.fgFaint)
                .lineLimit(1)

            Button(OrbitL10n.tr("Go")) {
                commitGoToLine()
            }
            .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
            .disabled(parsedTarget == nil)

            OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                isGoToLineOpen = false
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .onAppear {
            goToLineFieldFocused = true
        }
    }

    @ViewBuilder
    func symbolOutlineOverlayCard(palette: OrbitPalette) -> some View {
        let filtered = OrbitCodeEditorSymbolOutlineLogic.filterSymbols(symbolOutlineItems, query: symbolOutlineQuery)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.fmt("Symbols (%d)", filtered.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if symbolOutlineIsFromLsp {
                    Text("LSP")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
                if isLoadingSymbols {
                    OrbitMacActivitySpinner(.inline)
                }
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isSymbolOutlineOpen = false
                }
            }

            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter symbols…"),
                text: $symbolOutlineQuery,
                palette: palette,
                isFocused: $symbolOutlineFieldFocused,
                onSubmit: {
                    if let first = filtered.first {
                        jumpToDocumentSymbol(first)
                    }
                },
                onEscape: {
                    isSymbolOutlineOpen = false
                }
            )

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No symbols found in this file"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { sym in
                            OrbitCodeEditorHoverRowButton(palette: palette) {
                                jumpToDocumentSymbol(sym)
                            } content: {
                                HStack(spacing: 6) {
                                    Text(sym.kindAbbreviation)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .frame(width: 22, height: 18)
                                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                                    Text(sym.name)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    Text("L\(sym.line)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .onAppear {
            symbolOutlineFieldFocused = true
        }
    }

    @ViewBuilder
    func lspCodeActionsOverlayCard(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.warning)
                Text(OrbitL10n.fmt("Quick Fixes (%d)", lspCodeActions.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if isApplyingCodeAction {
                    OrbitMacActivitySpinner(.inline)
                }
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isCodeActionsOpen = false
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(lspCodeActions) { action in
                        OrbitCodeEditorHoverRowButton(
                            palette: palette,
                            defaultFill: palette.subtleFill,
                            isDisabled: !action.hasWorkspaceEdit || isApplyingCodeAction
                        ) {
                            applyLspCodeAction(action)
                        } content: {
                            HStack(spacing: 6) {
                                Image(systemName: action.isPreferred ? "bolt.fill" : "wand.and.stars")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(action.isPreferred ? palette.warning : palette.fgMuted)
                                    .frame(width: 14)

                                Text(action.title)
                                    .font(.system(size: 13, weight: action.isPreferred ? .medium : .regular))
                                    .foregroundStyle(action.hasWorkspaceEdit ? palette.fgPrimary : palette.fgMuted)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                        }
                    }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func lspHoverOverlayCard(hover: OrbitLspHoverResult, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.tr("Documentation"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "doc.on.doc", palette: palette, size: 18, iconSize: 10) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(hover.contents, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied hover documentation"), style: .info)
                }
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    lspHoverResult = nil
                }
            }
            ScrollView {
                Text(hover.contents)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 165)
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func lspDefinitionsPickerCard(locations: [OrbitLspLocationResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Definitions (%d)", locations.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    lspDefinitions = []
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(locations) { loc in
                        OrbitCodeEditorHoverRowButton(palette: palette, defaultFill: palette.subtleFill) {
                            lspDefinitions = []
                            jumpToLspLocation(loc)
                        } content: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(OrbitPathLogic.basename(loc.path)):\(loc.line):\(loc.col)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                if let preview = loc.preview, !preview.isEmpty {
                                    Text(preview)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .frame(maxHeight: 180)
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func lspCompletionsOverlayCard(items: [OrbitLspCompletionResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Completions (%d)", items.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isCompletionsOverlayOpen = false
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        OrbitCodeEditorHoverRowButton(palette: palette) {
                            applyLspCompletion(item)
                        } content: {
                            HStack(spacing: 6) {
                                Text(item.kindAbbreviation)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .frame(width: 22, height: 18)
                                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.label)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    if let detail = item.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func gutterDiagnosticOverlayCard(line: Int, items: [OrbitEditorDiagnostic], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Line %d", line))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isCurrentBufferEditable {
                    Button(OrbitL10n.tr("Quick Fix")) {
                        let firstCol = items.first?.col ?? 1
                        gutterDiagnosticPopover = nil
                        triggerLspCodeActions(line: line, col: firstCol, diagnosticsForRange: items)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    gutterDiagnosticPopover = nil
                }
            }
            ForEach(items) { diag in
                HStack(alignment: .top, spacing: 6) {
                    Circle()
                        .fill(diag.isError ? palette.danger : palette.warning)
                        .frame(width: 6, height: 6)
                        .padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(diag.message)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgPrimary)
                        if let source = diag.source {
                            Text("\(source)\(diag.code.map { " (\($0))" } ?? "")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func multilineFimHintCard(ghost: String, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Suggestion"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Word")) { _ = acceptFimSuggestion(wordOnly: true) }
                    .controlSize(.mini)
                Button(OrbitL10n.tr("Tab")) { _ = acceptFimSuggestion(wordOnly: false) }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    clearFimGhost()
                }
            }
            ScrollView {
                Text(ghost)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 100)
        }
        .padding(9)
        .frame(maxWidth: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    func lspReferencesDrawer(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.fmt("References (%d)", lspReferences.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isReferencesOverlayOpen = false
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(palette.drawer)

            OrbitMacHairline()

            if lspReferences.isEmpty {
                Text(OrbitL10n.tr("No references found"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(lspReferences) { ref in
                            OrbitCodeEditorHoverRowButton(palette: palette, cornerRadius: 4) {
                                jumpToLspLocation(ref)
                            } content: {
                                HStack(spacing: 8) {
                                    Text("\(OrbitPathLogic.basename(ref.path)):\(ref.line):\(ref.col)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(ref.preview ?? ref.path)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 130)
                .background(palette.drawer)
            }
        }
    }

    @ViewBuilder
    func lspDiagnosticsDrawer(palette: OrbitPalette) -> some View {
        let filtered: [OrbitEditorDiagnostic] = {
            switch diagnosticsSeverityFilter {
            case "error": return diagnostics.filter(\.isError)
            case "warning": return diagnostics.filter(\.isWarning)
            default: return diagnostics
            }
        }()

        VStack(spacing: 0) {
            let filterControl = OrbitInspectorSegmentedControl(
                segments: [
                    .init(value: "all", label: OrbitL10n.tr("All")),
                    .init(value: "error", label: OrbitL10n.tr("Errors"), countBadge: errorCount > 0 ? "\(errorCount)" : nil),
                    .init(value: "warning", label: OrbitL10n.tr("Warnings"), countBadge: warningCount > 0 ? "\(warningCount)" : nil),
                ],
                selection: $diagnosticsSeverityFilter,
                palette: palette
            )
            .fixedSize()

            let closeButton = OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 10) {
                isDiagnosticsDrawerOpen = false
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    filterControl
                    Spacer(minLength: 4)
                    closeButton
                }
                .padding(.horizontal, 10)
                .frame(height: 30)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text(OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        closeButton
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        filterControl
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered) { diag in
                        HStack(spacing: 7) {
                            OrbitCodeEditorHoverRowButton(palette: palette, cornerRadius: 4) {
                                applyFocusTarget(line: diag.line, endLine: diag.endLine, col: diag.col)
                            } content: {
                                HStack(spacing: 7) {
                                    Circle()
                                        .fill(diag.isError ? palette.danger : palette.warning)
                                        .frame(width: 6, height: 6)
                                    Text("L\(diag.line):\(diag.col)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .frame(minWidth: 46, alignment: .leading)
                                    Text(diag.message)
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                            }

                            if isCurrentBufferEditable {
                                OrbitInspectorIconButton(
                                    systemName: "lightbulb",
                                    palette: palette,
                                    size: 20,
                                    iconSize: 10,
                                    tooltip: OrbitL10n.tr("Quick Fix (⌘.)")
                                ) {
                                    triggerLspCodeActions(line: diag.line, col: diag.col, diagnosticsForRange: [diag])
                                }
                            }
                        }
                        .padding(.horizontal, 6)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 130)
            .background(palette.drawer)
        }
    }

    @ViewBuilder
    func renameSymbolSheet(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(OrbitL10n.tr("Rename Symbol"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.fmt("Rename symbol at %@:%d:%d across workspace:", OrbitPathLogic.basename(normalizedRelPath), Int(renameTargetLine), Int(renameTargetCol)))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("New symbol name"), text: $renameSymbolDraft)
                .font(.system(size: 13, design: .monospaced))
                .onSubmit { executeLspRename() }
                .orbitQuietFieldChrome(palette: palette, height: 28, cornerRadius: 6)

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isRenameSheetPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(OrbitL10n.tr("Rename")) {
                    executeLspRename()
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
    }
}
