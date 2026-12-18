import Foundation
import Observation

#if canImport(Sparkle)
import Sparkle
#endif

// MARK: - Sparkle 2 Beta Updater Scaffolding & Remote-First Fleet Upgrade Planner (`apple-native-client-rfc.md` §5.4)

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

    public init(hostId: String, displayName: String, isLocal: Bool, isOnline: Bool) {
        self.hostId = hostId
        self.displayName = displayName
        self.isLocal = isLocal
        self.isOnline = isOnline
    }
}

public enum OrbitMacFleetUpgradePlanner {
    /// Returns online fleet targets ordered strictly **remote-first** before the local host
    /// (`docs/design/desktop-design-system.md` & RFC §5.4) so remote daemons upgrade before desktop relaunch.
    public static func orderedRemoteFirstTargets(from hosts: [OrbitMacFleetUpgradeTarget]) -> [OrbitMacFleetUpgradeTarget] {
        hosts
            .filter { $0.isOnline && !$0.isLocal }
            .sorted { lhs, rhs in
                if lhs.displayName != rhs.displayName {
                    return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
                }
                return lhs.hostId < rhs.hostId
            }
    }
}

@MainActor
@Observable
public final class OrbitMacUpdaterController: NSObject {
    public enum Status: Equatable, Sendable {
        case idle
        case checking
        case upgradingRemoteFleet(currentHost: String, completed: Int, total: Int)
        case readyToRelaunch
        case upToDate
        case unavailable(String)
        case failed(String)
    }

    public private(set) var channel: OrbitMacUpdateChannel
    public private(set) var feedURLString: String
    public private(set) var status: Status = .idle
    public private(set) var lastCheckedAt: Date?
    public private(set) var isSparkleLinked: Bool

    #if canImport(Sparkle)
    @ObservationIgnored
    private var sparkleController: SPUStandardUpdaterController?
    #endif

    public init(bundle: Bundle = .main) {
        let rawChannel = (bundle.object(forInfoDictionaryKey: "OrbitUpdateChannel") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let resolvedChannel: OrbitMacUpdateChannel = (rawChannel == "stable") ? .stable : .beta
        self.channel = resolvedChannel
        let infoFeed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedURLString = (infoFeed?.isEmpty == false ? infoFeed : nil) ?? resolvedChannel.defaultFeedURLString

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

    public var canCheckForUpdates: Bool {
        if case .checking = status { return false }
        if case .upgradingRemoteFleet = status { return false }
        return true
    }

    /// Triggers an explicit user check-for-updates flow. When Sparkle 2 is linked in signed Beta/GA
    /// builds, delegates directly to `SPUStandardUpdaterController`; in ad-hoc local builds without
    /// Sparkle, reports channel/appcast readiness cleanly without crashing.
    public func checkForUpdates() {
        lastCheckedAt = Date()
        #if canImport(Sparkle)
        status = .checking
        sparkleController?.checkForUpdates(nil)
        #else
        status = .unavailable(
            "Sparkle 2 Beta appcast configured (\(feedURLString)); signed release packaging links Sparkle.framework."
        )
        #endif
    }

    /// Remote-first fleet daemon upgrade hook invoked prior to Sparkle relaunch (RFC §5.4).
    /// Upgrades all online remote fleet hosts via `upgradeHostDaemonOverWire` before local relaunch.
    public func runRemoteFirstFleetUpgradePreflight(
        core: OrbitMobileCore,
        hosts: [FfiHostCard],
        targetVersion: String? = nil
    ) async -> [String] {
        let targets = OrbitMacFleetUpgradePlanner.orderedRemoteFirstTargets(
            from: hosts.map { host in
                let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                return OrbitMacFleetUpgradeTarget(
                    hostId: host.hostId,
                    displayName: host.displayName,
                    isLocal: host.isLocal,
                    isOnline: isOnline
                )
            }
        )
        guard !targets.isEmpty else {
            status = .readyToRelaunch
            return []
        }

        var errors: [String] = []
        for (idx, target) in targets.enumerated() {
            status = .upgradingRemoteFleet(currentHost: target.displayName, completed: idx, total: targets.count)
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                    try core.upgradeHostDaemonOverWire(hostId: target.hostId, targetVersion: targetVersion)
                }
            } catch {
                errors.append("\(target.displayName): \(error.localizedDescription)")
            }
        }
        status = errors.isEmpty ? .readyToRelaunch : .failed(errors.joined(separator: "; "))
        return errors
    }
}

#if canImport(Sparkle)
extension OrbitMacUpdaterController: SPUUpdaterDelegate {
    public nonisolated func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: (any Error)?
    ) {
        let message = error?.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let message {
                self.status = .failed(message)
            } else if case .checking = self.status {
                self.status = .upToDate
            }
        }
    }
}
#endif
