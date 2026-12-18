import Foundation

// MARK: - Platform Service Protocols (Injected Differently by apps/ios vs apps/macos)

public struct OrbitClipboardImagePayload: Equatable, Sendable {
    public let data: Data
    public let mimeType: String
    public let suggestedFileName: String

    public init(data: Data, mimeType: String, suggestedFileName: String) {
        self.data = data
        self.mimeType = mimeType
        self.suggestedFileName = suggestedFileName
    }
}

public protocol OrbitClipboardService: Sendable {
    @MainActor func copyText(_ text: String)
    @MainActor func readText() -> String?
    @MainActor func readImages() -> [OrbitClipboardImagePayload]
}

public protocol OrbitFilePickerService: Sendable {
    @MainActor func pickDirectory(startingAt initialURL: URL?) async -> URL?
    @MainActor func pickFiles(allowingMultiple: Bool) async -> [URL]
    @MainActor func pickSaveDestination(suggestedFileName: String) async -> URL?
}

public enum OrbitPlatformHapticEvent: Equatable, Sendable {
    case selection
    case lightImpact
    case mediumImpact
    case success
    case warning
    case error
}

public protocol OrbitHapticsService: Sendable {
    @MainActor func trigger(_ event: OrbitPlatformHapticEvent)
}

/// Platform lifecycle semantics:
/// - iOS marks core backgrounded when the scene moves to background to conserve battery & sockets.
/// - macOS MUST NEVER mark core backgrounded when the main window loses focus, minimizes, or hides
///   to the MenuBar — otherwise MenuBar HUD, global hotkey panel, and approval notifications go silent.
public protocol OrbitLifecycleService: Sendable {
    var shouldSuspendCoreWhenWindowHidden: Bool { get }
    @MainActor func preventIdleSleep(reason: String) -> AnyObject?
}

public protocol OrbitLinkService: Sendable {
    @MainActor func openExternalURL(_ url: URL, preferInAppBrowser: Bool) async -> Bool
}

public protocol OrbitStorageService: Sendable {
    func databaseURL() throws -> URL
    func legacySeedDatabaseURL() -> URL?
    func keychainPolicy() -> OrbitKeychainPolicy
}

public struct OrbitApprovalNotificationRequest: Equatable, Sendable {
    public let identifier: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let body: String

    public init(identifier: String, hostId: String, agentId: String, title: String, body: String) {
        self.identifier = identifier
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.body = body
    }
}

public protocol OrbitNotificationService: Sendable {
    @MainActor func requestAuthorizationIfNeeded() async -> Bool
    @MainActor func postApprovalNotification(_ request: OrbitApprovalNotificationRequest) async
    @MainActor func updateBadgeCount(_ count: Int)
}

public protocol OrbitFrameTimingService: Sendable {
    @MainActor func currentRefreshRateHz() -> Double
}
