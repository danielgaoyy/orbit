import Foundation
import Observation

#if canImport(Sparkle)
import Sparkle
#endif

// MARK: - Sparkle 2 Updater, Remote-First Fleet Upgrade Planner & SSH Fallback (`apple-native-client-rfc.md` §5.4)

public enum OrbitMacUpdateChannel: String, Equatable, Sendable {
    case beta
    case stable

    public var defaultFeedURLString: String {
        switch self {
        case .beta: return "https://updates.orbit.dev/macos/beta/appcast.xml"
        case .stable: return "https://updates.orbit.dev/macos/stable/appcast.xml"
        }
    }
}

public struct OrbitMacFleetUpgradeTarget: Equatable, Sendable {
    public let hostId: String
    public let displayName: String
    public let isLocal: Bool
    public let isOnline: Bool
    public let sshAlias: String?
    public let remoteDaemonPort: UInt16?
    public let daemonVersion: String?
    public let daemonProtocolVersion: UInt32?

    public init(
        hostId: String,
        displayName: String,
        isLocal: Bool,
        isOnline: Bool,
        sshAlias: String? = nil,
        remoteDaemonPort: UInt16? = nil,
        daemonVersion: String? = nil,
        daemonProtocolVersion: UInt32? = nil
    ) {
        self.hostId = hostId
        self.displayName = displayName
        self.isLocal = isLocal
        self.isOnline = isOnline
        self.sshAlias = sshAlias
        self.remoteDaemonPort = remoteDaemonPort
        self.daemonVersion = daemonVersion
        self.daemonProtocolVersion = daemonProtocolVersion
    }
}

public enum OrbitMacRemoteHostUpgradeState: Equatable, Sendable {
    case pending
    case upgradingWire
    case upgradingSshFallback
    case verifyingReconnect
    case succeeded(version: String?)
    case failed(String)
}

public enum OrbitMacFleetUpgradePlanner {
    /// Returns online fleet targets ordered strictly **remote-first** before the local host
    /// (`docs/design/desktop-design-system.md` & RFC §5.4) so remote daemons upgrade before desktop relaunch.
    /// When `targetVersion` is provided, remote hosts whose live `daemonVersion` is already `>= targetVersion`
    /// are skipped to avoid redundant re-downloads and restarts.
    public static func orderedRemoteFirstTargets(
        from hosts: [OrbitMacFleetUpgradeTarget],
        targetVersion: String? = nil
    ) -> [OrbitMacFleetUpgradeTarget] {
        let cleanTarget = targetVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        return hosts
            .filter { host in
                guard host.isOnline && !host.isLocal else { return false }
                if let cleanTarget, !cleanTarget.isEmpty,
                   let liveVersion = host.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !liveVersion.isEmpty,
                   compareSemver(liveVersion, cleanTarget) >= 0 {
                    return false
                }
                return true
            }
            .sorted { lhs, rhs in
                if lhs.displayName != rhs.displayName {
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
                return lhs.hostId < rhs.hostId
            }
    }

    /// Formats combined wire + SSH fallback failures without masking the root wire error
    /// (mirrors `apps/desktop/src/state/host-upgrade-helpers.ts`).
    public static func formatWireAndSshFallbackError(wireError: String, sshError: String) -> String {
        let w = wireError.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = sshError.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireMsg = w.isEmpty ? "unknown error" : w
        let sshMsg = s.isEmpty ? "unknown error" : s
        return "Wire upgrade failed (\(wireMsg)); SSH fallback failed (\(sshMsg))"
    }

    /// Semver comparator handling optional leading `v`, prerelease tags, and build metadata cleanly.
    public static func compareSemver(_ lhs: String, _ rhs: String) -> Int {
        func parse(_ raw: String) -> (major: Int, minor: Int, patch: Int, prerelease: [String])? {
            var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
                cleaned.removeFirst()
            }
            // Strip +build metadata
            if let plusIdx = cleaned.firstIndex(of: "+") {
                cleaned = String(cleaned[..<plusIdx])
            }
            let mainAndPre = cleaned.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            guard let corePart = mainAndPre.first else { return nil }
            let nums = corePart.split(separator: ".").compactMap { Int($0) }
            guard nums.count == 3 else { return nil }
            let pre: [String] = mainAndPre.count > 1
                ? mainAndPre[1].split(separator: ".").map(String.init)
                : []
            return (nums[0], nums[1], nums[2], pre)
        }

        guard let a = parse(lhs), let b = parse(rhs) else {
            let cmp = lhs.compare(rhs, options: .numeric)
            if cmp == .orderedAscending { return -1 }
            if cmp == .orderedDescending { return 1 }
            return 0
        }

        if a.major != b.major { return a.major < b.major ? -1 : 1 }
        if a.minor != b.minor { return a.minor < b.minor ? -1 : 1 }
        if a.patch != b.patch { return a.patch < b.patch ? -1 : 1 }

        if a.prerelease.isEmpty && b.prerelease.isEmpty { return 0 }
        if a.prerelease.isEmpty { return 1 }
        if b.prerelease.isEmpty { return -1 }

        let count = min(a.prerelease.count, b.prerelease.count)
        for idx in 0..<count {
            let pA = a.prerelease[idx]
            let pB = b.prerelease[idx]
            if pA == pB { continue }
            if let nA = Int(pA), let nB = Int(pB) {
                return nA < nB ? -1 : 1
            }
            if Int(pA) != nil { return -1 }
            if Int(pB) != nil { return 1 }
            return pA < pB ? -1 : 1
        }
        if a.prerelease.count != b.prerelease.count {
            return a.prerelease.count < b.prerelease.count ? -1 : 1
        }
        return 0
    }
}

@MainActor
@Observable
public final class OrbitMacUpdaterController: NSObject {
    public enum Status: Equatable, Sendable {
        case idle
        case checking
        case updateAvailable(String)
        case upgradingRemoteFleet(currentHost: String, completed: Int, total: Int)
        case downloadingAppUpdate(version: String, progress: Double, detail: String)
        case verifyingAppUpdate(version: String, detail: String)
        case installingAppUpdate(version: String, detail: String)
        case pausedWithFailures(failedHostIds: [String], summary: String)
        case readyToRelaunch
        case upToDate
        case unavailable(String)
        case failed(String)
    }

    public static let defaultGitHubRepo = "danielgaoyy/orbit"

    public private(set) var channel: OrbitMacUpdateChannel
    public private(set) var feedURLString: String
    public private(set) var githubRepo: String
    public private(set) var currentVersion: String
    public private(set) var status: Status = .idle
    public private(set) var lastCheckedAt: Date?
    public private(set) var isSparkleLinked: Bool

    /// Reactive update metadata for the ambient toolbar update pill (`UPD-02`).
    public private(set) var availableUpdateVersion: String? = nil
    public private(set) var availableUpdateReleaseNotesURL: URL? = nil
    public private(set) var isCheckingForUpdates: Bool = false
    public private(set) var isInstallingUpdate: Bool = false
    public private(set) var lastCheckError: String? = nil
    public private(set) var upgradingHostIds: Set<String> = []
    public private(set) var failedRemoteHostIds: [String] = []
    public private(set) var remoteHostUpgradeStates: [String: OrbitMacRemoteHostUpgradeState] = [:]

    /// Optional provider supplying `OrbitDesktopCore` for SSH daemon upgrade fallback
    /// when `runRemoteFirstFleetUpgradePreflight` / `installAvailableUpdateWithRemoteGate`
    /// is invoked without an explicit `desktop` parameter.
    @ObservationIgnored
    public var desktopCoreProvider: (() -> OrbitDesktopCore?)?
    /// Handler invoked once a GitHub Release `.dmg` has been verified, mounted, and handed off
    /// to the detached atomic-swap coordinator so the running app exits cleanly for relaunch.
    @ObservationIgnored
    public var terminateForUpdateHandler: (@MainActor () -> Void)?

    @ObservationIgnored
    private let bundle: Bundle
    @ObservationIgnored
    private var ambientPollTask: Task<Void, Never>?
    @ObservationIgnored
    private var activePreflightTask: Task<[String], Never>?
    @ObservationIgnored
    private var activeInstallTask: Task<[String], Never>?
    @ObservationIgnored
    private var activeReleaseCheckTask: Task<Status, Never>?
    @ObservationIgnored
    private var didFinishCycleAsUpToDate: Bool = false
    @ObservationIgnored
    private var appInstallGeneration: UInt64 = 0
    @ObservationIgnored
    private var lastAppCheckReportedUpToDate: Bool = false
    @ObservationIgnored
    private let latestTagResolver: @Sendable (String, String) async throws -> String
    @ObservationIgnored
    internal var remoteHostUpgradeHandlerForTesting: (
        @MainActor (OrbitMacFleetUpgradeTarget, OrbitMobileCore, OrbitDesktopCore?, String?) async -> String?
    )? = nil
    @ObservationIgnored
    internal var appUpdateInstallerForTesting: (
        @Sendable (String, String, String, @escaping @Sendable (OrbitMacAppUpdateStage) -> Void) async throws -> Void
    )? = nil

    #if canImport(Sparkle)
    @ObservationIgnored
    private var sparkleController: SPUStandardUpdaterController?
    #endif

    private static let fastReconnectPollAttempts = 10
    private static let fastReconnectPollNs: UInt64 = 1_000_000_000
    private static let slowReconnectPollAttempts = 18
    private static let slowReconnectPollNs: UInt64 = 2_000_000_000
    private static let reconnectNudgeCooldownNs: UInt64 = 10_000_000_000

    public init(
        bundle: Bundle = .main,
        currentVersionOverride: String? = nil,
        latestTagResolver: (@Sendable (String, String) async throws -> String)? = nil
    ) {
        let rawChannel = (bundle.object(forInfoDictionaryKey: "OrbitUpdateChannel") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let resolvedChannel: OrbitMacUpdateChannel = (rawChannel == "stable") ? .stable : .beta
        self.bundle = bundle
        self.channel = resolvedChannel
        let infoFeed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedURLString = (infoFeed?.isEmpty == false ? infoFeed : nil) ?? resolvedChannel.defaultFeedURLString
        let infoRepo = (bundle.object(forInfoDictionaryKey: "OrbitGitHubRepo") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.githubRepo = (infoRepo?.isEmpty == false ? infoRepo : nil) ?? Self.defaultGitHubRepo
        let bundleVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentVersion = (currentVersionOverride?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? (bundleVersion?.isEmpty == false ? bundleVersion! : "")
        self.latestTagResolver = latestTagResolver ?? { repo, appVersion in
            try await Self.fetchLatestReleaseTagFromGitHub(repo: repo, userAgentVersion: appVersion)
        }

        #if canImport(Sparkle)
        self.isSparkleLinked = true
        #else
        self.isSparkleLinked = false
        #endif

        super.init()

        #if canImport(Sparkle)
        self.sparkleController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        #endif
    }

    deinit {
        ambientPollTask?.cancel()
        activePreflightTask?.cancel()
        activeInstallTask?.cancel()
        activeReleaseCheckTask?.cancel()
    }

    public nonisolated static func isNewerAvailableVersion(_ availableVersion: String?, than currentVersion: String) -> Bool {
        guard let cleanAvailable = availableVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cleanAvailable.isEmpty else {
            return false
        }
        let cleanCurrent = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCurrent.isEmpty else { return true }
        return OrbitMacFleetUpgradePlanner.compareSemver(cleanAvailable, cleanCurrent) > 0
    }

    public var hasAvailableAppUpdate: Bool {
        Self.isNewerAvailableVersion(availableUpdateVersion, than: currentVersion)
    }

    public var canCheckForUpdates: Bool {
        if isCheckingForUpdates || isInstallingUpdate || activePreflightTask != nil || activeInstallTask != nil {
            return false
        }
        switch status {
        case .checking, .upgradingRemoteFleet, .downloadingAppUpdate, .verifyingAppUpdate, .installingAppUpdate:
            return false
        default:
            return true
        }
    }

    /// Triggers an explicit user check-for-updates flow. When Sparkle 2 is linked in signed Beta/GA
    /// builds, delegates directly to `SPUStandardUpdaterController`; otherwise checks GitHub Releases
    /// via redirect (matching `apps/desktop/src-tauri/src/updater.rs` without `api.github.com` limits).
    public func checkForUpdates() {
        Task { @MainActor [weak self] in
            _ = await self?.checkForUpdatesAsync(userInitiated: true)
        }
    }

    /// Performs a single-flight update check and returns the settled `Status` for UI callers.
    /// Returns `nil` when a check or fleet upgrade is already in progress.
    @discardableResult
    public func checkForUpdatesAsync(userInitiated: Bool) async -> Status? {
        guard canCheckForUpdates else { return nil }
        lastCheckedAt = Date()
        lastCheckError = nil
        didFinishCycleAsUpToDate = false
        #if canImport(Sparkle)
        isCheckingForUpdates = true
        status = .checking
        if userInitiated {
            sparkleController?.checkForUpdates(nil)
            OrbitMacLogger.shared.log(category: "updater", level: .info, message: "Started user-initiated Sparkle update check (\(channel.rawValue))")
        } else {
            sparkleController?.updater.checkForUpdatesInBackground()
            OrbitMacLogger.shared.log(category: "updater", level: .debug, message: "Started quiet background Sparkle update check")
        }
        return status
        #else
        if let activeReleaseCheckTask {
            return await activeReleaseCheckTask.value
        }
        isCheckingForUpdates = true
        status = .checking
        let repo = githubRepo
        let installedVersion = currentVersion
        let resolver = latestTagResolver
        let task = Task<Status, Never> { @MainActor [weak self] in
            guard let self else { return .idle }
            defer {
                self.isCheckingForUpdates = false
                self.activeReleaseCheckTask = nil
            }
            do {
                let tag = try await resolver(repo, installedVersion)
                guard !Task.isCancelled,
                      !self.isInstallingUpdate,
                      self.activeInstallTask == nil,
                      self.activePreflightTask == nil else {
                    return self.status
                }
                let latestVersion = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let isNewer = Self.isNewerAvailableVersion(latestVersion, than: installedVersion)
                if isNewer {
                    self.lastAppCheckReportedUpToDate = false
                    self.availableUpdateVersion = latestVersion
                    self.availableUpdateReleaseNotesURL = URL(string: "https://github.com/\(repo)/releases/tag/\(tag)")
                    self.lastCheckError = nil
                    self.status = .updateAvailable(latestVersion)
                    OrbitMacLogger.shared.log(
                        category: "updater",
                        level: .info,
                        message: "GitHub Releases found newer Orbit version v\(latestVersion) (current=\(installedVersion.isEmpty ? "unknown" : installedVersion))"
                    )
                } else {
                    self.lastAppCheckReportedUpToDate = true
                    self.availableUpdateVersion = nil
                    self.availableUpdateReleaseNotesURL = nil
                    self.lastCheckError = nil
                    self.status = .upToDate
                    OrbitMacLogger.shared.log(
                        category: "updater",
                        level: userInitiated ? .info : .debug,
                        message: "GitHub Releases check reported Orbit is up to date (v\(installedVersion))"
                    )
                }
            } catch {
                guard !Task.isCancelled,
                      !self.isInstallingUpdate,
                      self.activeInstallTask == nil,
                      self.activePreflightTask == nil else {
                    return self.status
                }
                let message = error.localizedDescription
                self.lastAppCheckReportedUpToDate = false
                self.lastCheckError = message
                self.status = .failed(message)
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: userInitiated ? .warning : .debug,
                    message: "GitHub Releases update check failed: \(message)"
                )
            }
            return self.status
        }
        activeReleaseCheckTask = task
        return await task.value
        #endif
    }

    /// Runs an ambient background update check without stealing window focus or showing
    /// "You're up to date" alerts (`UPD-02`). Populates `availableUpdateVersion`.
    public func checkForUpdatesQuietly() {
        Task { @MainActor [weak self] in
            _ = await self?.checkForUpdatesAsync(userInitiated: false)
        }
    }

    public static func extractReleaseTag(from urlString: String) -> String? {
        let base = urlString.split(whereSeparator: { $0 == "?" || $0 == "#" }).first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let range = trimmed.range(of: "/releases/tag/", options: .backwards) else {
            return nil
        }
        let afterTag = String(trimmed[range.upperBound...])
        let tag = afterTag.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !tag.isEmpty, tag != ".", tag != "..", !tag.contains("..") else {
            return nil
        }
        return tag
    }

    private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static func fetchLatestReleaseTagFromGitHub(repo: String, userAgentVersion: String) async throws -> String {
        guard let latestURL = URL(string: "https://github.com/\(repo)/releases/latest") else {
            throw NSError(
                domain: "OrbitMacUpdater",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid GitHub releases URL for \(repo)"]
            )
        }
        let session = URLSession(
            configuration: .ephemeral,
            delegate: NoRedirectSessionDelegate(),
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }

        let userAgent = userAgentVersion.isEmpty ? "Orbit-macOS" : "Orbit-macOS/\(userAgentVersion)"
        var lastError: Error?

        // Prefer HEAD (0 body bytes, never consumes `api.github.com` 60 req/hr quota); fall back to GET.
        for method in ["HEAD", "GET"] {
            var request = URLRequest(url: latestURL)
            request.httpMethod = method
            request.timeoutInterval = 12
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (_, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if (300...399).contains(http.statusCode),
                       let location = http.value(forHTTPHeaderField: "Location"),
                       let tag = extractReleaseTag(from: location) {
                        return tag
                    }
                    if let finalURL = http.url?.absoluteString,
                       let tag = extractReleaseTag(from: finalURL) {
                        return tag
                    }
                    if method == "GET" {
                        throw NSError(
                            domain: "OrbitMacUpdater",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "GitHub Releases redirect did not include a version tag (HTTP \(http.statusCode))"]
                        )
                    }
                }
            } catch {
                lastError = error
                if method == "GET" {
                    throw error
                }
            }
        }
        throw lastError ?? NSError(
            domain: "OrbitMacUpdater",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Unable to resolve latest release tag from GitHub Releases"]
        )
    }

    /// Starts periodic ambient background revalidation (default every 6 hours, matching `desktop-design-system.md`).
    public func startAmbientUpdatePolling(intervalSeconds: TimeInterval = 6 * 3600) {
        ambientPollTask?.cancel()
        let clampedSeconds = max(300, intervalSeconds)
        ambientPollTask = Task { @MainActor [weak self] in
            // Initial gentle check after startup settles.
            do {
                try await Task.sleep(nanoseconds: 15_000_000_000)
            } catch {
                return
            }
            while !Task.isCancelled {
                self?.checkForUpdatesQuietly()
                do {
                    try await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
                } catch {
                    return
                }
            }
        }
    }

    public func stopAmbientUpdatePolling() {
        ambientPollTask?.cancel()
        ambientPollTask = nil
    }

    /// Remote-first fleet daemon upgrade preflight (`UPD-03`, `UPD-04`):
    /// 1. Orders online remote hosts strictly remote-first (never local Mac first).
    /// 2. Enforces per-host single-flight locking (`upgradingHostIds`).
    /// 3. Upgrades over wire (`upgradeHostDaemonOverWire`) with automatic SSH fallback
    ///    (`desktop.upgradeRemoteDaemonOverSsh(alias:explicitPort:)`) when wire fails (or protocol < 4)
    ///    and `sshAlias` is configured.
    /// 4. Runs multi-phase post-upgrade reconnect verification polling before marking each host ready.
    public func runRemoteFirstFleetUpgradePreflight(
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore? = nil,
        hosts: [FfiHostCard],
        targetVersion: String? = nil
    ) async -> [String] {
        guard !Task.isCancelled else {
            return ["Fleet upgrade cancelled"]
        }

        if let existingTask = activePreflightTask {
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .debug,
                message: "Coalescing concurrent remote fleet upgrade preflight onto active task"
            )
            let coalescedErrors = await existingTask.value
            if Task.isCancelled {
                return ["Fleet upgrade cancelled"]
            }
            return coalescedErrors
        }

        let task = Task<[String], Never> { @MainActor [weak self] in
            guard let self else { return ["Fleet upgrade cancelled"] }
            return await self.executeRemoteFirstFleetUpgradePreflight(
                core: core,
                desktop: desktop,
                hosts: hosts,
                targetVersion: targetVersion
            )
        }
        activePreflightTask = task
        defer {
            if activePreflightTask == task {
                activePreflightTask = nil
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func settledStatusAfterRemoteFleetPreflightSucceeded() -> Status {
        if let available = availableUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
           Self.isNewerAvailableVersion(available, than: currentVersion) {
            return isSparkleLinked ? .readyToRelaunch : .updateAvailable(available)
        }
        return lastAppCheckReportedUpToDate ? .upToDate : .idle
    }

    private func executeRemoteFirstFleetUpgradePreflight(
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore?,
        hosts: [FfiHostCard],
        targetVersion: String?
    ) async -> [String] {
        guard !Task.isCancelled else {
            let cancelMessage = "Fleet upgrade cancelled"
            lastCheckError = cancelMessage
            status = .failed(cancelMessage)
            return [cancelMessage]
        }

        let resolvedDesktop = desktop ?? desktopCoreProvider?()
        let explicitTarget = targetVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let availableTarget = availableUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTarget: String? = {
            if let explicitTarget, !explicitTarget.isEmpty { return explicitTarget }
            if let availableTarget, !availableTarget.isEmpty { return availableTarget }
            return nil
        }()

        // Merge live daemon versions from core overview + prior in-session successful upgrades so
        // rapid retries never re-trigger upgrades on hosts that already reached `resolvedTarget`.
        let liveOverview: FfiFleetOverview = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.fleetOverview()
        }
        let liveVersionByHostId: [String: String] = Dictionary(
            uniqueKeysWithValues: liveOverview.hosts.compactMap { host in
                guard let ver = host.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !ver.isEmpty else {
                    return nil
                }
                return (host.hostId, ver)
            }
        )

        let allCandidates: [OrbitMacFleetUpgradeTarget] = hosts.map { host in
            let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
            let freshestVersion: String? = {
                var best = host.daemonVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let live = liveVersionByHostId[host.hostId],
                   best == nil || best!.isEmpty || OrbitMacFleetUpgradePlanner.compareSemver(live, best!) > 0 {
                    best = live
                }
                if case let .succeeded(recorded?) = remoteHostUpgradeStates[host.hostId] {
                    let cleanRecorded = recorded.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanRecorded.isEmpty,
                       best == nil || best!.isEmpty || OrbitMacFleetUpgradePlanner.compareSemver(cleanRecorded, best!) > 0 {
                        best = cleanRecorded
                    }
                }
                return (best?.isEmpty == false) ? best : nil
            }()
            return OrbitMacFleetUpgradeTarget(
                hostId: host.hostId,
                displayName: host.displayName,
                isLocal: host.isLocal,
                isOnline: isOnline,
                sshAlias: host.sshAlias,
                remoteDaemonPort: host.remoteDaemonPort > 0 ? host.remoteDaemonPort : nil,
                daemonVersion: freshestVersion,
                daemonProtocolVersion: host.daemonProtocolVersion
            )
        }

        let targets = OrbitMacFleetUpgradePlanner.orderedRemoteFirstTargets(
            from: allCandidates,
            targetVersion: resolvedTarget
        )
        let targetIds = Set(targets.map(\.hostId))
        for candidate in allCandidates where candidate.isOnline && !candidate.isLocal && !targetIds.contains(candidate.hostId) {
            remoteHostUpgradeStates[candidate.hostId] = .succeeded(version: candidate.daemonVersion)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .debug,
                message: "Skipping remote daemon \(candidate.displayName): already at v\(candidate.daemonVersion ?? "unknown") (>= v\(resolvedTarget ?? ""))"
            )
        }

        guard !targets.isEmpty else {
            failedRemoteHostIds = []
            lastCheckError = nil
            status = settledStatusAfterRemoteFleetPreflightSucceeded()
            return []
        }

        var errors: [String] = []
        var failedIds: [String] = []
        var wasCancelled = false

        for target in targets {
            remoteHostUpgradeStates[target.hostId] = .pending
        }

        for (idx, target) in targets.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            upgradingHostIds.insert(target.hostId)
            defer { upgradingHostIds.remove(target.hostId) }

            status = .upgradingRemoteFleet(currentHost: target.displayName, completed: idx, total: targets.count)

            let hostError: String?
            if let testHandler = remoteHostUpgradeHandlerForTesting {
                hostError = await testHandler(target, core, resolvedDesktop, resolvedTarget)
            } else {
                hostError = await upgradeAndVerifySingleRemoteHost(
                    target: target,
                    core: core,
                    desktop: resolvedDesktop,
                    targetVersion: resolvedTarget
                )
            }

            if Task.isCancelled {
                wasCancelled = true
                break
            }

            if let hostError {
                failedIds.append(target.hostId)
                errors.append("\(target.displayName): \(hostError)")
                remoteHostUpgradeStates[target.hostId] = .failed(hostError)
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .error,
                    message: "Remote daemon upgrade failed on \(target.displayName): \(hostError)"
                )
            } else if case .succeeded = remoteHostUpgradeStates[target.hostId] {
                // Already recorded by `upgradeAndVerifySingleRemoteHost`.
            } else {
                remoteHostUpgradeStates[target.hostId] = .succeeded(version: resolvedTarget ?? target.daemonVersion)
            }
        }

        if wasCancelled || Task.isCancelled {
            let cancelMessage = "Fleet upgrade cancelled"
            failedRemoteHostIds = failedIds
            lastCheckError = cancelMessage
            status = .failed(cancelMessage)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .warning,
                message: cancelMessage
            )
            return [cancelMessage]
        }

        failedRemoteHostIds = failedIds
        if errors.isEmpty {
            status = settledStatusAfterRemoteFleetPreflightSucceeded()
            lastCheckError = nil
        } else {
            let summary = errors.joined(separator: "; ")
            lastCheckError = summary
            status = .pausedWithFailures(failedHostIds: failedIds, summary: summary)
        }
        return errors
    }

    /// Strict remote-first fleet upgrade gate followed by local desktop self-update (`UPD-03`):
    /// upgrades all online remote daemons behind `targetVersion` first (with SSH fallback + reconnect
    /// verification), pauses local desktop update if any remote host fails, and installs the local
    /// macOS app update via Sparkle (when linked) or direct SHA-256-verified GitHub Release `.dmg`
    /// atomic swap + relaunch.
    @discardableResult
    public func installAvailableUpdateWithRemoteGate(
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore? = nil,
        hosts: [FfiHostCard],
        targetVersion: String? = nil
    ) async -> [String] {
        guard !Task.isCancelled else {
            return ["Fleet upgrade cancelled"]
        }

        if let existingTask = activeInstallTask {
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .debug,
                message: "Coalescing concurrent app update install onto active task"
            )
            let coalescedErrors = await existingTask.value
            if Task.isCancelled {
                return ["Fleet upgrade cancelled"]
            }
            return coalescedErrors
        }

        let task = Task<[String], Never> { @MainActor [weak self] in
            guard let self else { return ["Fleet upgrade cancelled"] }
            return await self.executeInstallAvailableUpdateWithRemoteGate(
                core: core,
                desktop: desktop,
                hosts: hosts,
                targetVersion: targetVersion
            )
        }
        activeInstallTask = task
        defer {
            if activeInstallTask == task {
                activeInstallTask = nil
            }
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func executeInstallAvailableUpdateWithRemoteGate(
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore?,
        hosts: [FfiHostCard],
        targetVersion: String?
    ) async -> [String] {
        activeReleaseCheckTask?.cancel()
        activeReleaseCheckTask = nil
        isCheckingForUpdates = false
        let resolvedTarget = (targetVersion ?? availableUpdateVersion)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let errors = await runRemoteFirstFleetUpgradePreflight(
            core: core,
            desktop: desktop,
            hosts: hosts,
            targetVersion: resolvedTarget
        )
        guard !Task.isCancelled else {
            isInstallingUpdate = false
            return ["Fleet upgrade cancelled"]
        }
        guard errors.isEmpty else {
            isInstallingUpdate = false
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .warning,
                message: "Paused local desktop update because \(errors.count) remote host upgrade(s) failed"
            )
            return errors
        }

        guard let targetVer = resolvedTarget,
              Self.isNewerAvailableVersion(targetVer, than: currentVersion) else {
            isInstallingUpdate = false
            return []
        }

        if isSparkleLinked {
            #if canImport(Sparkle)
            isCheckingForUpdates = true
            isInstallingUpdate = true
            lastCheckedAt = Date()
            lastCheckError = nil
            didFinishCycleAsUpToDate = false
            status = .checking
            sparkleController?.checkForUpdates(nil)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Started Sparkle desktop update after remote fleet preflight"
            )
            #else
            isInstallingUpdate = false
            #endif
            return []
        }

        // Direct in-app GitHub Release `.dmg` download + SHA-256 verification + atomic swap + relaunch.
        appInstallGeneration &+= 1
        let capturedInstallGen = appInstallGeneration
        isInstallingUpdate = true
        lastCheckError = nil
        status = .downloadingAppUpdate(
            version: targetVer,
            progress: 0.02,
            detail: "Preparing Orbit v\(targetVer) update…"
        )
        let repo = githubRepo
        let installedVersion = currentVersion
        let appBundle = bundle
        let testInstaller = appUpdateInstallerForTesting
        let onStage: @Sendable (OrbitMacAppUpdateStage) -> Void = { [weak self] stage in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isInstallingUpdate,
                      self.appInstallGeneration == capturedInstallGen else { return }
                switch stage {
                case let .downloading(progress, detail):
                    self.status = .downloadingAppUpdate(version: targetVer, progress: progress, detail: detail)
                case let .verifying(detail):
                    self.status = .verifyingAppUpdate(version: targetVer, detail: detail)
                case let .installing(detail):
                    self.status = .installingAppUpdate(version: targetVer, detail: detail)
                }
            }
        }

        do {
            if let testInstaller {
                try await testInstaller(repo, targetVer, installedVersion, onStage)
            } else {
                try await OrbitMacSelfUpdateInstaller.downloadVerifyAndStageMacOSUpdate(
                    repo: repo,
                    targetVersionOrTag: targetVer,
                    currentVersion: installedVersion,
                    bundle: appBundle,
                    onStage: onStage
                )
            }
            if Task.isCancelled {
                appInstallGeneration &+= 1
                isInstallingUpdate = false
                status = .updateAvailable(targetVer)
                return ["App update cancelled"]
            }
            appInstallGeneration &+= 1
            status = .installingAppUpdate(
                version: targetVer,
                detail: "Installing Orbit v\(targetVer) and restarting…"
            )
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Staged macOS DMG self-update to v\(targetVer); requesting app termination for atomic swap & relaunch"
            )
            terminateForUpdateHandler?()
            return []
        } catch {
            let message = error.localizedDescription
            appInstallGeneration &+= 1
            isInstallingUpdate = false
            lastCheckError = message
            status = .failed(message)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .error,
                message: "macOS DMG self-update to v\(targetVer) failed: \(message)"
            )
            return [message]
        }
    }

    // MARK: - Single-Host Wire + SSH Fallback + Multi-Phase Reconnect Verification

    private func upgradeAndVerifySingleRemoteHost(
        target: OrbitMacFleetUpgradeTarget,
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore?,
        targetVersion: String?
    ) async -> String? {
        let supportsWireUpgrade = (target.daemonProtocolVersion ?? 4) >= 4
        var wireError: String? = nil
        var upgradeTriggered = false

        if supportsWireUpgrade {
            remoteHostUpgradeStates[target.hostId] = .upgradingWire
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Upgrading remote daemon \(target.displayName) over wire (target=\(targetVersion ?? "latest"))"
            )
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.upgradeHostDaemonOverWire(hostId: target.hostId, targetVersion: targetVersion)
                }
                upgradeTriggered = true
            } catch {
                wireError = error.localizedDescription
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .warning,
                    message: "Wire upgrade failed on \(target.displayName): \(error.localizedDescription)"
                )
            }
        } else {
            wireError = "Daemon protocol v\(target.daemonProtocolVersion ?? 0) does not support wire self-upgrade"
        }

        if Task.isCancelled {
            return nil
        }

        // Automatic SSH fallback when wire upgrade fails (or protocol < 4) and host has `sshAlias` configured.
        if !upgradeTriggered {
            let trimmedAlias = target.sshAlias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedAlias.isEmpty, let desktop else {
                return wireError ?? OrbitL10n.tr("Remote daemon upgrade failed")
            }

            remoteHostUpgradeStates[target.hostId] = .upgradingSshFallback
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Falling back to SSH daemon upgrade for \(target.displayName) (alias=\(trimmedAlias))"
            )
            do {
                let sshResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try desktop.upgradeRemoteDaemonOverSsh(
                        alias: trimmedAlias,
                        explicitPort: target.remoteDaemonPort
                    )
                }
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .info,
                    message: "SSH daemon upgrade succeeded on \(target.displayName): \(sshResult.summary)"
                )
                upgradeTriggered = true
            } catch {
                let combined = OrbitMacFleetUpgradePlanner.formatWireAndSshFallbackError(
                    wireError: wireError ?? "wire skipped",
                    sshError: error.localizedDescription
                )
                return combined
            }
        }

        if Task.isCancelled {
            return nil
        }

        // Multi-phase post-upgrade reconnect verification polling (`10 × 1s` + `18 × 2s`).
        remoteHostUpgradeStates[target.hostId] = .verifyingReconnect
        let verification = await verifyHostReconnectedAfterUpgrade(
            hostId: target.hostId,
            fromVersion: target.daemonVersion,
            targetVersion: targetVersion,
            core: core
        )
        if Task.isCancelled {
            return nil
        }
        if verification.online {
            remoteHostUpgradeStates[target.hostId] = .succeeded(version: verification.version)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Verified \(target.displayName) reconnected on v\(verification.version ?? "unknown")"
            )
            return nil
        }

        return OrbitL10n.tr("Daemon did not reconnect with updated version in time")
    }

    private func verifyHostReconnectedAfterUpgrade(
        hostId: String,
        fromVersion: String?,
        targetVersion: String?,
        core: OrbitMobileCore
    ) async -> (online: Bool, version: String?) {
        await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.connectHost(hostId: hostId)
        }

        let totalAttempts = Self.fastReconnectPollAttempts + Self.slowReconnectPollAttempts
        var observedOffline = false
        var cooldownRemainingNs = Self.reconnectNudgeCooldownNs
        var lastVersion: String? = nil

        for attempt in 0..<totalAttempts {
            guard !Task.isCancelled else { break }

            let overview: FfiFleetOverview = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.fleetOverview()
            }
            if let host = overview.hosts.first(where: { $0.hostId == hostId }) {
                let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                lastVersion = host.daemonVersion

                if !isOnline {
                    observedOffline = true
                }

                let sameTargetVersion: Bool = {
                    guard let fromVersion, !fromVersion.isEmpty,
                          let targetVersion, !targetVersion.isEmpty else { return false }
                    return OrbitMacFleetUpgradePlanner.compareSemver(fromVersion, targetVersion) == 0
                }()
                let versionAdvanced: Bool = {
                    guard let live = host.daemonVersion, !live.isEmpty else { return false }
                    if let fromVersion, !fromVersion.isEmpty {
                        return OrbitMacFleetUpgradePlanner.compareSemver(live, fromVersion) > 0
                    }
                    return true
                }()
                let meetsTarget: Bool = {
                    guard let live = host.daemonVersion, !live.isEmpty else { return targetVersion == nil }
                    guard let targetVersion, !targetVersion.isEmpty else { return true }
                    return OrbitMacFleetUpgradePlanner.compareSemver(live, targetVersion) >= 0
                }()

                if isOnline && meetsTarget && (versionAdvanced || (observedOffline && (targetVersion == nil || sameTargetVersion))) {
                    return (true, host.daemonVersion)
                }

                if !isOnline && cooldownRemainingNs == 0 && host.connectionState == .disconnected {
                    cooldownRemainingNs = Self.reconnectNudgeCooldownNs
                    await OrbitCoreExecutor.shared.run(lane: .utility) {
                        core.connectHost(hostId: hostId)
                    }
                }
            } else {
                observedOffline = true
            }

            if attempt + 1 < totalAttempts {
                let delayNs = attempt < Self.fastReconnectPollAttempts
                    ? Self.fastReconnectPollNs
                    : Self.slowReconnectPollNs
                do {
                    try await Task.sleep(nanoseconds: delayNs)
                } catch {
                    break
                }
                cooldownRemainingNs = cooldownRemainingNs > delayNs ? (cooldownRemainingNs - delayNs) : 0
            }
        }

        return (false, lastVersion)
    }
}

#if canImport(Sparkle)
extension OrbitMacUpdaterController: SPUUpdaterDelegate {
    public nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString.isEmpty ? item.versionString : item.displayVersionString
        let notesURL = item.releaseNotesURL
        Task { @MainActor [weak self] in
            guard let self else { return }
            let cleanVersion = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if Self.isNewerAvailableVersion(cleanVersion, than: self.currentVersion) {
                self.didFinishCycleAsUpToDate = false
                self.lastAppCheckReportedUpToDate = false
                self.availableUpdateVersion = cleanVersion
                self.availableUpdateReleaseNotesURL = notesURL
                self.isCheckingForUpdates = false
                self.lastCheckError = nil
                self.status = .readyToRelaunch
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .info,
                    message: "Sparkle found available Orbit update v\(cleanVersion)"
                )
            } else {
                self.didFinishCycleAsUpToDate = true
                self.lastAppCheckReportedUpToDate = true
                self.availableUpdateVersion = nil
                self.availableUpdateReleaseNotesURL = nil
                self.isCheckingForUpdates = false
                self.isInstallingUpdate = false
                self.lastCheckError = nil
                self.status = .upToDate
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .debug,
                    message: "Sparkle reported non-newer Orbit version v\(cleanVersion) (current=\(self.currentVersion)); treating as up to date"
                )
            }
        }
    }

    public nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.didFinishCycleAsUpToDate = true
            self.lastAppCheckReportedUpToDate = true
            self.availableUpdateVersion = nil
            self.availableUpdateReleaseNotesURL = nil
            self.isCheckingForUpdates = false
            self.isInstallingUpdate = false
            self.lastCheckError = nil
            self.status = .upToDate
            OrbitMacLogger.shared.log(category: "updater", level: .debug, message: "Sparkle reported Orbit is up to date")
        }
    }

    public nonisolated func updater(
        _ updater: SPUUpdater,
        willDownloadUpdate item: SUAppcastItem,
        with request: NSMutableURLRequest
    ) {
        let version = item.displayVersionString.isEmpty ? item.versionString : item.displayVersionString
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isInstallingUpdate = true
            self.lastCheckError = nil
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Sparkle downloading Orbit update v\(version)"
            )
        }
    }

    public nonisolated func updater(
        _ updater: SPUUpdater,
        failedToDownloadUpdate item: SUAppcastItem,
        error: any Error
    ) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isInstallingUpdate = false
            self.isCheckingForUpdates = false
            self.lastAppCheckReportedUpToDate = false
            self.lastCheckError = message
            self.status = .failed(message)
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .error,
                message: "Sparkle failed to download update: \(message)"
            )
        }
    }

    public nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isInstallingUpdate = false
            self.isCheckingForUpdates = false
            if self.didFinishCycleAsUpToDate {
                self.didFinishCycleAsUpToDate = false
                return
            }
            if let message {
                self.lastAppCheckReportedUpToDate = false
                self.lastCheckError = message
                self.status = .failed(message)
                OrbitMacLogger.shared.log(
                    category: "updater",
                    level: .warning,
                    message: "Sparkle update cycle ended with error: \(message)"
                )
            } else if case .checking = self.status {
                if self.hasAvailableAppUpdate {
                    self.status = .readyToRelaunch
                } else {
                    self.lastAppCheckReportedUpToDate = true
                    self.status = .upToDate
                }
            }
        }
    }
}
#endif
