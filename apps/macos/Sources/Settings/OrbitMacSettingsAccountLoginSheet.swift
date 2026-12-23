import AppKit
import Foundation
import SwiftUI

// MARK: - Guided OAuth, Device-Code, Remote-Loopback & API-Key Login Sheet

public struct OrbitAccountLoginSheet: View {
    @Bindable var store: OrbitMacAppStore
    let request: OrbitMacAccountLoginRequest
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitSettingsIsVisible) private var isSettingsVisible
    private let l10n = OrbitLocalizationState.shared

    /// Maximum polling duration (`10 minutes` = `600s`) before timing out cleanly.
    private static let maxPollingDurationSeconds: TimeInterval = 600

    @State private var loginSession: OrbitWireAccountLoginSession?
    @State private var isStarting: Bool = false
    @State private var isSubmittingCode: Bool = false
    @State private var isSwitchingAfterLogin: Bool = false
    @State private var codeOrKeyDraft: String = ""
    @State private var errorMessage: String?
    @State private var copiedKind: String?
    @State private var openedBrowserUrl: String?
    @State private var didHandleCompletion: Bool = false
    @State private var initialReadySlotIds: Set<String> = []
    @State private var initialUpdatedAtBySlotId: [String: Int64] = [:]
    @State private var initialIdentityBySlotId: [String: String] = [:]
    @State private var initialPrincipalHashesBySlotId: [String: String] = [:]
    @State private var cancelledSessionIds: Set<String> = []
    @State private var authModeOverride: String?
    @State private var customLabelDraft: String = ""
    @State private var isDismissed: Bool = false

    public init(
        store: OrbitMacAppStore,
        request: OrbitMacAccountLoginRequest,
        onDismiss: @escaping () -> Void
    ) {
        self.store = store
        self.request = request
        self.onDismiss = onDismiss
    }

    private var isHermesRequest: Bool {
        request.provider == .acp || (request.slotId ?? "").hasPrefix("hermes:")
    }

    private var resolvedIsolationKind: String {
        if let override = authModeOverride { return override }
        if let methodId = request.methodId, methodId.hasPrefix("api_key:") {
            return "api_key"
        }
        return "env_dir"
    }

    private var resolvedSlotId: String? {
        if let explicit = request.slotId, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        if isHermesRequest, let methodId = request.methodId {
            let clean = methodId.hasPrefix("api_key:") ? String(methodId.dropFirst("api_key:".count)) : methodId
            return "hermes:\(clean)"
        }
        return nil
    }

    private var isLocalHost: Bool {
        store.isHostLocal(request.hostId)
    }

    private var effectiveStatus: String {
        if let status = loginSession?.status {
            if errorMessage != nil && (status == "starting" || status == "waiting_for_browser") {
                return "failed"
            }
            return status
        }
        return errorMessage != nil ? "failed" : "starting"
    }

    private var isWaiting: Bool {
        effectiveStatus == "starting" || effectiveStatus == "waiting_for_browser"
    }

    private var isRemoteManualLoopback: Bool {
        OrbitSettingsFormatters.isRemoteLoopbackManualFallback(
            authUrl: loginSession?.auth_url,
            needsCodeInput: loginSession?.needs_code_input ?? false,
            isLocalHost: isLocalHost
        )
    }

    private var headerTitle: String {
        if isHermesRequest {
            let suffix = request.label ?? request.methodId ?? "Hermes"
            return OrbitL10n.fmt("Sign in to Hermes · %@", suffix)
        }
        return OrbitL10n.fmt(
            "Sign in to %@",
            OrbitSettingsProviderCatalog.providerLabel(OrbitSettingsProviderCatalog.providerSlug(request.provider))
        )
    }

    public var body: some View {
        let _ = l10n.revision

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                OrbitProviderIcon(provider: request.provider, size: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(.system(size: 16, weight: .semibold))
                    Text(
                        isLocalHost
                            ? OrbitL10n.tr("Credentials stay strictly isolated on this host.")
                            : OrbitL10n.tr("Credentials stay strictly isolated on the remote host.")
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                }
                Spacer()
                OrbitSettingsStatusBadge(text: statusBadgeText, tone: statusBadgeTone)
            }

            if !isHermesRequest && (effectiveStatus == "failed" || loginSession == nil) {
                HStack(spacing: 10) {
                    Picker(
                        OrbitL10n.tr("Auth Mode"),
                        selection: Binding(
                            get: { resolvedIsolationKind },
                            set: { next in
                                authModeOverride = next
                                Task { @MainActor in await startLoginSession() }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("OAuth / Browser")).tag("env_dir")
                        Text(OrbitL10n.tr("API Key")).tag("api_key")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 260)

                    TextField(OrbitL10n.tr("Optional alias"), text: $customLabelDraft)
                        .textFieldStyle(.roundedBorder)
                }
            }

            if let errorMessage, effectiveStatus != "duplicate_account" {
                OrbitSettingsFeedbackBanner(
                    message: errorMessage,
                    tone: .danger,
                    onRetry: { Task { @MainActor in await startLoginSession() } },
                    onDismiss: { self.errorMessage = nil }
                )
            }

            loginContentCard

            HStack {
                if effectiveStatus == "failed" || effectiveStatus == "duplicate_account" || effectiveStatus == "cancelled" {
                    Button(OrbitL10n.tr("Try Again")) {
                        Task { @MainActor in await startLoginSession() }
                    }
                }
                Spacer()
                if effectiveStatus == "completed" {
                    Button(OrbitL10n.tr("Done")) {
                        onDismiss()
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .disabled(isSwitchingAfterLogin)
                } else {
                    Button(OrbitL10n.tr("Cancel")) {
                        Task { @MainActor in await cancelAndDismiss() }
                    }
                    .disabled(isSwitchingAfterLogin)
                }
            }
        }
        .padding(22)
        .frame(width: 480)
        .orbitSheetBackdropDismissDisabled(isSubmittingCode || isSwitchingAfterLogin)
        .task(id: request.id) {
            customLabelDraft = request.label ?? ""
            await startLoginSession()
        }
        .task(id: "\(loginSession?.session_id ?? "")::\(effectiveStatus)") {
            guard isWaiting, let session = loginSession else { return }
            await pollForOutOfBandCompletion(session: session)
        }
        .onDisappear {
            isDismissed = true
            guard isWaiting,
                  let session = loginSession,
                  !cancelledSessionIds.contains(session.session_id),
                  let desktop = store.session?.desktop else {
                return
            }
            let targetHostId = request.hostId
            let targetSessionId = session.session_id
            cancelledSessionIds.insert(targetSessionId)
            Task.detached(priority: .utility) {
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.cancelAccountSlotLoginJson(hostId: targetHostId, sessionId: targetSessionId)
                    }
                } catch {
                    // Best-effort cleanup on sheet dismissal.
                }
            }
        }
    }

    @ViewBuilder
    private var loginContentCard: some View {
        OrbitMacSurfaceCard(cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 12) {
                if isStarting && loginSession == nil {
                    HStack(spacing: 10) {
                        OrbitMacActivitySpinner(.compact)
                        Text(OrbitL10n.tr("Initializing guided login session on host…"))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    .padding(.vertical, 8)
                } else if effectiveStatus == "completed" {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(palette.direct)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(OrbitL10n.tr("Account Connected"))
                                .font(.system(size: 14, weight: .semibold))
                            let identity = loginSession?.account_email ?? loginSession?.slot_id ?? request.label ?? "Account"
                            Text(identity)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if isSwitchingAfterLogin {
                        HStack(spacing: 8) {
                            OrbitMacActivitySpinner(.compact)
                            Text(OrbitL10n.tr("Switching conversation to new account…"))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if effectiveStatus == "duplicate_account" {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "person.2.slash.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(palette.warning)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("Account Already Signed In"))
                                .font(.system(size: 13, weight: .semibold))
                            Text(
                                loginSession?.detail
                                    ?? loginSession?.error
                                    ?? OrbitL10n.tr("This identity already exists in another slot on this host.")
                            )
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            if let dupSlot = loginSession?.duplicate_of_slot_id, !dupSlot.isEmpty {
                                Text(OrbitL10n.fmt("Existing slot: %@", dupSlot))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                    }
                } else if let session = loginSession {
                    if let detail = session.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgSecondary)
                    }

                    if let deviceCode = session.device_code, !deviceCode.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(OrbitL10n.tr("Device Verification Code"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                            HStack {
                                Text(deviceCode)
                                    .font(.system(size: 20, weight: .bold, design: .monospaced))
                                    .textSelection(.enabled)
                                Spacer()
                                Button {
                                    OrbitSettingsPasteboard.copy(deviceCode)
                                    copiedKind = "code"
                                    store.showToast(OrbitL10n.tr("Copied device code"), style: .success)
                                } label: {
                                    Label(
                                        copiedKind == "code" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("accounts.loginCopyCode", defaultValue: "Copy code"),
                                        systemImage: copiedKind == "code" ? "checkmark" : "doc.on.doc"
                                    )
                                }
                                .controlSize(.small)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }

                    if let authUrl = session.auth_url, !authUrl.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            if isRemoteManualLoopback {
                                Text(OrbitL10n.tr("Remote host OAuth requires manual callback paste: open the link below, complete sign-in, and paste the redirected localhost URL back here."))
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.warning)
                            }
                            HStack(spacing: 8) {
                                Button {
                                    if let url = OrbitSettingsURLGuard.validatedWebURL(authUrl) {
                                        NSWorkspace.shared.open(url)
                                    } else {
                                        store.showToast(
                                            OrbitL10n.tr("Blocked invalid or unsafe sign-in URL"),
                                            style: .warning
                                        )
                                    }
                                } label: {
                                    Label(OrbitL10n.tr("Open Sign-In in Browser"), systemImage: "safari")
                                }
                                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())

                                Button {
                                    OrbitSettingsPasteboard.copy(authUrl)
                                    copiedKind = "url"
                                    store.showToast(OrbitL10n.tr("Copied sign-in URL"), style: .success)
                                } label: {
                                    Label(
                                        copiedKind == "url" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Link"),
                                        systemImage: copiedKind == "url" ? "checkmark" : "link"
                                    )
                                }
                                .controlSize(.small)
                            }
                            Text(authUrl)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                    }

                    let showKeyOrCodeInput = (session.needs_code_input ?? false) || resolvedIsolationKind == "api_key"
                    if isWaiting && showKeyOrCodeInput {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(
                                resolvedIsolationKind == "api_key"
                                    ? OrbitL10n.tr("Enter Provider API Key")
                                    : (isRemoteManualLoopback
                                        ? OrbitL10n.tr("Paste Redirected Callback URL")
                                        : OrbitL10n.tr("Enter Verification Code or Callback URL"))
                            )
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgSecondary)
                            HStack(spacing: 8) {
                                if resolvedIsolationKind == "api_key" {
                                    SecureField("sk-…", text: $codeOrKeyDraft)
                                        .textFieldStyle(.roundedBorder)
                                } else {
                                    TextField("http://127.0.0.1:… or code", text: $codeOrKeyDraft)
                                        .textFieldStyle(.roundedBorder)
                                }
                                Button {
                                    Task { @MainActor in await submitCodeOrKey() }
                                } label: {
                                    if isSubmittingCode {
                                        OrbitMacActivitySpinner(.compact)
                                    } else {
                                        Text(OrbitL10n.tr("Submit"))
                                    }
                                }
                                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                                .disabled(isSubmittingCode || codeOrKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                    } else if isWaiting {
                        HStack(spacing: 8) {
                            OrbitMacActivitySpinner(.compact)
                            Text(OrbitL10n.tr("Waiting for browser authorization to finish…"))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgSecondary)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private var statusBadgeText: String {
        switch effectiveStatus {
        case "starting": return OrbitL10n.tr("Starting")
        case "waiting_for_browser": return OrbitL10n.tr("Waiting")
        case "completed": return OrbitL10n.tr("Connected")
        case "duplicate_account": return OrbitL10n.tr("Duplicate")
        case "cancelled": return OrbitL10n.tr("Cancelled")
        default: return OrbitL10n.tr("Error")
        }
    }

    private var statusBadgeTone: OrbitSettingsBadgeTone {
        switch effectiveStatus {
        case "completed": return .success
        case "duplicate_account", "waiting_for_browser", "starting": return .warning
        case "failed": return .danger
        default: return .neutral
        }
    }

    // MARK: Async Lifecycle & Bounded Visibility-Aware Polling

    private func startLoginSession() async {
        guard let core = store.session?.core, let desktop = store.session?.desktop else { return }
        await cancelActiveLoginSessionIfNeeded()
        isStarting = true
        errorMessage = nil
        loginSession = nil
        didHandleCompletion = false
        openedBrowserUrl = nil

        let hostId = request.hostId
        let providerSlug = OrbitSettingsProviderCatalog.providerSlug(request.provider)
        let providerJson = OrbitSettingsProviderCatalog.jsonQuoted(providerSlug)
        let slotId = resolvedSlotId
        let labelTrimmed = customLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelArg = labelTrimmed.isEmpty ? request.label : labelTrimmed
        let isolationJson = OrbitSettingsProviderCatalog.jsonQuoted(resolvedIsolationKind)
        let remoteMode = !isLocalHost

        do {
            let ffiBefore = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.listAccountSlots(hostId: hostId)
            }
            let decodedBefore = OrbitWireAccountSlotsSnapshotView(ffi: ffiBefore)
            let matchingSlots = decodedBefore.slots.filter { $0.provider == providerSlug }
            initialReadySlotIds = Set(
                matchingSlots
                    .filter { ($0.auth_state ?? "") == "ready" }
                    .map(\.slot_id)
            )
            var updatedMap: [String: Int64] = [:]
            var identityMap: [String: String] = [:]
            var principalMap: [String: String] = [:]
            for slot in matchingSlots {
                updatedMap[slot.slot_id] = slot.freshnessTimestampMs
                identityMap[slot.slot_id] = slot.identityFingerprint
                if let ph = slot.principal_hash, !ph.isEmpty {
                    principalMap[slot.slot_id] = ph
                }
            }
            initialUpdatedAtBySlotId = updatedMap
            initialIdentityBySlotId = identityMap
            initialPrincipalHashesBySlotId = principalMap
        } catch {
            initialReadySlotIds = []
            initialUpdatedAtBySlotId = [:]
            initialIdentityBySlotId = [:]
            initialPrincipalHashesBySlotId = [:]
        }

        do {
            guard !Task.isCancelled, !isDismissed else {
                isStarting = false
                return
            }
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.startAccountSlotLoginJson(
                    hostId: hostId,
                    providerJson: providerJson,
                    slotId: slotId,
                    label: labelArg,
                    isolationKindJson: isolationJson,
                    remoteMode: remoteMode
                )
            }
            guard let data = raw.data(using: .utf8) else {
                isStarting = false
                return
            }
            let started = try JSONDecoder().decode(OrbitWireAccountLoginSession.self, from: data)
            if Task.isCancelled || isDismissed {
                if (started.status == "starting" || started.status == "waiting_for_browser"),
                   !cancelledSessionIds.contains(started.session_id) {
                    cancelledSessionIds.insert(started.session_id)
                    let cancelHostId = hostId
                    let cancelSessionId = started.session_id
                    Task.detached(priority: .utility) {
                        _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                            try desktop.cancelAccountSlotLoginJson(hostId: cancelHostId, sessionId: cancelSessionId)
                        }
                    }
                }
                isStarting = false
                return
            }
            applyUpdatedSession(started)
            maybeAutoOpenBrowser(for: started)
            if started.status == "completed" {
                await handleCompletion(session: started)
            }
        } catch is CancellationError {
            isStarting = false
            return
        } catch {
            guard !Task.isCancelled, !isDismissed else {
                isStarting = false
                return
            }
            errorMessage = error.localizedDescription
        }
        isStarting = false
    }

    private func applyUpdatedSession(_ updated: OrbitWireAccountLoginSession) {
        loginSession = updated
        if updated.status == "duplicate_account" {
            errorMessage = nil
        } else if let err = updated.error, !err.isEmpty {
            errorMessage = err
        }
    }

    private func maybeAutoOpenBrowser(for session: OrbitWireAccountLoginSession) {
        guard session.status == "starting" || session.status == "waiting_for_browser",
              let rawUrl = session.auth_url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawUrl.isEmpty,
              openedBrowserUrl != rawUrl,
              !OrbitSettingsFormatters.isRemoteLoopbackManualFallback(
                  authUrl: rawUrl,
                  needsCodeInput: session.needs_code_input ?? false,
                  isLocalHost: isLocalHost
              ),
              let url = OrbitSettingsURLGuard.validatedWebURL(rawUrl) else {
            return
        }
        openedBrowserUrl = rawUrl
        NSWorkspace.shared.open(url)
    }

    private func submitCodeOrKey() async {
        guard let desktop = store.session?.desktop, let session = loginSession else { return }
        let code = codeOrKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        isSubmittingCode = true
        errorMessage = nil
        let hostId = request.hostId
        let sessionId = session.session_id
        defer { isSubmittingCode = false }

        do {
            let raw = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.submitAccountSlotLoginCodeJson(hostId: hostId, sessionId: sessionId, code: code)
            }
            if let data = raw.data(using: .utf8) {
                let updated = try JSONDecoder().decode(OrbitWireAccountLoginSession.self, from: data)
                applyUpdatedSession(updated)
                if updated.status == "completed" {
                    codeOrKeyDraft = ""
                    await handleCompletion(session: updated)
                } else if updated.status == "duplicate_account" {
                    codeOrKeyDraft = ""
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func pollForOutOfBandCompletion(session: OrbitWireAccountLoginSession) async {
        guard let core = store.session?.core else { return }
        let hostId = request.hostId
        let targetProvider = session.provider
        let targetSlot = session.slot_id
        let deadline = Date().addingTimeInterval(Self.maxPollingDurationSeconds)

        while !Task.isCancelled && isWaiting {
            if Date() >= deadline {
                await cancelActiveLoginSessionIfNeeded()
                let timedOut = OrbitWireAccountLoginSession(
                    session_id: session.session_id,
                    provider: session.provider,
                    slot_id: session.slot_id,
                    status: "failed",
                    auth_url: session.auth_url,
                    device_code: session.device_code,
                    needs_code_input: session.needs_code_input,
                    account_email: nil,
                    duplicate_of_slot_id: nil,
                    detail: nil,
                    error: OrbitL10n.tr("Sign-in session timed out after 10 minutes. Click Try Again to restart.")
                )
                applyUpdatedSession(timedOut)
                return
            }

            // Pause polling when Settings is hidden; resume automatically when visible or app returns active.
            let pollIntervalNs: UInt64 = isSettingsVisible ? 2_000_000_000 : 5_000_000_000
            do {
                try await Task.sleep(nanoseconds: pollIntervalNs)
            } catch {
                return
            }
            guard !Task.isCancelled, isWaiting else { return }
            guard isSettingsVisible || NSApp?.isActive == true else { continue }

            do {
                let ffiSnap = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.listAccountSlots(hostId: hostId)
                }
                guard !Task.isCancelled, isWaiting else { continue }
                let snap = OrbitWireAccountSlotsSnapshotView(ffi: ffiSnap)

                let matched = snap.slots.first(where: { slot in
                    guard slot.provider == targetProvider && (slot.auth_state ?? "") == "ready" else { return false }
                    let isNewlyReady = !initialReadySlotIds.contains(slot.slot_id)
                    let initialTs = initialUpdatedAtBySlotId[slot.slot_id] ?? 0
                    let hasNewerTimestamp = slot.freshnessTimestampMs > initialTs
                    let currentIdentity = slot.identityFingerprint
                    let initialIdentity = initialIdentityBySlotId[slot.slot_id]
                    let hasChangedIdentity = (initialIdentity != nil && currentIdentity != "::" && currentIdentity != initialIdentity)

                    if slot.slot_id == targetSlot {
                        return isNewlyReady || hasNewerTimestamp || hasChangedIdentity
                    }
                    if targetProvider == "acp", targetSlot.hasPrefix("hermes:"),
                       slot.slot_id.hasPrefix(targetSlot) {
                        return isNewlyReady || hasNewerTimestamp || hasChangedIdentity
                    }
                    return isNewlyReady
                })

                if let matched {
                    // Check if the newly authenticated principal collides with a pre-existing distinct slot.
                    if let principal = matched.principal_hash, !principal.isEmpty,
                       let dupEntry = initialPrincipalHashesBySlotId.first(where: {
                           $0.key != matched.slot_id && $0.value == principal
                       }) {
                        let duplicate = OrbitWireAccountLoginSession(
                            session_id: session.session_id,
                            provider: session.provider,
                            slot_id: matched.slot_id,
                            status: "duplicate_account",
                            auth_url: session.auth_url,
                            device_code: session.device_code,
                            needs_code_input: false,
                            account_email: matched.account_email,
                            duplicate_of_slot_id: dupEntry.key,
                            detail: OrbitL10n.tr("This account is already signed in on another slot."),
                            error: nil
                        )
                        applyUpdatedSession(duplicate)
                        return
                    }

                    let completed = OrbitWireAccountLoginSession(
                        session_id: session.session_id,
                        provider: session.provider,
                        slot_id: matched.slot_id,
                        status: "completed",
                        auth_url: session.auth_url,
                        device_code: session.device_code,
                        needs_code_input: false,
                        account_email: matched.account_email ?? matched.label,
                        duplicate_of_slot_id: nil,
                        detail: OrbitL10n.tr("Signed in successfully."),
                        error: nil
                    )
                    applyUpdatedSession(completed)
                    await handleCompletion(session: completed)
                    return
                }
            } catch {
                continue
            }
        }
    }

    private func handleCompletion(session: OrbitWireAccountLoginSession) async {
        guard !didHandleCompletion else { return }
        didHandleCompletion = true
        guard let core = store.session?.core else { return }
        let hostId = request.hostId
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.refreshQuotas(hostId: hostId)
        }
        await store.refreshAndReconcileHostDetail(hostId: hostId, core: core)

        if let switchAgentId = request.switchAgentId, !switchAgentId.isEmpty {
            isSwitchingAfterLogin = true
            defer { isSwitchingAfterLogin = false }
            do {
                let isPausedPartial = store.accountSlotsSnapshot(forHostId: hostId)
                    .activeFailovers
                    .first(where: { $0.agentId == switchAgentId })?
                    .status == .pausedPartialTurn
                let rawJson: String = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.switchConversationAccountWithTimingJson(
                        hostId: hostId,
                        agentId: switchAgentId,
                        targetSlotId: session.slot_id,
                        resumePartialTurn: isPausedPartial,
                        timing: "defer_if_busy"
                    )
                }
                let decoded = OrbitStageFailoverLogic.decodeSwitchResult(fromJson: rawJson)
                if decoded?.deferred == true {
                    let displayLabel = session.account_email ?? session.slot_id
                    store.showToast(
                        OrbitL10n.fmt("Signed in — will switch to %@ after this turn", displayLabel),
                        style: .info
                    )
                } else {
                    store.showToast(OrbitL10n.tr("Signed in and switched conversation account"), style: .success)
                }
                onDismiss()
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        } else {
            store.showToast(OrbitL10n.tr("Account connected"), style: .success)
        }
    }

    private func cancelActiveLoginSessionIfNeeded() async {
        guard isWaiting,
              let session = loginSession,
              !cancelledSessionIds.contains(session.session_id),
              let desktop = store.session?.desktop else {
            return
        }
        let hostId = request.hostId
        let sessionId = session.session_id
        cancelledSessionIds.insert(sessionId)
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.cancelAccountSlotLoginJson(hostId: hostId, sessionId: sessionId)
            }
        } catch {
            store.showToast(error.localizedDescription, style: .warning)
        }
    }

    private func cancelAndDismiss() async {
        isDismissed = true
        await cancelActiveLoginSessionIfNeeded()
        onDismiss()
    }
}
