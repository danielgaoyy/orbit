import AppKit
import Foundation
import ServiceManagement
import UserNotifications

// MARK: - Interactive Native macOS Notifications (`UNUserNotificationCenter`)

@MainActor
public final class OrbitMacNotificationController: NSObject, UNUserNotificationCenterDelegate {
    public static let approvalCategoryId = "ORBIT_APPROVAL_CATEGORY"
    public static let reviewOnlyCategoryId = "ORBIT_REVIEW_ONLY_CATEGORY"
    public static let approveActionId = "ORBIT_APPROVE_ACTION"
    public static let denyActionId = "ORBIT_DENY_ACTION"
    public static let openToReviewActionId = "ORBIT_OPEN_REVIEW_ACTION"

    /// Preferred typed permission callback carrying the exact wire decision token (`allow_once`, `accept`, `reject`, etc.).
    public var onResolvePermissionWithDecision: ((_ hostId: String, _ agentId: String, _ requestId: String, _ decision: String) -> Void)?
    /// Legacy convenience callbacks preserved for backward compatibility.
    public var onApprovePermission: ((_ hostId: String, _ agentId: String, _ requestId: String) -> Void)?
    public var onDenyPermission: ((_ hostId: String, _ agentId: String, _ requestId: String) -> Void)?
    /// Invoked when the user clicks a notification or chooses "Open to Review".
    public var onOpenSessionRequested: ((_ hostId: String, _ agentId: String) -> Void)?
    /// Optional provider returning the currently visible active `(hostId, agentId)` for nuanced foreground suppression.
    public var activeVisibleSessionProvider: (() -> (hostId: String, agentId: String)?)?

    private var onApprovalDecision: ((String, String, String, String) -> Void)?
    private var onOpenSession: ((String, String) -> Void)?
    private var isConfigured = false
    private var activeSound: NSSound?
    private var synthesizedSoundCache: [OrbitNotificationSoundKind: Data] = [:]
    private var deliveredApprovalIdentifiersByRequestId: [String: Set<String>] = [:]
    private var deliveredApprovalRequestIdsByScope: [String: Set<String>] = [:]

    /// True whenever Notification Center currently holds one or more tracked approval banners.
    /// Allows `OrbitMacAppDelegate.observeApprovalsAndDockBadge()` to short-circuit in O(1) when idle.
    public var hasDeliveredApprovals: Bool {
        !deliveredApprovalIdentifiersByRequestId.isEmpty || !deliveredApprovalRequestIdsByScope.isEmpty
    }

    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    public static var canUseUserNotifications: Bool {
        let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
        return !isRunningUnderXCTest && isAppBundle
    }

    public func configure(
        onApprovalDecision: @escaping (String, String, String, String) -> Void,
        onOpenSession: @escaping (String, String) -> Void
    ) {
        self.onApprovalDecision = onApprovalDecision
        self.onOpenSession = onOpenSession
        guard Self.canUseUserNotifications, !isConfigured else { return }
        isConfigured = true

        let center = UNUserNotificationCenter.current()
        center.delegate = self

        let approve = UNNotificationAction(
            identifier: Self.approveActionId,
            title: OrbitL10n.tr("Approve"),
            options: []
        )
        let deny = UNNotificationAction(
            identifier: Self.denyActionId,
            title: OrbitL10n.tr("Deny"),
            options: [.destructive]
        )
        let openToReview = UNNotificationAction(
            identifier: Self.openToReviewActionId,
            title: OrbitL10n.tr("Open to Review"),
            options: [.foreground]
        )

        // Standard low/medium non-plan, non-human-only permissions expose Approve + Deny + Open.
        let approvalCategory = UNNotificationCategory(
            identifier: Self.approvalCategoryId,
            actions: [approve, deny, openToReview],
            intentIdentifiers: [],
            options: []
        )
        // P0 SAFETY INVARIANT (NTF-02): Plan approvals, `humanOnly`, high/critical risk, and non-approval
        // notifications strictly expose "Open to Review" ONLY — zero Approve/Deny buttons!
        let reviewOnlyCategory = UNNotificationCategory(
            identifier: Self.reviewOnlyCategoryId,
            actions: [openToReview],
            intentIdentifiers: [],
            options: []
        )

        center.setNotificationCategories([approvalCategory, reviewOnlyCategory])
        center.requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
            if let error {
                OrbitMacLogger.shared.log(
                    category: "notifications",
                    level: .warning,
                    message: "UNUserNotificationCenter authorization failed: \(error.localizedDescription)"
                )
            } else {
                OrbitMacLogger.shared.log(
                    category: "notifications",
                    level: .info,
                    message: "UNUserNotificationCenter authorization status: granted=\(granted)"
                )
            }
        }
    }

    /// Pure foreground suppression decision: NEVER defaults to `true` (focused) when no
    /// unobstructed workspace window is visible or when `activeVisibleSession` is `nil`.
    public static func shouldSuppressForegroundNotification(
        isAppActive: Bool,
        hasUnobstructedWorkspaceWindow: Bool,
        activeVisibleSession: (hostId: String, agentId: String)?,
        targetHostId: String,
        targetAgentId: String?
    ) -> Bool {
        guard isAppActive, hasUnobstructedWorkspaceWindow, let active = activeVisibleSession else {
            return false
        }
        let targetHost = targetHostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAgent = targetAgentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !targetHost.isEmpty && !targetAgent.isEmpty {
            return active.hostId == targetHost && active.agentId == targetAgent
        }
        if !targetHost.isEmpty {
            return active.hostId == targetHost
        }
        return true
    }

    private static func hasUnobstructedVisibleWorkspaceWindow() -> Bool {
        guard NSApp?.isActive == true,
              let keyWin = NSApp?.keyWindow,
              !(keyWin is NSPanel),
              keyWin.isVisible,
              !keyWin.isMiniaturized,
              keyWin.occlusionState.contains(.visible),
              keyWin.attachedSheet == nil,
              keyWin.sheetParent == nil,
              let controller = keyWin.windowController as? MainWorkspaceWindowController,
              !controller.isMediaLightboxPresented else {
            return false
        }
        return true
    }

    private func isTargetSessionCurrentlyFocused(hostId: String, agentId: String?) -> Bool {
        let isAppActive = NSApp?.isActive == true
        let hasWorkspace = Self.hasUnobstructedVisibleWorkspaceWindow()
        let activeSession = activeVisibleSessionProvider?()
        return Self.shouldSuppressForegroundNotification(
            isAppActive: isAppActive,
            hasUnobstructedWorkspaceWindow: hasWorkspace,
            activeVisibleSession: activeSession,
            targetHostId: hostId,
            targetAgentId: agentId
        )
    }

    private static func riskRank(_ level: OrbitPermissionRiskLevel) -> Int {
        switch level {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .critical: return 3
        }
    }

    private static func higherRisk(
        _ explicit: OrbitPermissionRiskLevel?,
        _ heuristic: OrbitPermissionRiskLevel
    ) -> OrbitPermissionRiskLevel {
        guard let explicit else { return heuristic }
        return riskRank(explicit) >= riskRank(heuristic) ? explicit : heuristic
    }

    /// Evaluates delivery preferences, foreground suppression, quiet hours, and the P0 approval
    /// safety policy before dispatching a sanitized macOS notification + subtle 3-tone chime.
    @discardableResult
    public func deliver(
        _ payload: OrbitMacNotificationPayload,
        preferences: OrbitNotificationDeliveryPreferences,
        forceEvenIfVisible: Bool = false
    ) -> OrbitNotificationDispatchDecision {
        let isFocusedOnTargetSession = isTargetSessionCurrentlyFocused(
            hostId: payload.hostId,
            agentId: payload.agentId
        )
        let currentHour = Calendar.current.component(.hour, from: Date())
        let decision = OrbitNotificationPolicyLogic.evaluateDispatch(
            trigger: payload.trigger,
            preferences: preferences,
            isAppVisibleAndFocused: isFocusedOnTargetSession,
            currentHour: currentHour,
            forceEvenIfVisible: forceEvenIfVisible
        )

        guard decision.shouldDeliver else {
            OrbitMacLogger.shared.log(
                category: "notifications",
                level: .debug,
                message: "Suppressed \(payload.trigger.rawValue) notification (reason=\(decision.suppressionReason?.rawValue ?? "none"))"
            )
            return decision
        }

        guard Self.canUseUserNotifications else {
            return decision
        }

        let content = Self.buildNotificationContent(
            for: payload,
            forceEvenIfVisible: forceEvenIfVisible,
            shouldPlaySound: decision.shouldPlaySound
        )
        let requestIdentifier: String = {
            if let tag = payload.tag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
                return "orbit-\(tag)"
            }
            if let reqId = payload.permissionRequestId?.trimmingCharacters(in: .whitespacesAndNewlines), !reqId.isEmpty {
                return "orbit-approval-\(reqId)"
            }
            return "orbit-\(payload.trigger.rawValue)-\(UUID().uuidString)"
        }()

        if payload.trigger == .approval {
            let cleanReqId = payload.permissionRequestId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cleanReqId.isEmpty {
                deliveredApprovalIdentifiersByRequestId[cleanReqId, default: []].insert(requestIdentifier)
                if let agentId = payload.agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !agentId.isEmpty {
                    let scopeKey = "\(payload.hostId)::\(agentId)"
                    deliveredApprovalRequestIdsByScope[scopeKey, default: []].insert(cleanReqId)
                }
            }
        }

        let request = UNNotificationRequest(
            identifier: requestIdentifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                OrbitMacLogger.shared.log(
                    category: "notifications",
                    level: .error,
                    message: "Failed to deliver notification \(requestIdentifier): \(error.localizedDescription)"
                )
            }
        }

        return decision
    }

    /// Pure content builder enforcing P0 `OrbitNotificationSafetyPolicy`, text sanitization,
    /// `threadIdentifier` grouping, and exact wire decision token embedding (unit-testable).
    public static func buildNotificationContent(
        for payload: OrbitMacNotificationPayload,
        forceEvenIfVisible: Bool = false,
        shouldPlaySound: Bool = true
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()

        let fallbackTitle: String = {
            switch payload.trigger {
            case .approval: return OrbitL10n.tr("Orbit Approval Required")
            case .turnComplete: return OrbitL10n.tr("Turn Completed")
            case .agentError: return OrbitL10n.tr("Session Error")
            case .goalFinished: return OrbitL10n.tr("Goal Finished")
            }
        }()
        let rawTitle = payload.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? fallbackTitle
            : payload.title
        content.title = OrbitNotificationSafetyPolicy.sanitizeNotificationText(rawTitle, maxChars: 120)
        content.body = OrbitNotificationSafetyPolicy.sanitizeNotificationText(payload.body, maxChars: 280)
        content.threadIdentifier = payload.threadIdentifier
        // Delegate audio strictly to UNNotificationSound so macOS Focus / Do Not Disturb is honored.
        content.sound = shouldPlaySound ? .default : nil

        var userInfo: [AnyHashable: Any] = [
            "hostId": payload.hostId,
            "agentId": payload.agentId ?? "",
            "trigger": payload.trigger.rawValue,
            "forceEvenIfVisible": forceEvenIfVisible,
        ]

        let resolved = resolveCategoryAndPolicy(for: payload)
        content.categoryIdentifier = resolved.categoryId
        userInfo["actionsMode"] = resolved.actionPolicy.wireActionsMode

        if let reqId = payload.permissionRequestId?.trimmingCharacters(in: .whitespacesAndNewlines), !reqId.isEmpty {
            userInfo["requestId"] = reqId
        }

        if case let .inlineApproveDeny(allowToken, denyToken) = resolved.actionPolicy {
            userInfo["allowDecision"] = allowToken
            userInfo["denyDecision"] = denyToken
        }

        content.userInfo = userInfo
        return content
    }

    /// Resolves the exact `UNNotificationCategory` identifier and `OrbitNotificationActionPolicy`
    /// for a notification payload. Non-approval triggers and high-risk/plan/human-only approvals
    /// ALWAYS resolve to `reviewOnlyCategoryId`.
    public static func resolveCategoryAndPolicy(
        for payload: OrbitMacNotificationPayload
    ) -> (categoryId: String, actionPolicy: OrbitNotificationActionPolicy) {
        guard payload.trigger == .approval else {
            return (Self.reviewOnlyCategoryId, .openToReviewOnly)
        }
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: payload.permissionRequestId,
            isPlanApproval: payload.isPlanApproval,
            humanOnly: payload.humanOnly,
            riskLevel: payload.riskLevel,
            allowDecision: payload.allowDecision,
            denyDecision: payload.denyDecision
        )
        switch policy {
        case .inlineApproveDeny:
            return (Self.approvalCategoryId, policy)
        case .openToReviewOnly:
            return (Self.reviewOnlyCategoryId, .openToReviewOnly)
        }
    }

    /// Backward-compatible approval notification helper routed strictly through `deliver(_:preferences:)`
    /// with automatic risk and plan-approval defense-in-depth inspection.
    public func postApprovalNotification(
        hostId: String,
        agentId: String,
        requestId: String,
        agentTitle: String,
        commandTitle: String,
        toolTitle: String? = nil,
        toolName: String? = nil,
        argumentsJson: String? = nil,
        isPlanApproval: Bool = false,
        humanOnly: Bool = false,
        riskLevel: OrbitPermissionRiskLevel? = nil,
        allowDecision: String? = nil,
        denyDecision: String? = nil,
        preferences: OrbitNotificationDeliveryPreferences = OrbitNotificationDeliveryPreferences()
    ) {
        let inspectionTitle: String = {
            if let toolTitle, !toolTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return toolTitle
            }
            return commandTitle
        }()
        let inferredPlan = isPlanApproval || OrbitPlanApprovalLogic.isPlanApprovalPermission(
            title: inspectionTitle,
            commandOrPath: commandTitle,
            toolName: toolName,
            argumentsJson: argumentsJson
        )
        let heuristicRisk = OrbitBatchApprovalLogic.assessRisk(
            title: inspectionTitle,
            commandOrPath: commandTitle,
            toolName: toolName
        )
        let effectiveRisk = Self.higherRisk(riskLevel, heuristicRisk)
        let payload = OrbitMacNotificationPayload(
            trigger: .approval,
            hostId: hostId,
            agentId: agentId,
            title: agentTitle.isEmpty ? OrbitL10n.tr("Orbit Approval Required") : agentTitle,
            body: commandTitle,
            permissionRequestId: requestId,
            isPlanApproval: inferredPlan,
            humanOnly: humanOnly,
            riskLevel: effectiveRisk,
            allowDecision: allowDecision,
            denyDecision: denyDecision,
            tag: requestId.isEmpty ? nil : "approval:\(requestId)"
        )
        deliver(payload, preferences: preferences)
    }

    /// Removes any delivered or pending notification banners for a resolved approval request ID.
    public func removeDeliveredApprovalNotification(requestId: String) {
        let clean = requestId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        var identifiers: Set<String> = [
            "orbit-approval:\(clean)",
            "orbit-approval-\(clean)",
        ]
        if let tracked = deliveredApprovalIdentifiersByRequestId.removeValue(forKey: clean) {
            identifiers.formUnion(tracked)
        }
        for scopeKey in Array(deliveredApprovalRequestIdsByScope.keys) {
            if var set = deliveredApprovalRequestIdsByScope[scopeKey] {
                set.remove(clean)
                if set.isEmpty {
                    deliveredApprovalRequestIdsByScope.removeValue(forKey: scopeKey)
                } else {
                    deliveredApprovalRequestIdsByScope[scopeKey] = set
                }
            }
        }

        guard Self.canUseUserNotifications else { return }
        let idList = Array(identifiers)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: idList)
        center.removePendingNotificationRequests(withIdentifiers: idList)
    }

    /// Reconciles delivered approval notifications against currently awaiting session scopes and
    /// active-stage pending request IDs so approvals resolved on any device clear Notification Center immediately.
    public func reconcileDeliveredApprovals(
        awaitingScopes: Set<String>,
        activeStageScope: String?,
        activeStagePendingRequestIds: Set<String>?
    ) {
        var resolvedRequestIds: Set<String> = []
        for (scopeKey, reqIds) in deliveredApprovalRequestIdsByScope {
            if !awaitingScopes.contains(scopeKey) {
                resolvedRequestIds.formUnion(reqIds)
            } else if scopeKey == activeStageScope, let activePending = activeStagePendingRequestIds {
                for reqId in reqIds where !activePending.contains(reqId) {
                    resolvedRequestIds.insert(reqId)
                }
            }
        }
        if awaitingScopes.isEmpty && !deliveredApprovalIdentifiersByRequestId.isEmpty {
            resolvedRequestIds.formUnion(deliveredApprovalIdentifiersByRequestId.keys)
        }
        for reqId in resolvedRequestIds {
            removeDeliveredApprovalNotification(requestId: reqId)
        }
    }

    /// Plays one of the 3 distinct subtle Orbit notification chimes (`default`, `approval`, `error`)
    /// strictly for the explicit Settings `"Test"` preview button.
    public func playTestChime(_ kind: OrbitNotificationSoundKind) {
        guard !Self.isRunningUnderXCTest else { return }

        let candidateNames: [String]
        switch kind {
        case .default:
            candidateNames = ["Tink", "Glass"]
        case .approval:
            candidateNames = ["Pop", "Hero"]
        case .error:
            candidateNames = ["Basso", "Sosumi"]
        }

        var resolvedSound: NSSound?
        for name in candidateNames {
            if let named = NSSound(named: NSSound.Name(name)) {
                resolvedSound = named.copy() as? NSSound ?? named
                break
            }
        }

        if resolvedSound == nil {
            let wavData = synthesizedSoundCache[kind] ?? {
                let data = Self.synthesizeSoftChimeWav(for: kind)
                synthesizedSoundCache[kind] = data
                return data
            }()
            resolvedSound = NSSound(data: wavData)
        }

        guard let sound = resolvedSound else {
            OrbitMacLogger.shared.log(
                category: "notifications",
                level: .debug,
                message: "Unable to resolve chime sound for kind=\(kind.rawValue)"
            )
            return
        }

        activeSound?.stop()
        sound.volume = 0.42
        activeSound = sound
        sound.play()
    }

    // MARK: - UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        let hostId = info["hostId"] as? String ?? ""
        let agentId = info["agentId"] as? String ?? ""
        let forceEvenIfVisible = (info["forceEvenIfVisible"] as? Bool) ?? false
        let hasSound = notification.request.content.sound != nil
        let visibleOptions: UNNotificationPresentationOptions = hasSound
            ? [.banner, .list, .sound]
            : [.banner, .list]

        return await MainActor.run { [weak self] in
            if forceEvenIfVisible {
                return visibleOptions
            }
            guard let self else {
                return visibleOptions
            }
            if self.isTargetSessionCurrentlyFocused(hostId: hostId, agentId: agentId) {
                return []
            }
            return visibleOptions
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        let info = content.userInfo
        let categoryId = content.categoryIdentifier
        let hostId = (info["hostId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let agentId = (info["agentId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let requestId = (info["requestId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let allowDecision = (info["allowDecision"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let denyDecision = (info["denyDecision"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let actionId = response.actionIdentifier

        // Dismissing a notification should never steal window focus or trigger an approval.
        if actionId == UNNotificationDismissActionIdentifier {
            return
        }
        guard !hostId.isEmpty else { return }

        await MainActor.run { [weak self] in
            guard let self else { return }

            // Defense-in-depth: inline approve/deny is ONLY permitted when the delivered notification
            // explicitly carried `approvalCategoryId` and a non-empty `requestId`.
            if actionId == Self.approveActionId {
                guard categoryId == Self.approvalCategoryId, !requestId.isEmpty, !agentId.isEmpty else {
                    if !agentId.isEmpty {
                        self.dispatchOpenSession(hostId: hostId, agentId: agentId)
                    }
                    return
                }
                self.removeDeliveredApprovalNotification(requestId: requestId)
                let wireToken = allowDecision.isEmpty
                    ? OrbitNotificationSafetyPolicy.defaultAllowDecisionToken
                    : allowDecision
                if let handler = self.onResolvePermissionWithDecision {
                    handler(hostId, agentId, requestId, wireToken)
                } else if let handler = self.onApprovalDecision {
                    handler(hostId, agentId, requestId, wireToken)
                } else {
                    self.onApprovePermission?(hostId, agentId, requestId)
                }
                return
            }

            if actionId == Self.denyActionId {
                guard categoryId == Self.approvalCategoryId, !requestId.isEmpty, !agentId.isEmpty else {
                    if !agentId.isEmpty {
                        self.dispatchOpenSession(hostId: hostId, agentId: agentId)
                    }
                    return
                }
                self.removeDeliveredApprovalNotification(requestId: requestId)
                let wireToken = denyDecision.isEmpty
                    ? OrbitNotificationSafetyPolicy.defaultDenyDecisionToken
                    : denyDecision
                if let handler = self.onResolvePermissionWithDecision {
                    handler(hostId, agentId, requestId, wireToken)
                } else if let handler = self.onApprovalDecision {
                    handler(hostId, agentId, requestId, wireToken)
                } else {
                    self.onDenyPermission?(hostId, agentId, requestId)
                }
                return
            }

            if !agentId.isEmpty {
                self.dispatchOpenSession(hostId: hostId, agentId: agentId)
            }
        }
    }

    private func dispatchOpenSession(hostId: String, agentId: String) {
        if let handler = onOpenSessionRequested {
            handler(hostId, agentId)
        } else {
            onOpenSession?(hostId, agentId)
        }
    }

    // MARK: - Subtle 2-Note Harmonic WAV Fallback (`notification-sound.ts` intervals)

    private static func synthesizeSoftChimeWav(for kind: OrbitNotificationSoundKind) -> Data {
        let sampleRate = 22_050
        let notes: [(freqHz: Double, startSec: Double, durationSec: Double)]
        switch kind {
        case .default:
            // E5 -> B5 gentle fifth
            notes = [(659.25, 0.0, 0.14), (987.77, 0.09, 0.18)]
        case .approval:
            // F5 -> A5 warm major third
            notes = [(698.46, 0.0, 0.13), (880.00, 0.08, 0.20)]
        case .error:
            // E5 -> C#5 descending minor third
            notes = [(659.25, 0.0, 0.14), (554.37, 0.10, 0.20)]
        }

        let totalSamples = Int(Double(sampleRate) * 0.34)
        var pcm = Data(capacity: totalSamples * 2)

        for i in 0..<totalSamples {
            let t = Double(i) / Double(sampleRate)
            var sample = 0.0
            for note in notes {
                let localT = t - note.startSec
                if localT >= 0 && localT <= note.durationSec {
                    let progress = localT / note.durationSec
                    let attack = min(1.0, localT / 0.012)
                    let decay = pow(1.0 - progress, 2.2)
                    sample += sin(2.0 * Double.pi * note.freqHz * localT) * attack * decay * 0.22
                }
            }
            let clamped = max(-0.95, min(0.95, sample))
            var int16Sample = Int16(clamped * 32_767.0).littleEndian
            withUnsafeBytes(of: &int16Sample) { pcm.append(contentsOf: $0) }
        }

        let dataSize = UInt32(pcm.count)
        let riffSize = UInt32(36) + dataSize
        var wav = Data(capacity: 44 + pcm.count)
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(&wav, riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(&wav, UInt32(16))
        appendLE(&wav, UInt16(1)) // PCM
        appendLE(&wav, UInt16(1)) // Mono
        appendLE(&wav, UInt32(sampleRate))
        appendLE(&wav, UInt32(sampleRate * 2))
        appendLE(&wav, UInt16(2))
        appendLE(&wav, UInt16(16))
        wav.append(contentsOf: "data".utf8)
        appendLE(&wav, dataSize)
        wav.append(pcm)
        return wav
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

// MARK: - Launch at Login (`SMAppService.mainApp`) & Legacy Tauri LaunchAgent Migration (RFC §5.4)

public typealias OrbitMacLoginItemManager = OrbitMacLaunchAtLoginService

public enum OrbitMacLaunchAtLoginService {
    /// Legacy Tauri desktop autostart plist filenames (NEVER touches `dev.orbit.daemon.plist`!).
    public static let legacyTauriLaunchAgentFilenames: [String] = [
        "dev.orbit.desktop.plist",
        "com.orbit.desktop.plist",
    ]

    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static var requiresApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    public static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled: return OrbitL10n.tr("Enabled (SMAppService)")
        case .requiresApproval: return OrbitL10n.tr("Requires approval in System Settings")
        case .notRegistered: return OrbitL10n.tr("Disabled")
        case .notFound: return OrbitL10n.tr("Unavailable in unsigned dev build")
        @unknown default: return OrbitL10n.tr("Unknown")
        }
    }

    public static func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public static func setEnabled(_ enabled: Bool) throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            OrbitMacLogger.shared.log(
                category: "login-item",
                level: .info,
                message: "Updated SMAppService launch-at-login enabled=\(enabled)"
            )
        } catch {
            OrbitMacLogger.shared.log(
                category: "login-item",
                level: .error,
                message: "Failed to update SMAppService launch-at-login (enabled=\(enabled)): \(error.localizedDescription)"
            )
            throw error
        }
    }

    /// Detects any legacy Tauri desktop LaunchAgent plists inside `launchAgentsDir` without ever
    /// matching or disturbing Orbit's daemon service (`dev.orbit.daemon.plist`).
    public static func detectLegacyTauriLaunchAgents(in launchAgentsDir: URL) -> [URL] {
        let fm = FileManager.default
        return legacyTauriLaunchAgentFilenames.compactMap { filename in
            let url = launchAgentsDir.appendingPathComponent(filename)
            guard fm.fileExists(atPath: url.path) else { return nil }
            return url
        }
    }

    /// Migrates legacy Tauri desktop LaunchAgent autostart cleanly to `SMAppService.mainApp`
    /// on first native launch (RFC §5.4), unloading via `launchctl bootout` before removing the plist.
    @discardableResult
    public static func migrateLegacyTauriAutostartIfNeeded(
        launchAgentsDir: URL? = nil,
        registerNativeService: Bool = true,
        runLaunchctlBootout: Bool = true
    ) -> [URL] {
        let dir = launchAgentsDir
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let found = detectLegacyTauriLaunchAgents(in: dir)
        guard !found.isEmpty else { return [] }

        let domainTarget = "gui/\(getuid())"
        for plistURL in found {
            if runLaunchctlBootout {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                proc.arguments = ["bootout", domainTarget, plistURL.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                do {
                    try proc.run()
                    proc.waitUntilExit()
                } catch {
                    OrbitMacLogger.shared.log(
                        category: "login-item",
                        level: .warning,
                        message: "launchctl bootout failed for \(plistURL.lastPathComponent): \(error.localizedDescription)"
                    )
                }
            }
            do {
                try FileManager.default.removeItem(at: plistURL)
            } catch {
                OrbitMacLogger.shared.log(
                    category: "login-item",
                    level: .warning,
                    message: "Failed to remove legacy LaunchAgent \(plistURL.lastPathComponent): \(error.localizedDescription)"
                )
            }
        }
        if registerNativeService && SMAppService.mainApp.status != .enabled {
            do {
                try SMAppService.mainApp.register()
            } catch {
                OrbitMacLogger.shared.log(
                    category: "login-item",
                    level: .warning,
                    message: "Failed to register SMAppService during legacy migration: \(error.localizedDescription)"
                )
            }
        }
        return found
    }
}
