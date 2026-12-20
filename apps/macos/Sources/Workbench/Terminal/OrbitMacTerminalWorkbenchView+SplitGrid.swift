import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Resizable Split Panes Grid, Pane Cards & OSC 133 Status Strip

extension OrbitMacTerminalWorkbenchView {
    func resolvedValidPanes() -> [OrbitTerminalPaneEntry] {
        let filtered = currentHostSplitPanes.filter { entry in
            hostTabs.contains(where: { $0.id == entry.tabId })
        }
        if !filtered.isEmpty { return filtered }
        if let active = activeTab {
            return [OrbitTerminalPaneEntry(id: "pane-\(active.id)", tabId: active.id)]
        }
        return []
    }

    @ViewBuilder
    func splitPanesGrid(palette: OrbitPalette, hostId: String) -> some View {
        let validPanes = resolvedValidPanes()
        let sashThickness = OrbitTerminalSplitSash.hitThickness

        switch validPanes.count {
        case 0:
            emptyTerminalLauncher(palette: palette, hostId: hostId)

        case 1:
            if let shellTab = hostTabs.first(where: { $0.id == validPanes[0].tabId }) {
                terminalPaneCard(
                    palette: palette,
                    hostId: hostId,
                    pane: validPanes[0],
                    paneIndex: 0,
                    tab: shellTab,
                    showSplitChrome: false
                )
            }

        case 2:
            GeometryReader { proxy in
                let ratio = OrbitTerminalSplitLayoutLogic.clampRatio(primarySplitRatio)
                if splitOrientation == .horizontal {
                    let usableW = max(120, proxy.size.width - sashThickness)
                    let firstW = max(60, usableW * CGFloat(ratio))
                    let secondW = max(60, usableW - firstW)
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: firstW, height: proxy.size.height)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: proxy.size.height)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: secondW, height: proxy.size.height)
                    }
                } else {
                    let usableH = max(120, proxy.size.height - sashThickness)
                    let firstH = max(60, usableH * CGFloat(ratio))
                    let secondH = max(60, usableH - firstH)
                    VStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: firstH)
                        OrbitTerminalSplitSash(
                            axis: .horizontal,
                            palette: palette,
                            totalSpan: usableH,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: proxy.size.width, height: sashThickness)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: secondH)
                    }
                }
            }

        case 3:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                        .frame(width: proxy.size.width, height: bottomH)
                }
            }

        default:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let bottomRatio = OrbitTerminalSplitLayoutLogic.clampRatio(bottomRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)
                let bottomLeftW = max(60, usableW * CGFloat(bottomRatio))
                let bottomRightW = max(60, usableW - bottomLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    HStack(spacing: 0) {
                        paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomLeftW, height: bottomH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: bottomRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { bottomRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: bottomH)
                        paneByEntry(validPanes[3], paneIndex: 3, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomRightW, height: bottomH)
                    }
                    .frame(width: proxy.size.width, height: bottomH)
                }
            }
        }
    }

    @ViewBuilder
    private func paneByEntry(
        _ entry: OrbitTerminalPaneEntry,
        paneIndex: Int,
        palette: OrbitPalette,
        hostId: String,
        showSplitChrome: Bool
    ) -> some View {
        if let shellTab = hostTabs.first(where: { $0.id == entry.tabId }) {
            terminalPaneCard(
                palette: palette,
                hostId: hostId,
                pane: entry,
                paneIndex: paneIndex,
                tab: shellTab,
                showSplitChrome: showSplitChrome
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func terminalPaneCard(
        palette: OrbitPalette,
        hostId: String,
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab shellTab: OrbitMacTerminalTabItem,
        showSplitChrome: Bool
    ) -> some View {
        let isFocused = (focusedPaneId == pane.id) || (focusedPaneId == nil && activeTabId == shellTab.id)
        let isDetached = shellTab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: shellTab.terminalId)
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: shellTab.terminalId)
        let existingSurface = mountedSurfacesByKey[surfaceKey]
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: shellTab.terminalId)

        VStack(spacing: 0) {
            if showSplitChrome {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isFocused ? palette.direct : palette.fgFaint)
                        .frame(width: 6, height: 6)
                    Text("\(shellTab.title) · #\(shellTab.slot)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isFocused ? palette.fgPrimary : palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        closeSplitPane(pane.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Split Pane"))
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(isFocused ? palette.activeRowFill : palette.drawer)
                .contentShape(Rectangle())
                .onTapGesture {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: true)
                }
                OrbitMacHairline()
            }

            if let existingSurface {
                OrbitTerminalSurfaceStatusStrip(
                    surface: existingSurface,
                    palette: palette,
                    onSendToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onRerunCommand: { cmd in
                        existingSurface.runCommandLine(cmd)
                    }
                )
            }

            if isDetached {
                VStack(spacing: 12) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Terminal is popped out in a floating window"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Button(OrbitL10n.tr("Dock Back to Side Panel")) {
                        dockBackWindow(hostId: hostId, terminalId: shellTab.terminalId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OrbitTerminalSurfaceContainerBridge(
                    hostId: hostId,
                    terminalId: shellTab.terminalId,
                    slotFallback: shellTab.slot,
                    desktop: store.desktopBridge,
                    palette: palette,
                    fontSize: effectiveFontSize,
                    shouldAutoFocus: isFocused && !isSearchOpen && renamingTabId == nil,
                    focusNonce: terminalFocusNonce,
                    onResizeSession: { cols, rows in
                        store.resizeTerminalSession(hostId: hostId, terminalId: shellTab.terminalId, cols: cols, rows: rows)
                    },
                    onOpenURL: { url in
                        guard url.user == nil,
                              url.password == nil,
                              let scheme = url.scheme?.lowercased(),
                              scheme == "http" || scheme == "https",
                              let host = url.host, !host.isEmpty else {
                            store.showToast(OrbitL10n.tr("Blocked untrusted terminal URL"), style: .warning)
                            return
                        }
                        if OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                            scopeContext.openInspectorTab(
                                .browser,
                                title: host,
                                targetId: url.absoluteString,
                                store: store
                            )
                        } else if let safeExternalURL = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(url.absoluteString),
                                  safeExternalURL.user == nil,
                                  safeExternalURL.password == nil {
                            NSWorkspace.shared.open(safeExternalURL)
                        } else {
                            store.showToast(OrbitL10n.tr("Blocked untrusted terminal URL"), style: .warning)
                        }
                    },
                    onOpenWorkspaceFile: { path, line, col in
                        scopeContext.openFileAtLocation(
                            path: path,
                            line: line,
                            column: col,
                            store: store
                        )
                    },
                    onSendSelectionToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onSearchShortcut: {
                        toggleSearch()
                    },
                    onZoomDeltaShortcut: { delta in
                        adjustZoom(by: delta)
                    },
                    onResetZoomShortcut: {
                        fontSizeDelta = 0
                    },
                    onSplitVerticalShortcut: {
                        guard currentHostSplitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .horizontal
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onSplitHorizontalShortcut: {
                        guard currentHostSplitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .vertical
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onJumpOscBlockShortcut: { dir in
                        OrbitTerminalSurfaceRegistry.shared
                            .existingSurface(hostId: hostId, terminalId: shellTab.terminalId)?
                            .jumpToOscBlock(direction: dir)
                    },
                    onSwitchPaneFocusShortcut: { dir in
                        switchSplitPaneFocus(direction: dir, fromPaneId: pane.id, hostId: hostId)
                    },
                    onDidFocusTerminal: {
                        markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: false)
                    },
                    onSurfaceReady: { ready in
                        if mountedSurfacesByKey[surfaceKey] !== ready {
                            DispatchQueue.main.async {
                                mountedSurfacesByKey[surfaceKey] = ready
                            }
                        }
                    }
                )
                // Key by stable `shellTab.id` so `"slot-1"` -> `"term_..."` upgrades never tear down the NSView!
                .id("\(hostId)::tab-\(shellTab.id)::\(detachedRefreshNonce)")
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: shellTab, focusResponder: false)
                })
            }
        }
        .overlay {
            if showSplitChrome && isFocused {
                Rectangle()
                    .strokeBorder(palette.borderStrong, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    func emptyTerminalLauncher(palette: OrbitPalette, hostId: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 24))
                .foregroundStyle(palette.fgMuted)
            Text(OrbitL10n.tr("No active terminal shells"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(OrbitL10n.tr("Launch a persistent detached shim shell with full ANSI & VT100 support."))
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            Button {
                Task { @MainActor in
                    await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                }
            } label: {
                Label(OrbitL10n.tr("New Shell"), systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isStartingSlot)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Live Tab Title & Isolated OSC 133 Command Blocks / Stream Disconnect Strip

struct OrbitTerminalTabTitleLabel: View {
    let hostId: String
    let shellTab: OrbitMacTerminalTabItem
    let isCustomRenamed: Bool
    let isSelected: Bool
    let palette: OrbitPalette

    private var resolvedTitle: String {
        let defaultTitle = "Shell \(shellTab.slot)"
        if !isCustomRenamed && shellTab.title == defaultTitle,
           let surface = OrbitTerminalSurfaceRegistry.shared.existingSurface(
               hostId: hostId,
               terminalId: shellTab.terminalId
           ) {
            let liveTitle = surface.surfaceState.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !liveTitle.isEmpty {
                return liveTitle
            }
        }
        return shellTab.title
    }

    var body: some View {
        Text(resolvedTitle)
            .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 136)
    }
}

struct OrbitTerminalSurfaceStatusStrip: View {
    let surface: OrbitTerminalHostNSView
    let palette: OrbitPalette
    let onSendToComposer: (String) -> Void
    var onRerunCommand: ((String) -> Void)? = nil

    var body: some View {
        let state = surface.surfaceState
        VStack(spacing: 0) {
            if case let .disconnected(reason) = state.streamStatus {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    Text(reason ?? OrbitL10n.tr("Terminal stream disconnected"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button(OrbitL10n.tr("Reconnect")) {
                        surface.reconnectStream()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(palette.warning.opacity(0.10))
                OrbitMacHairline()
            }

            if !state.oscBlocks.isEmpty {
                let activeBlock = state.selectedOscBlockId.flatMap { id in
                    state.oscBlocks.first(where: { $0.id == id })
                } ?? state.oscBlocks.last
                if let block = activeBlock {
                    let activeIndex = (state.oscBlocks.firstIndex(where: { $0.id == block.id }) ?? 0) + 1
                    HStack(spacing: 6) {
                        oscExitBadge(for: block)

                        Text(block.commandLine.isEmpty ? OrbitL10n.tr("Command") : block.commandLine)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("\(activeIndex)/\(state.oscBlocks.count)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)

                        Button {
                            surface.jumpToOscBlock(direction: .prev)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex <= 1)
                        .help(OrbitL10n.tr("Previous Command Block (⌘↑)"))

                        Button {
                            surface.jumpToOscBlock(direction: .next)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex >= state.oscBlocks.count)
                        .help(OrbitL10n.tr("Next Command Block (⌘↓)"))

                        if !block.commandLine.isEmpty {
                            if let onRerunCommand {
                                Button {
                                    onRerunCommand(block.commandLine)
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .buttonStyle(.plain)
                                .help(OrbitL10n.tr("Re-run Command"))
                            }

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(block.commandLine, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy Command"))
                        }

                        Button {
                            let output = surface.extractOutput(for: block)
                            let header = block.commandLine.isEmpty ? "" : "$ \(block.commandLine)\n"
                            onSendToComposer("\(header)\(output)")
                        } label: {
                            Image(systemName: "arrow.turn.up.left")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Send Output to Composer"))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(palette.elevated)
                    OrbitMacHairline()
                }
            }
        }
    }

    @ViewBuilder
    private func oscExitBadge(for block: OrbitOsc133CommandBlock) -> some View {
        if let code = block.exitCode {
            let ok = code == 0
            HStack(spacing: 4) {
                Image(systemName: ok ? "checkmark" : "xmark")
                    .font(.system(size: 11, weight: .semibold))
                if !ok {
                    Text("\(code)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced).monospacedDigit())
                }
            }
            .foregroundStyle(ok ? palette.direct : palette.danger)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background((ok ? palette.direct : palette.danger).opacity(0.14), in: Capsule())
        } else if block.finishedAtMs == nil {
            Circle()
                .fill(palette.accentSky)
                .frame(width: 6, height: 6)
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
