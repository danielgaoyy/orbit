import AppKit
import Foundation
import ServiceManagement
import UserNotifications

// MARK: - Interactive Native macOS Notifications (`UNUserNotificationCenter`)

@MainActor
public final class OrbitMacNotificationController: NSObject, UNUserNotificationCenterDelegate {
    public static let approvalCategoryId = "ORBIT_APPROVAL_CATEGORY"
    public static let approveActionId = "ORBIT_APPROVE_ACTION"
    public static let denyActionId = "ORBIT_DENY_ACTION"

    private var onApprovalDecision: ((String, String, String, String) -> Void)?
    private var onOpenSession: ((String, String) -> Void)?
    private var isConfigured = false

    public static var canUseUserNotifications: Bool {
        let isTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let isAppBundle = Bundle.main.bundleURL.pathExtension.lowercased() == "app"
        return !isTest && isAppBundle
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
        let category = UNNotificationCategory(
            identifier: Self.approvalCategoryId,
            actions: [approve, deny],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
    }

    public func postApprovalNotification(
        hostId: String,
        agentId: String,
        requestId: String,
        agentTitle: String,
        commandTitle: String
    ) {
        guard Self.canUseUserNotifications else { return }
        let content = UNMutableNotificationContent()
        content.title = agentTitle.isEmpty ? OrbitL10n.tr("Orbit Approval Required") : agentTitle
        content.body = commandTitle
        content.sound = .default
        content.categoryIdentifier = Self.approvalCategoryId
        content.userInfo = [
            "hostId": hostId,
            "agentId": agentId,
            "requestId": requestId,
        ]
        let req = UNNotificationRequest(
            identifier: "orbit-approval-\(requestId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let hostId = info["hostId"] as? String ?? ""
        let agentId = info["agentId"] as? String ?? ""
        let requestId = info["requestId"] as? String ?? ""
        let actionId = response.actionIdentifier
        guard !hostId.isEmpty, !agentId.isEmpty else { return }

        await MainActor.run { [weak self] in
            guard let self else { return }
            if actionId == Self.approveActionId && !requestId.isEmpty {
                self.onApprovalDecision?(hostId, agentId, requestId, "allow")
            } else if actionId == Self.denyActionId && !requestId.isEmpty {
                self.onApprovalDecision?(hostId, agentId, requestId, "deny")
            } else {
                self.onOpenSession?(hostId, agentId)
            }
        }
    }
}

// MARK: - Launch at Login (`SMAppService.mainApp`) & Legacy Tauri LaunchAgent Migration (RFC §5.4)

public enum OrbitMacLaunchAtLoginService {
    /// Legacy Tauri desktop autostart plist filenames (NEVER touches `dev.orbit.daemon.plist`!).
    public static let legacyTauriLaunchAgentFilenames: [String] = [
        "dev.orbit.desktop.plist",
        "com.orbit.desktop.plist",
    ]

    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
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

    public static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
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
                if (try? proc.run()) != nil {
                    proc.waitUntilExit()
                }
            }
            try? FileManager.default.removeItem(at: plistURL)
        }
        if registerNativeService && SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        return found
    }
}
