import Foundation
import OrbitAppleLogic
import OrbitCoreFFI

// MARK: - High-Level Apple Desktop Core Bootstrap (`OrbitMobileCore.openDesktop`)

public struct OrbitDesktopCoreSession: @unchecked Sendable {
    public let core: OrbitMobileCore
    public let desktop: OrbitDesktopCore
    public let dbURL: URL
    public let masterKeySource: OrbitKeychain.MasterKeySource

    public init(
        core: OrbitMobileCore,
        desktop: OrbitDesktopCore,
        dbURL: URL,
        masterKeySource: OrbitKeychain.MasterKeySource
    ) {
        self.core = core
        self.desktop = desktop
        self.dbURL = dbURL
        self.masterKeySource = masterKeySource
    }
}

public enum OrbitDesktopBootstrapError: LocalizedError, Equatable, Sendable {
    case keychainFailure(String)
    case coreOpenFailure(OrbitCoreErrorKind)

    public var errorDescription: String? {
        switch self {
        case let .keychainFailure(detail):
            return detail
        case let .coreOpenFailure(kind):
            return kind.userReadableDetail
        }
    }
}

/// Opens the native macOS desktop core with advisory exclusive file locking, macOS Data Protection
/// Keychain master key, online backup seeding from legacy `desktop-client.sqlite`, and desktop
/// Tokio worker threads (`4..=8` with Darwin QoS).
public enum OrbitDesktopBootstrap {
    private static let registerLargeStackWorkersOnce: Void = {
        OrbitCoreExecutor.registerThreadInitHook {
            orbitMarkCurrentThreadLargeStack()
        }
    }()

    public static func openDesktopCore(
        dbURL: URL,
        legacySeedURL: URL? = nil,
        keychain: OrbitKeychain = OrbitKeychain(policy: .macOSDefault),
        autoDiscoverLocalDaemon: Bool = true,
        lockRetryTimeoutMs: UInt32? = 2_000,
        workerThreads: UInt32? = nil,
        executor: OrbitCoreExecutor = .shared
    ) async throws -> OrbitDesktopCoreSession {
        _ = registerLargeStackWorkersOnce
        return try await executor.runThrowing(lane: .userInitiated) {
            let keyResult: OrbitKeychain.MasterKeyResult
            do {
                keyResult = try keychain.loadOrCreateMasterKey(fallbackDirectory: nil)
            } catch {
                throw OrbitDesktopBootstrapError.keychainFailure(error.localizedDescription)
            }

            let request = FfiDesktopOpenRequest(
                dbPath: dbURL.path,
                autoDiscoverLocalDaemon: autoDiscoverLocalDaemon,
                masterKeyBytes: keyResult.key,
                requireExclusiveLock: true,
                lockRetryTimeoutMs: lockRetryTimeoutMs,
                backupSeedFrom: legacySeedURL?.path,
                workerThreads: workerThreads
            )

            do {
                let core = try OrbitMobileCore.openDesktop(req: request)
                let desktop = core.desktopBridge()
                return OrbitDesktopCoreSession(
                    core: core,
                    desktop: desktop,
                    dbURL: dbURL,
                    masterKeySource: keyResult.source
                )
            } catch let FfiOrbitError.Core(detail) {
                throw OrbitDesktopBootstrapError.coreOpenFailure(OrbitCoreErrorKind.parse(rawDetail: detail))
            } catch {
                throw OrbitDesktopBootstrapError.coreOpenFailure(.other(detail: error.localizedDescription))
            }
        }
    }

    /// Parses any `Error` thrown by UniFFI into a typed `OrbitCoreErrorKind`.
    public static func classifyError(_ error: Error) -> OrbitCoreErrorKind {
        if let ffiError = error as? FfiOrbitError {
            switch ffiError {
            case let .Core(detail):
                return OrbitCoreErrorKind.parse(rawDetail: detail)
            }
        }
        return OrbitCoreErrorKind.parse(rawDetail: error.localizedDescription)
    }
}
