import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Live Chromium CDP Workbench UI & Actions (Responsive `320pt` / `~236pt` Split-Safe)

extension OrbitMacBrowserWorkbenchView {
    @ViewBuilder
    func liveCdpBody(palette: OrbitPalette, scope: OrbitInspectorTabScopeContext) -> some View {
        VStack(spacing: 0) {
            if let session = activeCdpSession {
                let isCompactCdpBar = cdpBarWidth < 360

                HStack(spacing: 5) {
                    if cdpSessions.count > 1 {
                        Menu {
                            ForEach(cdpSessions) { item in
                                Button(item.title.isEmpty ? item.sessionId : "\(item.title) (\(item.sessionId.prefix(6)))") {
                                    activeCdpSessionId = item.sessionId
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(String(session.sessionId.prefix(isCompactCdpBar ? 6 : 10)))
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .foregroundStyle(palette.fgPrimary)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                    } else {
                        Text(String(session.sessionId.prefix(isCompactCdpBar ? 6 : 10)))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                    }

                    if !isCompactCdpBar {
                        Text("\(session.elementCount) refs")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(palette.subtleFill, in: Capsule())
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    Button {
                        pickElementMode.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "scope")
                                .font(.system(size: 11, weight: .medium))
                            if !isCompactCdpBar {
                                Text(OrbitL10n.tr("Pick"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .foregroundStyle(pickElementMode ? palette.onPrimary : palette.fgPrimary)
                        .padding(.horizontal, isCompactCdpBar ? 6 : 7)
                        .padding(.vertical, 3)
                        .background(pickElementMode ? palette.accentSky : palette.subtleFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Pick DOM element to attach to Composer"))

                    Button {
                        cdpAutoRefreshEnabled.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(cdpAutoRefreshEnabled ? palette.direct : palette.fgFaint)
                                .frame(width: 5, height: 5)
                            Text(OrbitL10n.tr("Live"))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(cdpAutoRefreshEnabled ? palette.direct : palette.fgMuted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            cdpAutoRefreshEnabled ? palette.direct.opacity(0.12) : palette.subtleFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Auto-refresh screenshot every 2s while visible"))

                    if isCompactCdpBar {
                        Menu {
                            Button {
                                consoleDrawerOpen.toggle()
                            } label: {
                                Label(
                                    "\(OrbitL10n.tr("Console Errors")) (\(session.consoleErrors.count))",
                                    systemImage: consoleDrawerOpen ? "checkmark" : "exclamationmark.triangle"
                                )
                            }
                            Button {
                                auditDrawerOpen.toggle()
                            } label: {
                                Label(
                                    OrbitL10n.tr("Action Audit"),
                                    systemImage: auditDrawerOpen ? "checkmark" : "list.bullet.rectangle"
                                )
                            }
                            Divider()
                            Text("\(session.elementCount) DOM refs")
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(
                                    (consoleDrawerOpen || auditDrawerOpen || !session.consoleErrors.isEmpty)
                                        ? palette.warning
                                        : palette.fgMuted
                                )
                                .frame(width: 22, height: 22)
                                .background(palette.subtleFill, in: Circle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(OrbitL10n.tr("CDP Console & Audit"))
                    } else {
                        Button {
                            consoleDrawerOpen.toggle()
                        } label: {
                            Text("\(session.consoleErrors.count) err")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(session.consoleErrors.isEmpty ? palette.fgMuted : palette.warning)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    consoleDrawerOpen ? palette.activeRowFill : palette.subtleFill,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)

                        Button {
                            auditDrawerOpen.toggle()
                        } label: {
                            Text(OrbitL10n.tr("Audit"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(auditDrawerOpen ? palette.fgPrimary : palette.fgMuted)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(auditDrawerOpen ? palette.activeRowFill : palette.subtleFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    OrbitInspectorIconButton(
                        systemName: "xmark",
                        palette: palette,
                        size: 20,
                        iconSize: 10,
                        isDisabled: cdpBusy,
                        tooltip: OrbitL10n.tr("Close CDP Session")
                    ) {
                        Task { @MainActor in await closeCdpSession(hostId: scope.hostId, sessionId: session.sessionId) }
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(
                    GeometryReader { geo in
                        palette.elevated
                            .onAppear { cdpBarWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, w in cdpBarWidth = w }
                    }
                )
                OrbitMacHairline()

                if pickElementMode {
                    HStack(spacing: 6) {
                        Image(systemName: "scope")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.accentSky)
                        Text(OrbitL10n.tr("Click any element on the live canvas to attach its DOM selector chip to Composer."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(2)
                        Spacer()
                        Button(OrbitL10n.tr("Cancel")) { pickElementMode = false }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.accentSky.opacity(0.08))
                    OrbitMacHairline()
                }

                if consoleDrawerOpen {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            if session.consoleErrors.isEmpty {
                                Text(OrbitL10n.tr("No console errors captured."))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            } else {
                                ForEach(Array(session.consoleErrors.enumerated()), id: \.offset) { _, err in
                                    Text(err)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.warning)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    }
                    .frame(maxHeight: 110)
                    .background(palette.code)
                    OrbitMacHairline()
                }

                cdpScreenshotCanvas(session: session, scope: scope, palette: palette)

                OrbitMacHairline()

                HStack(spacing: 6) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)

                    TextField(OrbitL10n.tr("Type into active element…"), text: $cdpTypeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                        .onSubmit { sendCdpTypedText(hostId: scope.hostId, sessionId: session.sessionId) }

                    Button {
                        cdpTypeSubmitOnEnter.toggle()
                    } label: {
                        Text("↵")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(cdpTypeSubmitOnEnter ? palette.fgPrimary : palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .background(
                                cdpTypeSubmitOnEnter ? palette.activeRowFill : palette.subtleFill,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Submit Enter after typing"))

                    Button(OrbitL10n.tr("Type")) {
                        sendCdpTypedText(hostId: scope.hostId, sessionId: session.sessionId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(cdpBusy || cdpTypeInput.isEmpty)

                    Menu {
                        Button("Enter") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Enter") }
                        Button("Tab") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Tab") }
                        Button("Escape") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Escape") }
                        Button("Backspace") { sendCdpPressKey(hostId: scope.hostId, sessionId: session.sessionId, key: "Backspace") }
                        Divider()
                        Button("Page Down") {
                            Task { @MainActor in
                                await executeCdpAction(hostId: scope.hostId, sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": 480.0])
                            }
                        }
                        Button("Page Up") {
                            Task { @MainActor in
                                await executeCdpAction(hostId: scope.hostId, sessionId: session.sessionId, action: ["kind": "scroll", "delta_x": 0.0, "delta_y": -480.0])
                            }
                        }
                    } label: {
                        Image(systemName: "command")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 24, height: 24)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(cdpBusy)
                    .help(OrbitL10n.tr("Send Special Key or Scroll"))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.drawer)

                if auditDrawerOpen {
                    OrbitMacHairline()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.recentActions.reversed()) { audit in
                                HStack(spacing: 6) {
                                    Image(systemName: audit.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(audit.ok ? palette.direct : palette.danger)
                                    Text(audit.action)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(audit.target)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 120)
                    .background(palette.drawer)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "display")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgFaint)
                    Text(OrbitL10n.tr("Live CDP Browser Session"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                    Text(OrbitL10n.tr("Launch an isolated Chromium CDP session with live click, scroll, keyboard forwarding, and DOM element picking."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 260)
                    Button {
                        Task { @MainActor in await startNewCdpSession(scope: scope) }
                    } label: {
                        Label(cdpBusy ? OrbitL10n.tr("Starting…") : OrbitL10n.tr("Start CDP Session"), systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(cdpBusy || scope.hostId.isEmpty)

                    if let binary = cdpChromeBinary, !binary.isEmpty {
                        Text("Chrome: \(OrbitPathLogic.basename(binary))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func cdpScreenshotCanvas(
        session: OrbitCdpSessionSummary,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        if let image = cachedCdpScreenshotImage {
            GeometryReader { geo in
                let imgSize = image.size.width > 0 && image.size.height > 0
                    ? image.size
                    : CGSize(width: CGFloat(max(1, session.viewportWidth)), height: CGFloat(max(1, session.viewportHeight)))
                let padW = max(1, geo.size.width - 16)
                let padH = max(1, geo.size.height - 16)
                let scale = min(padW / imgSize.width, padH / imgSize.height)
                let renderedW = imgSize.width * scale
                let renderedH = imgSize.height * scale

                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: renderedW, height: renderedH)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(pickElementMode ? palette.accentSky : palette.borderDefault, lineWidth: pickElementMode ? 1.5 : 0.75)
                        )
                        .overlay {
                            OrbitCdpInteractiveCanvasOverlay(
                                onNormalizedTap: { norm in
                                    let vpX = Double(norm.x) * Double(max(1, session.viewportWidth))
                                    let vpY = Double(norm.y) * Double(max(1, session.viewportHeight))
                                    handleCdpCanvasTap(hostId: scope.hostId, session: session, x: vpX, y: vpY)
                                },
                                onScroll: { dx, dy in
                                    guard !cdpBusy else { return }
                                    Task { @MainActor in
                                        await executeCdpAction(
                                            hostId: scope.hostId,
                                            sessionId: session.sessionId,
                                            action: ["kind": "scroll", "delta_x": dx, "delta_y": dy]
                                        )
                                    }
                                }
                            )
                        }

                    if let hl = pickedHighlight {
                        let rx = CGFloat(hl.box.x / max(1, hl.vw)) * renderedW
                        let ry = CGFloat(hl.box.y / max(1, hl.vh)) * renderedH
                        let rw = max(4, CGFloat(hl.box.width / max(1, hl.vw)) * renderedW)
                        let rh = max(4, CGFloat(hl.box.height / max(1, hl.vh)) * renderedH)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(palette.accentSky.opacity(0.18))
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(palette.accentSky, lineWidth: 1.5))
                            .frame(width: rw, height: rh)
                            .offset(x: rx, y: ry)
                            .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.code)
        } else {
            VStack(spacing: 8) {
                if cdpBusy {
                    ProgressView().controlSize(.small)
                }
                Text(OrbitL10n.tr("No screenshot captured yet"))
                    .font(.system(size: 13))
                    .foregroundStyle(palette.fgMuted)
                Button(OrbitL10n.tr("Capture Screenshot")) {
                    Task { @MainActor in
                        await executeCdpAction(
                            hostId: scope.hostId,
                            sessionId: session.sessionId,
                            action: ["kind": "screenshot", "full_page": false]
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(cdpBusy)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.code)
        }
    }

    private func sendCdpTypedText(hostId: String, sessionId: String) {
        let text = cdpTypeInput
        guard !text.isEmpty, !cdpBusy else { return }
        cdpTypeInput = ""
        let shouldSubmit = cdpTypeSubmitOnEnter
        Task { @MainActor in
            await executeCdpAction(
                hostId: hostId,
                sessionId: sessionId,
                action: ["kind": "type", "text": text, "submit": shouldSubmit]
            )
        }
    }

    private func sendCdpPressKey(hostId: String, sessionId: String, key: String) {
        guard !cdpBusy else { return }
        Task { @MainActor in
            await executeCdpAction(
                hostId: hostId,
                sessionId: sessionId,
                action: ["kind": "press_key", "key": key]
            )
        }
    }

    func refreshCdpSessions(hostId: String) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        do {
            let json = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listBrowserSessionsJson(hostId: hostId)
            }
            guard let data = json.data(using: .utf8) else { return }
            let snap = try JSONDecoder().decode(OrbitCdpBrowserSnapshotResponse.self, from: data)
            cdpSessions = snap.sessions
            cdpChromeBinary = snap.chromeBinary
            if activeCdpSessionId == nil || !snap.sessions.contains(where: { $0.sessionId == activeCdpSessionId }) {
                activeCdpSessionId = snap.sessions.first?.sessionId
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func startNewCdpSession(scope: OrbitInspectorTabScopeContext) async {
        guard let desktop = store.desktopBridge, !scope.hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        var payload: [String: Any] = [
            "host_id": scope.hostId,
            "headless": true,
            "viewport_width": 1280,
            "viewport_height": 800,
            "workspace_root": scope.validCwd ?? "",
        ]
        if !scope.agentId.isEmpty { payload["agent_id"] = scope.agentId }
        if let url = Self.normalizeSmartURL(urlInput),
           OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
            payload["initial_url"] = url.absoluteString
        }
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.createBrowserSessionJson(reqJson: reqJson)
            }
            if let data = respJson.data(using: .utf8),
               let created = try? JSONDecoder().decode(OrbitCdpSessionSummary.self, from: data) {
                upsertCdpSession(created)
                activeCdpSessionId = created.sessionId
                await executeCdpAction(
                    hostId: scope.hostId,
                    sessionId: created.sessionId,
                    action: ["kind": "screenshot", "full_page": false]
                )
            } else {
                await refreshCdpSessions(hostId: scope.hostId)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func executeCdpAction(hostId: String, sessionId: String, action: [String: Any]) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        let payload: [String: Any] = [
            "host_id": hostId,
            "session_id": sessionId,
            "action": action,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload),
              let reqJson = String(data: reqData, encoding: .utf8) else {
            return
        }
        do {
            let respJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.executeBrowserActionJson(reqJson: reqJson)
            }
            guard let data = respJson.data(using: .utf8) else { return }
            let resp = try JSONDecoder().decode(OrbitCdpActionResponse.self, from: data)
            var updated = resp.session
            if updated.lastScreenshotBase64 == nil, let shot = resp.screenshotBase64 {
                updated = OrbitCdpSessionSummary(
                    sessionId: updated.sessionId,
                    agentId: updated.agentId,
                    url: updated.url,
                    title: updated.title,
                    viewportWidth: updated.viewportWidth,
                    viewportHeight: updated.viewportHeight,
                    headless: updated.headless,
                    elementCount: updated.elementCount,
                    consoleErrors: updated.consoleErrors,
                    recentActions: updated.recentActions,
                    lastScreenshotBase64: shot,
                    updatedAtMs: updated.updatedAtMs
                )
            }
            upsertCdpSession(updated)
            if !updated.url.isEmpty { urlInput = updated.url }

            if let picked = resp.pickedElement {
                attachPickedElementToComposer(picked, session: updated)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func closeCdpSession(hostId: String, sessionId: String) async {
        guard let desktop = store.desktopBridge, !hostId.isEmpty else { return }
        cdpBusy = true
        defer { cdpBusy = false }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.closeBrowserSessionJson(hostId: hostId, sessionId: sessionId)
            }
            cdpSessions.removeAll { $0.sessionId == sessionId }
            if activeCdpSessionId == sessionId {
                activeCdpSessionId = cdpSessions.first?.sessionId
            }
            pickElementMode = false
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func handleCdpCanvasTap(hostId: String, session: OrbitCdpSessionSummary, x: Double, y: Double) {
        guard !cdpBusy else { return }
        if pickElementMode {
            pickElementMode = false
            Task { @MainActor in
                await executeCdpAction(
                    hostId: hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "pick_element", "x": x, "y": y, "interactive": false]
                )
            }
        } else {
            Task { @MainActor in
                await executeCdpAction(
                    hostId: hostId,
                    sessionId: session.sessionId,
                    action: ["kind": "click", "x": x, "y": y]
                )
            }
        }
    }

    private func attachPickedElementToComposer(_ picked: OrbitCdpPickedElementInfo, session: OrbitCdpSessionSummary) {
        if let box = picked.computedBox {
            pickedHighlight = (box, Double(max(1, session.viewportWidth)), Double(max(1, session.viewportHeight)))
            highlightClearTask?.cancel()
            highlightClearTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_600_000_000)
                if !Task.isCancelled { pickedHighlight = nil }
            }
        }

        let summaryParts = [
            "<\(picked.tag)>",
            picked.textPreview.isEmpty ? nil : "\"\(picked.textPreview.prefix(80))\"",
            picked.outerHtmlExcerpt.isEmpty ? nil : String(picked.outerHtmlExcerpt.prefix(160)),
        ].compactMap { $0 }
        let summary = summaryParts.joined(separator: " ")
        store.addRichAttachment(
            OrbitMacRichAttachment(
                kind: .domElement(selector: picked.selector, summary: summary),
                displayName: "<\(picked.tag)> \(picked.selector)",
                referencePath: picked.pageUrl.isEmpty ? nil : picked.pageUrl,
                subtitle: picked.textPreview.isEmpty ? picked.pageUrl : picked.textPreview
            )
        )
        store.showToast(OrbitL10n.fmt("Attached DOM element %@", picked.selector), style: .success)
    }

    private func upsertCdpSession(_ session: OrbitCdpSessionSummary) {
        if let idx = cdpSessions.firstIndex(where: { $0.sessionId == session.sessionId }) {
            cdpSessions[idx] = session
        } else {
            cdpSessions.insert(session, at: 0)
        }
    }
}
