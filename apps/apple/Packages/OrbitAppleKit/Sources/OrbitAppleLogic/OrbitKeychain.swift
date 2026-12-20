import Foundation
import Security

// MARK: - Hardware Keychain Master Key & Stable Device Identity

public enum OrbitKeychainError: LocalizedError, Equatable, Sendable {
    case csprngFailed(OSStatus)
    case keychainStatus(OSStatus)
    case invalidKeyLength(Int)
    case protectedFileFallbackDisabled

    public var errorDescription: String? {
        switch self {
        case let .csprngFailed(status):
            return "CSPRNG key generation failed (status \(status))."
        case let .keychainStatus(status):
            return "Keychain operation failed (status \(status))."
        case let .invalidKeyLength(count):
            return "Expected a 32-byte master key, got \(count) bytes."
        case .protectedFileFallbackDisabled:
            return "Protected file fallback is disabled on this platform; a signed Data Protection Keychain entitlement is required."
        }
    }
}

/// Platform security policy controlling Keychain access and file fallback behavior.
/// - On **macOS**, Data Protection Keychain (`kSecUseDataProtectionKeychain = true`) is required
///   and silent plaintext file fallback is strictly disabled so unsigned/misconfigured builds
///   never silently downgrade SQLite master key storage to a disk file (`apple-native-client-rfc.md` §8).
/// - On **iOS**, hardware Keychain is default with protected file fallback permitted solely when
///   explicitly passed a `fallbackDirectory` in unsigned simulator/unit-test sandboxes.
public struct OrbitKeychainPolicy: Equatable, Hashable, Sendable {
    public let useDataProtectionKeychain: Bool
    public let allowProtectedFileFallback: Bool
    public let accessGroup: String?

    public init(
        useDataProtectionKeychain: Bool,
        allowProtectedFileFallback: Bool,
        accessGroup: String? = nil
    ) {
        self.useDataProtectionKeychain = useDataProtectionKeychain
        self.allowProtectedFileFallback = allowProtectedFileFallback
        self.accessGroup = accessGroup
    }

    public static let iOSDefault = OrbitKeychainPolicy(
        useDataProtectionKeychain: false,
        allowProtectedFileFallback: true
    )

    public static let macOSDefault = OrbitKeychainPolicy(
        useDataProtectionKeychain: true,
        allowProtectedFileFallback: false
    )

    public static var platformDefault: OrbitKeychainPolicy {
        #if os(macOS)
        return .macOSDefault
        #else
        return .iOSDefault
        #endif
    }
}

/// Manages the 32-byte AES-256 master key protecting `orbit-store` SQLite secrets
/// inside Apple Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
public final class OrbitKeychain: @unchecked Sendable {
    public static let shared = OrbitKeychain()

    public static let masterKeyByteCount = 32
    public static let defaultService = "dev.orbit.app.security"
    public static let masterKeyAccount = "orbit.local-store.master-key.v1"
    public static let pushDeviceIdAccount = "orbit.push.device-id.v1"

    private let service: String
    public let policy: OrbitKeychainPolicy

    public init(
        service: String = OrbitKeychain.defaultService,
        policy: OrbitKeychainPolicy = .platformDefault
    ) {
        self.service = service
        self.policy = policy
    }

    public enum MasterKeySource: String, Equatable, Sendable {
        case hardwareKeychain
        case protectedFileFallback
    }

    public struct MasterKeyResult: Equatable, Sendable {
        public let key: Data
        public let source: MasterKeySource
        public let newlyGenerated: Bool
    }

    /// Loads or generates the 32-byte master key for `OrbitMobileCore.newWithMasterKey` / `openDesktop`.
    /// Never overwrites an existing key. When `policy.allowProtectedFileFallback == false` (default on macOS),
    /// `fallbackDirectory` is ignored and any Keychain entitlement failure throws immediately.
    public func loadOrCreateMasterKey(fallbackDirectory: URL? = nil) throws -> MasterKeyResult {
        let effectiveFallbackDir: URL? = policy.allowProtectedFileFallback ? fallbackDirectory : nil
        var keychainUnavailable = false
        var keychainReadError: Error?
        do {
            if let existing = try readKeychainData(account: Self.masterKeyAccount) {
                guard existing.count == Self.masterKeyByteCount else {
                    throw OrbitKeychainError.invalidKeyLength(existing.count)
                }
                return MasterKeyResult(key: existing, source: .hardwareKeychain, newlyGenerated: false)
            }
        } catch {
            if effectiveFallbackDir == nil {
                throw error
            }
            keychainUnavailable = true
            keychainReadError = error
        }

        // If a protected fallback key already exists (e.g. from an unsigned local iOS build),
        // prefer reusing it directly rather than generating a conflicting new key.
        if let dir = effectiveFallbackDir, let migrated = readProtectedFallbackKey(in: dir) {
            if !keychainUnavailable, (try? writeKeychainData(migrated, account: Self.masterKeyAccount)) != nil {
                try? FileManager.default.removeItem(at: fallbackKeyURL(in: dir))
                return MasterKeyResult(key: migrated, source: .hardwareKeychain, newlyGenerated: false)
            }
            return MasterKeyResult(key: migrated, source: .protectedFileFallback, newlyGenerated: false)
        }

        // Never fabricate a brand-new fallback key when Keychain failed transiently (e.g. pre-first-unlock
        // `errSecInteractionNotAllowed`) and an existing encrypted SQLite database is already on disk.
        if keychainUnavailable, let dir = effectiveFallbackDir {
            let existingDb = dir.appendingPathComponent("orbit_ios_v3.sqlite", isDirectory: false)
            if FileManager.default.fileExists(atPath: existingDb.path), let err = keychainReadError {
                throw err
            }
        }

        let fresh = try Self.generateRandomBytes(count: Self.masterKeyByteCount)
        if !keychainUnavailable {
            do {
                try writeKeychainData(fresh, account: Self.masterKeyAccount)
                return MasterKeyResult(key: fresh, source: .hardwareKeychain, newlyGenerated: true)
            } catch {
                if let dir = effectiveFallbackDir {
                    let existingDb = dir.appendingPathComponent("orbit_ios_v3.sqlite", isDirectory: false)
                    if FileManager.default.fileExists(atPath: existingDb.path) {
                        throw error
                    }
                    try writeProtectedFallbackKey(fresh, in: dir)
                    return MasterKeyResult(key: fresh, source: .protectedFileFallback, newlyGenerated: true)
                }
                throw error
            }
        } else if let dir = effectiveFallbackDir {
            try writeProtectedFallbackKey(fresh, in: dir)
            return MasterKeyResult(key: fresh, source: .protectedFileFallback, newlyGenerated: true)
        }
        throw OrbitKeychainError.keychainStatus(errSecMissingEntitlement)
    }

    public func readExistingProtectedFallbackKey(in directory: URL) -> Data? {
        readProtectedFallbackKey(in: directory)
    }

    /// Returns a stable per-install push device identifier persisted in Keychain (or UserDefaults fallback).
    public func stablePushDeviceId() -> String {
        if let data = try? readKeychainData(account: Self.pushDeviceIdAccount),
           let id = String(data: data, encoding: .utf8),
           !id.isEmpty {
            return id
        }
        let defaultsKey = "orbit.ios.push.deviceId.v1"
        if let existing = UserDefaults.standard.string(forKey: defaultsKey), !existing.isEmpty {
            if let bytes = existing.data(using: .utf8) {
                try? writeKeychainData(bytes, account: Self.pushDeviceIdAccount)
            }
            return existing
        }
        let created = "ios-\(UUID().uuidString.lowercased())"
        if let bytes = created.data(using: .utf8) {
            try? writeKeychainData(bytes, account: Self.pushDeviceIdAccount)
        }
        UserDefaults.standard.set(created, forKey: defaultsKey)
        return created
    }

    public static func generateRandomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status: OSStatus = bytes.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, ptr)
        }
        guard status == errSecSuccess else {
            throw OrbitKeychainError.csprngFailed(status)
        }
        return bytes
    }

    // MARK: - Keychain Primitives

    private func baseQuery(account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account
        ]
        #if os(macOS)
        if policy.useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain] = true
        }
        #endif
        if let accessGroup = policy.accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup] = accessGroup
        }
        return query
    }

    private func readKeychainData(account: String) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecMatchLimit] = kSecMatchLimitOne
        query[kSecReturnData] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw OrbitKeychainError.keychainStatus(status)
        }
        return result as? Data
    }

    private func writeKeychainData(_ data: Data, account: String) throws {
        let query = baseQuery(account: account)
        var attributes = query
        attributes[kSecValueData] = data
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                query as CFDictionary,
                [
                    kSecValueData: data,
                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                ] as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw OrbitKeychainError.keychainStatus(updateStatus)
            }
            return
        }
        guard status == errSecSuccess else {
            throw OrbitKeychainError.keychainStatus(status)
        }
    }

    // MARK: - Protected File Fallback (Unsigned Sandbox / Unit Test Only)

    private func fallbackKeyURL(in directory: URL) -> URL {
        directory.appendingPathComponent(".orbit_master_key.bin", isDirectory: false)
    }

    private func readProtectedFallbackKey(in directory: URL) -> Data? {
        let url = fallbackKeyURL(in: directory)
        guard let data = try? Data(contentsOf: url), data.count == Self.masterKeyByteCount else {
            return nil
        }
        return data
    }

    private func writeProtectedFallbackKey(_ data: Data, in directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = fallbackKeyURL(in: directory)
        try data.write(to: url, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #if os(iOS)
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
