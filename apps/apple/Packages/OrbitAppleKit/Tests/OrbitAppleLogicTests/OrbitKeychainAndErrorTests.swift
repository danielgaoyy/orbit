import Foundation
import OrbitAppleLogic
import XCTest

final class OrbitKeychainAndErrorTests: XCTestCase {
    func testMacOSKeychainPolicyDisablesSilentFileFallback() throws {
        XCTAssertTrue(OrbitKeychainPolicy.macOSDefault.useDataProtectionKeychain)
        XCTAssertFalse(OrbitKeychainPolicy.macOSDefault.allowProtectedFileFallback)
        XCTAssertTrue(OrbitKeychainPolicy.iOSDefault.allowProtectedFileFallback)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-macos-kc-policy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let serviceName = "dev.orbit.macos.unit-test.\(UUID().uuidString)"
        let kc = OrbitKeychain(service: serviceName, policy: .macOSDefault)
        // Even if a caller passes a fallbackDirectory, macOS policy MUST NEVER write a plaintext file fallback.
        do {
            let res = try kc.loadOrCreateMasterKey(fallbackDirectory: tempDir)
            XCTAssertEqual(res.source, .hardwareKeychain)
        } catch {
            // Expected in unsigned CLI/CI `swift test` without Data Protection Keychain entitlements.
            XCTAssertNil(
                kc.readExistingProtectedFallbackKey(in: tempDir),
                "macOS policy must never silently create .orbit_master_key.bin fallback"
            )
        }
        let fallbackPath = tempDir.appendingPathComponent(".orbit_master_key.bin").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: fallbackPath))
    }

    func testExplicitFallbackPolicyPersistsIdenticalMasterKey() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbit-kc-fallback-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let policy = OrbitKeychainPolicy(useDataProtectionKeychain: true, allowProtectedFileFallback: true)
        let kc = OrbitKeychain(service: "dev.orbit.unit-test.\(UUID().uuidString)", policy: policy)
        let first = try kc.loadOrCreateMasterKey(fallbackDirectory: tempDir)
        let second = try kc.loadOrCreateMasterKey(fallbackDirectory: tempDir)
        XCTAssertEqual(first.key.count, OrbitKeychain.masterKeyByteCount)
        XCTAssertEqual(first.key, second.key)
        XCTAssertFalse(second.newlyGenerated)
    }

    func testStructuredCoreErrorPrefixParsing() {
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "DATABASE_LOCKED: held by pid 42"),
            .databaseLocked(detail: "held by pid 42")
        )
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "MASTER_KEY_REQUIRED: /tmp/a.sqlite"),
            .masterKeyRequired(detail: "/tmp/a.sqlite")
        )
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "SEED_FAILED: corrupt page"),
            .seedFailed(detail: "corrupt page")
        )
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "CONCURRENT_READER: already active"),
            .concurrentReader(detail: "already active")
        )
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "UNSUPPORTED_PLATFORM: ios"),
            .unsupportedPlatform(detail: "ios")
        )
        XCTAssertEqual(
            OrbitCoreErrorKind.parse(rawDetail: "plain network timeout"),
            .other(detail: "plain network timeout")
        )
    }
}
