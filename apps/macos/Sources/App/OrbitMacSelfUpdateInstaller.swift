import CryptoKit
import Darwin
import Foundation
import os
import Security

// MARK: - Native macOS 1-Click GitHub Releases DMG Self-Updater

/// Live stage updates emitted while downloading, verifying, and installing a GitHub Release `.dmg`.
public enum OrbitMacAppUpdateStage: Equatable, Sendable {
    case downloading(progress: Double, detail: String)
    case verifying(detail: String)
    case installing(detail: String)
}

/// Persisted transaction record written before handing off atomic `.app` replacement to the
/// detached shell coordinator (`~/.orbit/macos-update-state.json` on Beta, `desktop-update-state.json` on GA).
public struct OrbitMacUpdateTransactionState: Codable, Equatable, Sendable {
    public let state: String // "installing" | "completed" | "failed"
    public let fromVersion: String
    public let targetVersion: String
    public let packageKind: String
    public let message: String?
    public let updatedAtMs: UInt64
    public let stagingDir: String?
    public let coordinatorPid: UInt32?

    enum CodingKeys: String, CodingKey {
        case state
        case fromVersion = "from_version"
        case targetVersion = "target_version"
        case packageKind = "package_kind"
        case message
        case updatedAtMs = "updated_at_ms"
        case stagingDir = "staging_dir"
        case coordinatorPid = "coordinator_pid"
    }

    public init(
        state: String,
        fromVersion: String,
        targetVersion: String,
        packageKind: String = "dmg",
        message: String? = nil,
        updatedAtMs: UInt64,
        stagingDir: String? = nil,
        coordinatorPid: UInt32? = nil
    ) {
        self.state = state
        self.fromVersion = fromVersion
        self.targetVersion = targetVersion
        self.packageKind = packageKind
        self.message = message
        self.updatedAtMs = updatedAtMs
        self.stagingDir = stagingDir
        self.coordinatorPid = coordinatorPid
    }
}

public enum OrbitMacUpdateStartupReconciliation: Equatable, Sendable {
    case none
    case completed(version: String)
    case failed(message: String)
}

public enum OrbitMacSelfUpdateInstaller {
    public static let stagingMarkerFilename = ".orbit-update-staging"
    public static let sha256SumsFilename = "SHA256SUMS.txt"
    public static let staleStagingMaxAgeSeconds: TimeInterval = 3600
    public static let maxDmgDownloadBytes: Int64 = 1024 * 1024 * 1024 // 1 GiB safety cap

    private static let allowedReleaseHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]
    private static let maxRedirects = 5

    // MARK: - Channel, Asset & Target Resolution

    /// Resolves the GitHub Release DMG asset filename and expected `CFBundleIdentifier` matching
    /// `scripts/package-macos-native.sh` (`dev.orbit.desktop` -> GA DMG, otherwise Beta Native DMG).
    public static func resolveAssetAndExpectedBundleId(
        bundleIdentifier: String?
    ) -> (assetName: String, expectedBundleId: String) {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "dev.orbit.desktop" {
            return ("Orbit-macOS-AppleSilicon.dmg", "dev.orbit.desktop")
        }
        return ("Orbit-macOS-Native-AppleSilicon.dmg", "dev.orbit.desktop.beta")
    }

    /// Resolves the `.app` bundle path to replace. Uses the currently running bundle unless running
    /// directly from a mounted `/Volumes/...` disk image or a non-`.app` test host, in which case
    /// it falls back to `/Applications/Orbit.app`.
    public static func resolveTargetAppBundleURL(bundleURL: URL = Bundle.main.bundleURL) -> URL {
        let standardized = bundleURL.standardizedFileURL
        if standardized.pathExtension.lowercased() == "app",
           !standardized.path.hasPrefix("/Volumes/") {
            return standardized
        }
        return URL(fileURLWithPath: "/Applications/Orbit.app", isDirectory: true)
    }

    public static func defaultStateFileURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        let homeDir: URL = {
            if let envHome = environment["ORBIT_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envHome.isEmpty {
                return URL(fileURLWithPath: (envHome as NSString).expandingTildeInPath, isDirectory: true)
            }
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbit", isDirectory: true)
        }()
        let trimmedId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filename = (trimmedId == "dev.orbit.desktop")
            ? "desktop-update-state.json"
            : "macos-update-state.json"
        return homeDir.appendingPathComponent(filename, isDirectory: false)
    }

    // MARK: - Tag, URL & Checksum Validation

    /// Strictly validates and normalizes a release tag (`vMAJOR.MINOR.PATCH[-prerelease]`),
    /// blocking path traversal, slashes, whitespace, or control characters.
    public static func normalizeAndValidateReleaseTag(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        let normalized: String
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            normalized = "v" + trimmed.dropFirst()
        } else {
            normalized = "v" + trimmed
        }
        let ver = String(normalized.dropFirst())
        let parts = ver.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let corePart = parts.first else { return nil }
        let coreSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard coreSegments.count == 3,
              coreSegments.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ ch in ch.isASCII && ch.isNumber }) }) else {
            return nil
        }
        if parts.count == 2 {
            let pre = String(parts[1])
            guard !pre.isEmpty,
                  !pre.contains(".."),
                  pre.allSatisfy({ ch in
                      ch.isASCII && (ch.isLetter || ch.isNumber || ch == "." || ch == "-")
                  }) else {
                return nil
            }
        }
        return normalized
    }

    /// Validates both tag syntax and strict forward progression (refuses downgrades or reinstalls).
    public static func validateUpgradeTargetTag(_ rawTag: String, currentVersion: String) throws -> String {
        guard let normalized = normalizeAndValidateReleaseTag(rawTag) else {
            throw makeError("Invalid release tag: \(rawTag)")
        }
        let targetVersion = String(normalized.dropFirst())
        guard OrbitMacUpdaterController.isNewerAvailableVersion(targetVersion, than: currentVersion) else {
            let cleanCur = currentVersion
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            throw makeError(
                "Refusing downgrade or reinstall: target \(normalized) is not newer than current v\(cleanCur)"
            )
        }
        return normalized
    }

    public static func isAllowedGitHubReleaseDownloadURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return allowedReleaseHosts.contains(host)
    }

    public static func fixedReleaseDownloadURLs(
        repo: String,
        tagName: String,
        assetName: String
    ) throws -> (assetURL: URL, sumsURL: URL) {
        let cleanRepo = repo.trimmingCharacters(in: .whitespacesAndNewlines)
        let repoParts = cleanRepo.split(separator: "/", omittingEmptySubsequences: false)
        guard repoParts.count == 2,
              repoParts.allSatisfy({ !$0.isEmpty && !$0.contains("..") && $0.allSatisfy({ c in
                  c.isASCII && (c.isLetter || c.isNumber || c == "." || c == "-" || c == "_")
              }) }) else {
            throw makeError("Invalid GitHub repository slug: \(repo)")
        }
        let base = "https://github.com/\(cleanRepo)/releases/download/\(tagName)"
        guard let assetURL = URL(string: "\(base)/\(assetName)"),
              let sumsURL = URL(string: "\(base)/\(sha256SumsFilename)"),
              isAllowedGitHubReleaseDownloadURL(assetURL),
              isAllowedGitHubReleaseDownloadURL(sumsURL) else {
            throw makeError("Failed to construct GitHub release download URLs for \(tagName)")
        }
        return (assetURL, sumsURL)
    }

    /// Parses a standard `sha256sum` / `shasum -a 256` manifest (`<64-hex>  [*]<filename>`).
    public static func parseExpectedSha256(from manifest: String, assetName: String) -> String? {
        let target = assetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        for rawLine in manifest.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let splitIdx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { continue }
            let hashPart = String(line[..<splitIdx]).lowercased()
            guard hashPart.count == 64,
                  hashPart.allSatisfy({ ch in
                      (ch >= "0" && ch <= "9") || (ch >= "a" && ch <= "f")
                  }) else {
                continue
            }
            var filePart = line[splitIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
            if filePart.hasPrefix("*") {
                filePart.removeFirst()
            }
            if filePart.hasPrefix("./") {
                filePart.removeFirst(2)
            }
            if filePart == target {
                return hashPart
            }
        }
        return nil
    }

    public static func computeFileSha256Hex(at fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 1024 * 1024
        while true {
            let data = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let data, !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - macOS OS Compatibility & Team ID Verification

    public static func compareMacOSVersion(_ lhs: String, _ rhs: String) -> Int {
        func parse(_ raw: String) -> (Int, Int, Int) {
            let cleaned = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            let parts = cleaned.split(separator: ".").map { segment -> Int in
                let digits = segment.prefix { $0.isASCII && $0.isNumber }
                return Int(digits) ?? 0
            }
            let major = parts.count > 0 ? parts[0] : 0
            let minor = parts.count > 1 ? parts[1] : 0
            let patch = parts.count > 2 ? parts[2] : 0
            return (major, minor, patch)
        }
        let a = parse(lhs)
        let b = parse(rhs)
        if a.0 != b.0 { return a.0 < b.0 ? -1 : 1 }
        if a.1 != b.1 { return a.1 < b.1 ? -1 : 1 }
        if a.2 != b.2 { return a.2 < b.2 ? -1 : 1 }
        return 0
    }

    public static func checkMacOSBundleOSCompatibility(
        hostOSVersion: String,
        bundleMinOSVersion: String?
    ) throws {
        guard let minRaw = bundleMinOSVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !minRaw.isEmpty else {
            return
        }
        let hostTrimmed = hostOSVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostTrimmed.isEmpty else { return }
        if compareMacOSVersion(hostTrimmed, minRaw) < 0 {
            throw makeError(
                "This Orbit update requires macOS \(minRaw) or later (this Mac is running macOS \(hostTrimmed)). Upgrade macOS before installing this release."
            )
        }
    }

    public static func extractTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("TeamIdentifier=") {
                let candidate = String(trimmed.dropFirst("TeamIdentifier=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.isEmpty || candidate.caseInsensitiveCompare("not set") == .orderedSame {
                    return nil
                }
                if candidate.count <= 16,
                   candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                    return candidate
                }
                return nil
            }
        }
        return nil
    }

    public static func verifyTeamIdentifier(
        expectedTeamId: String?,
        candidateTeamId: String?
    ) throws {
        guard let expected = expectedTeamId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else {
            return
        }
        let actual = candidateTeamId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let actual, !actual.isEmpty, actual == expected else {
            throw makeError(
                "macOS update rejected: Apple Developer Team ID mismatch (expected \(expected), got \(actual?.isEmpty == false ? actual! : "none"))."
            )
        }
    }

    // MARK: - Private 0700 Staging Directory & Stale Cleanup

    public static func isValidStagingDirectoryName(_ name: String) -> Bool {
        let prefix = "orbit-update-"
        guard name.hasPrefix(prefix) else { return false }
        let hex = name.dropFirst(prefix.count)
        return hex.count == 24 && hex.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") })
    }

    public static func createPrivateStagingDirectory(
        in baseDir: URL = FileManager.default.temporaryDirectory
    ) throws -> URL {
        for _ in 0..<16 {
            let dirName = "orbit-update-\(randomHex(byteCount: 12))"
            let candidate = baseDir.appendingPathComponent(dirName, isDirectory: true)
            let rc = mkdir(candidate.path, 0o700)
            if rc == 0 {
                let markerURL = candidate.appendingPathComponent(stagingMarkerFilename, isDirectory: false)
                let fd = open(markerURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
                if fd < 0 {
                    let err = errno
                    try? FileManager.default.removeItem(at: candidate)
                    throw makeError("Failed to create staging marker file (errno \(err))")
                }
                let markerBytes = Array("orbit-update-staging\n".utf8)
                let written = markerBytes.withUnsafeBytes { buf in
                    write(fd, buf.baseAddress, buf.count)
                }
                close(fd)
                if written != markerBytes.count {
                    try? FileManager.default.removeItem(at: candidate)
                    throw makeError("Failed to write staging marker file")
                }
                return candidate
            }
            if errno == EEXIST {
                continue
            }
            throw makeError("Failed to create private update staging directory: \(String(cString: strerror(errno)))")
        }
        throw makeError("Failed to allocate unique private update staging directory")
    }

    private static func createPrivateSubdir(parent: URL, name: String) throws -> URL {
        let path = parent.appendingPathComponent(name, isDirectory: true)
        guard mkdir(path.path, 0o700) == 0 else {
            throw makeError(
                "Failed to create temporary subdirectory \(path.path): \(String(cString: strerror(errno)))"
            )
        }
        return path
    }

    @discardableResult
    public static func sweepStaleStagingDirectories(
        in baseDir: URL = FileManager.default.temporaryDirectory,
        maxAgeSeconds: TimeInterval = staleStagingMaxAgeSeconds,
        activeStagingDir: URL? = nil
    ) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else {
            return 0
        }
        let activePath = activeStagingDir?.standardizedFileURL.path
        let now = Date()
        var removed = 0
        for entry in entries {
            guard isValidStagingDirectoryName(entry.lastPathComponent) else { continue }
            if let activePath, entry.standardizedFileURL.path == activePath {
                continue
            }
            guard let vals = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true else {
                continue
            }
            let marker = entry.appendingPathComponent(stagingMarkerFilename, isDirectory: false)
            guard let markerVals = try? marker.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
                  markerVals.isSymbolicLink != true,
                  markerVals.isRegularFile == true else {
                continue
            }
            if let modified = vals.contentModificationDate,
               now.timeIntervalSince(modified) >= maxAgeSeconds {
                if (try? fm.removeItem(at: entry)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    // MARK: - Persisted Transaction State & Startup Reconciliation

    public static func loadTransactionState(at url: URL = defaultStateFileURL()) -> OrbitMacUpdateTransactionState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OrbitMacUpdateTransactionState.self, from: data)
    }

    public static func saveTransactionState(
        _ state: OrbitMacUpdateTransactionState,
        to url: URL = defaultStateFileURL()
    ) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = try encoder.encode(state)
        let tmpURL = parent.appendingPathComponent(".macos-update-state.tmp.\(randomHex(byteCount: 8))")
        let fd = open(tmpURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw makeError("Failed to create temp update state file (errno \(errno))")
        }
        var writeFailed = false
        payload.withUnsafeBytes { raw in
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = write(fd, raw.baseAddress!.advanced(by: offset), remaining)
                if n <= 0 {
                    writeFailed = true
                    break
                }
                offset += n
                remaining -= n
            }
        }
        if !writeFailed {
            _ = fsync(fd)
        }
        close(fd)
        if writeFailed {
            try? fm.removeItem(at: tmpURL)
            throw makeError("Failed to write temp update state file")
        }
        if rename(tmpURL.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmpURL)
            throw makeError("Failed to replace update state file (errno \(err))")
        }
    }

    /// Reconciles any previous self-update transaction on startup and sweeps stale staging dirs.
    public static func reconcileStartupUpdateState(
        currentVersion: String,
        stateFileURL: URL = defaultStateFileURL(),
        stagingBaseDir: URL = FileManager.default.temporaryDirectory
    ) -> OrbitMacUpdateStartupReconciliation {
        let loaded = loadTransactionState(at: stateFileURL)
        let activeStaging: URL? = {
            guard let loaded,
                  loaded.state == "installing",
                  let path = loaded.stagingDir,
                  !path.isEmpty else {
                return nil
            }
            return URL(fileURLWithPath: path, isDirectory: true)
        }()
        let swept = sweepStaleStagingDirectories(in: stagingBaseDir, activeStagingDir: activeStaging)
        if swept > 0 {
            OrbitMacLogger.shared.log(
                category: "updater",
                level: .info,
                message: "Cleaned \(swept) stale macOS update staging director(ies)"
            )
        }

        guard let state = loaded else { return .none }
        let cleanCurrent = currentVersion
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let cleanTarget = state.targetVersion
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))

        switch state.state {
        case "failed":
            try? FileManager.default.removeItem(at: stateFileURL)
            let msg = state.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(message: (msg?.isEmpty == false ? msg! : "macOS update to v\(cleanTarget) failed"))
        case "installing":
            if !cleanCurrent.isEmpty,
               !cleanTarget.isEmpty,
               OrbitMacFleetUpgradePlanner.compareSemver(cleanCurrent, cleanTarget) >= 0 {
                try? FileManager.default.removeItem(at: stateFileURL)
                return .completed(version: cleanCurrent)
            }
            // Clear stale installing state if coordinator process is no longer alive.
            let coordinatorAlive: Bool = {
                guard let pid = state.coordinatorPid, pid > 0 else { return false }
                return kill(pid_t(pid), 0) == 0 || errno == EPERM
            }()
            let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
            let ageMs = nowMs > state.updatedAtMs ? (nowMs - state.updatedAtMs) : 0
            if !coordinatorAlive && ageMs > 15_000 {
                try? FileManager.default.removeItem(at: stateFileURL)
            }
            return .none
        default:
            return .none
        }
    }

    // MARK: - Detached Atomic-Swap Updater Script

    public static func shellSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    public static func buildMacOSDmgUpdaterScript(
        parentPid: UInt32,
        targetApp: URL,
        sourceApp: URL,
        mountDir: URL,
        stagingDir: URL,
        fromVersion: String,
        targetVersion: String,
        expectedBundleIdentifier: String,
        stateFile: URL,
        requireCodesign: Bool,
        expectedTeamId: String?
    ) -> String {
        let sqTarget = shellSingleQuote(targetApp.path)
        let sqSrcApp = shellSingleQuote(sourceApp.path)
        let sqMount = shellSingleQuote(mountDir.path)
        let sqStaging = shellSingleQuote(stagingDir.path)
        let sqFromVer = shellSingleQuote(fromVersion)
        let sqTargetVer = shellSingleQuote(targetVersion)
        let sqBundleId = shellSingleQuote(expectedBundleIdentifier)
        let sqStateFile = shellSingleQuote(stateFile.path)
        let sqExpectedTeamId = shellSingleQuote(expectedTeamId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let requireCodesignFlag = requireCodesign ? "1" : "0"
        let bundleBaseName: String = {
            let raw = targetApp.lastPathComponent
            if raw.isEmpty || raw.contains("/") || raw == "." || raw == ".." || !raw.lowercased().hasSuffix(".app") {
                return "Orbit.app"
            }
            return raw
        }()
        let sqFallbackName = shellSingleQuote(bundleBaseName)

        return """
        trap '' HUP
        TARGET_APP=\(sqTarget)
        FALLBACK_APP_NAME=\(sqFallbackName)
        FROM_VER=\(sqFromVer)
        TARGET_VER=\(sqTargetVer)
        EXPECTED_BUNDLE_ID=\(sqBundleId)
        STATE_FILE=\(sqStateFile)
        REQUIRE_CODESIGN=\(requireCodesignFlag)
        EXPECTED_TEAM_ID=\(sqExpectedTeamId)
        ACTIVE_PREV=""
        LAST_VALIDATE_ERROR=""
        write_failed_state() {
          MSG="$(printf '%s' "$1" | tr '"\\\\\\n\\r' ' ')"
          NOW_MS="$(($(date +%s) * 1000))"
          mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || true
          TMP_STATE="$STATE_FILE.tmp.$$"
          printf '{"state":"failed","from_version":"%s","target_version":"%s","package_kind":"dmg","message":"%s","updated_at_ms":%s}\\n' "$FROM_VER" "$TARGET_VER" "$MSG" "$NOW_MS" > "$TMP_STATE" && mv -f "$TMP_STATE" "$STATE_FILE" || rm -f "$TMP_STATE"
        }
        version_ge() {
          A_NORM="$1.0.0"
          B_NORM="$2.0.0"
          A_MAJ="$(printf '%s' "$A_NORM" | cut -d. -f1 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          A_MIN="$(printf '%s' "$A_NORM" | cut -d. -f2 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          A_PAT="$(printf '%s' "$A_NORM" | cut -d. -f3 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          B_MAJ="$(printf '%s' "$B_NORM" | cut -d. -f1 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          B_MIN="$(printf '%s' "$B_NORM" | cut -d. -f2 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          B_PAT="$(printf '%s' "$B_NORM" | cut -d. -f3 | sed 's/[^0-9].*//; s/^0*\\([0-9]\\)/\\1/')"
          A_MAJ="${A_MAJ:-0}"; A_MIN="${A_MIN:-0}"; A_PAT="${A_PAT:-0}"
          B_MAJ="${B_MAJ:-0}"; B_MIN="${B_MIN:-0}"; B_PAT="${B_PAT:-0}"
          if [ "$A_MAJ" -gt "$B_MAJ" ]; then return 0; fi
          if [ "$A_MAJ" -lt "$B_MAJ" ]; then return 1; fi
          if [ "$A_MIN" -gt "$B_MIN" ]; then return 0; fi
          if [ "$A_MIN" -lt "$B_MIN" ]; then return 1; fi
          if [ "$A_PAT" -ge "$B_PAT" ]; then return 0; fi
          return 1
        }
        i=0
        while [ "$i" -lt 120 ]; do
          kill -0 \(parentPid) 2>/dev/null || break
          sleep 0.25
          i=$((i + 1))
        done
        if kill -0 \(parentPid) 2>/dev/null; then
          write_failed_state "Timed out waiting for Orbit (PID \(parentPid)) to exit before macOS update."
          hdiutil detach \(sqMount) -quiet 2>/dev/null || hdiutil detach \(sqMount) -force -quiet 2>/dev/null || true
          rm -rf \(sqStaging)
          exit 1
        fi
        validate_bundle() {
          BUNDLE="$1"
          EXPECTED_VER="${2:-}"
          if [ -n "$EXPECTED_VER" ]; then
            LAST_VALIDATE_ERROR=""
          fi
          PLIST="$BUNDLE/Contents/Info.plist"
          if [ ! -d "$BUNDLE/Contents" ] || [ ! -f "$PLIST" ]; then
            return 1
          fi
          BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST" 2>/dev/null || true)"
          if [ "$BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]; then
            if [ -n "$EXPECTED_VER" ]; then
              LAST_VALIDATE_ERROR="macOS bundle identifier mismatch (expected $EXPECTED_BUNDLE_ID, got ${BUNDLE_ID:-none})."
            fi
            return 1
          fi
          if [ -n "$EXPECTED_VER" ]; then
            BUNDLE_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST" 2>/dev/null || true)"
            BUNDLE_VER="${BUNDLE_VER#v}"
            BUNDLE_VER="${BUNDLE_VER#V}"
            if [ "$BUNDLE_VER" != "$EXPECTED_VER" ]; then
              LAST_VALIDATE_ERROR="macOS bundle version mismatch (expected $EXPECTED_VER, got ${BUNDLE_VER:-none})."
              return 1
            fi
            BUNDLE_MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST" 2>/dev/null || true)"
            HOST_OS="$(sw_vers -productVersion 2>/dev/null || true)"
            if [ -n "$BUNDLE_MIN_OS" ] && [ -n "$HOST_OS" ]; then
              if ! version_ge "$HOST_OS" "$BUNDLE_MIN_OS"; then
                LAST_VALIDATE_ERROR="Orbit v$EXPECTED_VER requires macOS $BUNDLE_MIN_OS or later (this Mac is running macOS $HOST_OS)."
                return 1
              fi
            fi
          fi
          EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST" 2>/dev/null || true)"
          case "$EXEC_NAME" in
            ""|*/*|..|.) return 1 ;;
          esac
          BIN="$BUNDLE/Contents/MacOS/$EXEC_NAME"
          if [ ! -f "$BIN" ] || [ ! -x "$BIN" ]; then
            return 1
          fi
          if [ "$REQUIRE_CODESIGN" = "1" ]; then
            if ! codesign --verify --deep --strict "$BUNDLE" >/dev/null 2>&1; then
              if [ -n "$EXPECTED_VER" ]; then
                LAST_VALIDATE_ERROR="Code signature verification failed for Orbit bundle."
              fi
              return 1
            fi
            if [ -n "$EXPECTED_VER" ] && [ -n "$EXPECTED_TEAM_ID" ]; then
              BUNDLE_TEAM="$(codesign -dv "$BUNDLE" 2>&1 | sed -n 's/^TeamIdentifier=//p' | head -n 1 | tr -d '\\r')"
              if [ "$BUNDLE_TEAM" != "$EXPECTED_TEAM_ID" ]; then
                LAST_VALIDATE_ERROR="macOS bundle Apple Team ID mismatch (expected $EXPECTED_TEAM_ID, got ${BUNDLE_TEAM:-none})."
                return 1
              fi
            fi
          elif codesign -dv "$BUNDLE" >/dev/null 2>&1; then
            if ! codesign --verify --deep --strict "$BUNDLE" >/dev/null 2>&1; then
              if [ -n "$EXPECTED_VER" ]; then
                LAST_VALIDATE_ERROR="Code signature verification failed for Orbit bundle."
              fi
              return 1
            fi
          fi
          return 0
        }
        recover_existing_backup() {
          TARGET="$1"
          if validate_bundle "$TARGET" ""; then
            return 0
          fi
          FOUND_VALID_BACKUP=0
          for CAND in "$TARGET.prev" "$TARGET.prev."* ; do
            [ -e "$CAND" ] || continue
            if validate_bundle "$CAND" ""; then
              FOUND_VALID_BACKUP=1
              if [ -e "$TARGET" ]; then
                if ! rm -rf "$TARGET" 2>/dev/null; then
                  return 1
                fi
              fi
              if mv "$CAND" "$TARGET" 2>/dev/null && validate_bundle "$TARGET" ""; then
                return 0
              fi
              return 1
            fi
          done
          if [ "$FOUND_VALID_BACKUP" = "1" ]; then
            return 1
          fi
          return 0
        }
        install_app_atomically() {
          TARGET="$1"
          NEW="$TARGET.new.$$"
          PREV="$TARGET.prev.$$"
          ACTIVE_PREV=""
          if ! recover_existing_backup "$TARGET"; then
            LAST_INSTALL_ERROR="macOS update aborted: failed to recover existing backup at $TARGET."
            return 1
          fi
          rm -rf "$NEW"
          if ! ditto \(sqSrcApp) "$NEW" 2>/dev/null; then
            rm -rf "$NEW"
            return 1
          fi
          if ! validate_bundle "$NEW" "$TARGET_VER"; then
            rm -rf "$NEW"
            return 1
          fi
          if [ -e "$TARGET" ]; then
            if ! mv "$TARGET" "$PREV" 2>/dev/null; then
              rm -rf "$NEW"
              return 1
            fi
          fi
          if ! mv "$NEW" "$TARGET" 2>/dev/null || ! validate_bundle "$TARGET" "$TARGET_VER"; then
            if [ -e "$TARGET" ]; then
              rm -rf "$TARGET" 2>/dev/null || true
            fi
            if [ -e "$PREV" ]; then
              if ! mv "$PREV" "$TARGET" 2>/dev/null; then
                LAST_INSTALL_ERROR="macOS update promotion failed and rollback could not restore previous bundle."
              fi
            fi
            rm -rf "$NEW"
            return 1
          fi
          if [ -e "$PREV" ]; then
            ACTIVE_PREV="$PREV"
          fi
          return 0
        }
        DEST="$TARGET_APP"
        INSTALL_OK=0
        LAST_INSTALL_ERROR=""
        if install_app_atomically "$DEST"; then
          INSTALL_OK=1
        else
          mkdir -p "$HOME/Applications"
          FALLBACK_DEST="$HOME/Applications/$FALLBACK_APP_NAME"
          if [ "$FALLBACK_DEST" != "$DEST" ] && install_app_atomically "$FALLBACK_DEST"; then
            DEST="$FALLBACK_DEST"
            INSTALL_OK=1
          fi
        fi
        if [ "$INSTALL_OK" != 1 ]; then
          if [ -n "$LAST_VALIDATE_ERROR" ]; then
            write_failed_state "$LAST_VALIDATE_ERROR"
          elif [ -n "$LAST_INSTALL_ERROR" ]; then
            write_failed_state "$LAST_INSTALL_ERROR"
          else
            write_failed_state "macOS update to v$TARGET_VER failed in both primary and fallback destinations."
          fi
          hdiutil detach \(sqMount) -quiet 2>/dev/null || hdiutil detach \(sqMount) -force -quiet 2>/dev/null || true
          rm -rf \(sqStaging)
          if validate_bundle "$TARGET_APP" ""; then
            open "$TARGET_APP" 2>/dev/null || true
          fi
          exit 1
        fi
        xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
        if ! validate_bundle "$DEST" "$TARGET_VER"; then
          if [ -n "$ACTIVE_PREV" ] && [ -e "$ACTIVE_PREV" ]; then
            if rm -rf "$DEST" 2>/dev/null && mv "$ACTIVE_PREV" "$DEST" 2>/dev/null && validate_bundle "$DEST" ""; then
              write_failed_state "macOS bundle failed post-promotion validation; restored previous version."
              hdiutil detach \(sqMount) -quiet 2>/dev/null || hdiutil detach \(sqMount) -force -quiet 2>/dev/null || true
              rm -rf \(sqStaging)
              open "$DEST" 2>/dev/null || true
              exit 1
            fi
          fi
          write_failed_state "macOS bundle failed post-promotion validation and rollback failed."
          hdiutil detach \(sqMount) -quiet 2>/dev/null || hdiutil detach \(sqMount) -force -quiet 2>/dev/null || true
          rm -rf \(sqStaging)
          exit 1
        fi
        hdiutil detach \(sqMount) -quiet 2>/dev/null || hdiutil detach \(sqMount) -force -quiet 2>/dev/null || true
        rm -rf \(sqStaging)
        if ! open "$DEST"; then
          if [ -n "$ACTIVE_PREV" ] && [ -e "$ACTIVE_PREV" ]; then
            if rm -rf "$DEST" 2>/dev/null && mv "$ACTIVE_PREV" "$DEST" 2>/dev/null && validate_bundle "$DEST" ""; then
              write_failed_state "Failed to relaunch updated Orbit v$TARGET_VER; restored previous version."
              open "$DEST" 2>/dev/null || true
              exit 1
            else
              write_failed_state "Failed to relaunch updated Orbit v$TARGET_VER and rollback move failed."
              exit 1
            fi
          fi
          write_failed_state "Failed to relaunch updated Orbit v$TARGET_VER."
          exit 1
        fi
        # Sync bundled `orbit` CLI to ~/.local/bin/orbit strictly after validation & relaunch succeed
        # (never overwriting a dev LaunchAgent or downgrading a newer CLI binary).
        ORBIT_HOME_DIR="${ORBIT_HOME:-$HOME/.orbit}"
        if [ -f "$DEST/Contents/MacOS/orbit" ] && [ -x "$DEST/Contents/MacOS/orbit" ] && [ -d "$ORBIT_HOME_DIR" ]; then
          PLIST="$HOME/Library/LaunchAgents/dev.orbit.daemon.plist"
          if [ ! -f "$PLIST" ] || ! grep -q '/target/debug/' "$PLIST" 2>/dev/null; then
            SHOULD_SYNC_CLI=1
            if [ -x "$HOME/.local/bin/orbit" ]; then
              EXISTING_CLI_VER="$("$HOME/.local/bin/orbit" --version 2>/dev/null | sed -n 's/.* \\([0-9][0-9]*\\.[0-9][0-9]*\\.[0-9][0-9]*\\).*/\\1/p' | head -n 1)"
              TARGET_CORE="${TARGET_VER%%-*}"
              if [ -n "$EXISTING_CLI_VER" ] && version_ge "$EXISTING_CLI_VER" "$TARGET_CORE" && [ "$EXISTING_CLI_VER" != "$TARGET_CORE" ]; then
                SHOULD_SYNC_CLI=0
              fi
            fi
            if [ "$SHOULD_SYNC_CLI" = "1" ]; then
              mkdir -p "$HOME/.local/bin"
              TMP_ORBIT="$HOME/.local/bin/orbit.new.$$"
              if cp -f "$DEST/Contents/MacOS/orbit" "$TMP_ORBIT" && chmod 755 "$TMP_ORBIT" && mv -f "$TMP_ORBIT" "$HOME/.local/bin/orbit"; then
                "$HOME/.local/bin/orbit" daemon up >/dev/null 2>&1 || true
              else
                rm -f "$TMP_ORBIT"
              fi
            fi
          fi
        fi
        if [ -n "$ACTIVE_PREV" ] && [ -e "$ACTIVE_PREV" ]; then
          rm -rf "$ACTIVE_PREV" 2>/dev/null || true
        fi
        """
    }

    public static func spawnDetachedShell(script: String) throws -> UInt32 {
        var fileActions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw makeError("Failed to initialize updater process file actions")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attrs: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&attrs) == 0 else {
            throw makeError("Failed to initialize updater process attributes")
        }
        defer { posix_spawnattr_destroy(&attrs) }
        _ = posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        _ = posix_spawnattr_setpgroup(&attrs, 0)

        let argvStrings = ["/bin/sh", "-c", script]
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv { free(ptr) }
        }

        var cEnvp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { key, value in
            strdup("\(key)=\(value)")
        }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp { free(ptr) }
        }

        var childPid: pid_t = 0
        let rc = posix_spawn(&childPid, "/bin/sh", &fileActions, &attrs, &cArgv, &cEnvp)
        guard rc == 0 else {
            throw makeError("Failed to launch detached macOS updater: \(String(cString: strerror(rc)))")
        }
        return UInt32(childPid)
    }

    // MARK: - End-to-End Download, Verify, Mount & Hand-off

    /// Downloads the release DMG + `SHA256SUMS.txt` from GitHub Releases, verifies SHA-256,
    /// mounts read-only, validates bundle identity/version/minOS/codesign/Team ID, and spawns
    /// the detached atomic-swap coordinator. On success the caller MUST terminate the running app.
    public static func downloadVerifyAndStageMacOSUpdate(
        repo: String,
        targetVersionOrTag: String,
        currentVersion: String,
        bundle: Bundle = .main,
        onStage: @escaping @Sendable (OrbitMacAppUpdateStage) -> Void
    ) async throws {
        let tagName = try validateUpgradeTargetTag(targetVersionOrTag, currentVersion: currentVersion)
        let targetVersion = String(tagName.dropFirst())
        let (assetName, expectedBundleId) = resolveAssetAndExpectedBundleId(
            bundleIdentifier: bundle.bundleIdentifier
        )
        let (assetURL, sumsURL) = try fixedReleaseDownloadURLs(
            repo: repo,
            tagName: tagName,
            assetName: assetName
        )
        let userAgent = currentVersion.isEmpty ? "Orbit-macOS" : "Orbit-macOS/\(currentVersion)"

        let stagingDir = try createPrivateStagingDirectory()
        var handedOffToDetachedCoordinator = false
        var mountedDir: URL? = nil
        defer {
            if !handedOffToDetachedCoordinator {
                if let mountedDir {
                    detachDmgQuietly(mountDir: mountedDir)
                }
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        // 1. Fetch & parse SHA256SUMS.txt manifest first (refuse unverified downloads).
        onStage(.downloading(progress: 0.03, detail: "Fetching SHA-256 checksum manifest for \(tagName)…"))
        let sumsText = try await fetchAllowedText(url: sumsURL, userAgent: userAgent)
        guard let expectedSha256 = parseExpectedSha256(from: sumsText, assetName: assetName) else {
            throw makeError("SHA-256 checksum manifest does not contain a valid entry for \(assetName)")
        }

        // 2. Stream DMG into private 0700 staging dir with live progress & redirect allowlist.
        let dmgPath = stagingDir.appendingPathComponent("installer.dmg", isDirectory: false)
        try await downloadReleaseAsset(
            url: assetURL,
            tagName: tagName,
            destinationURL: dmgPath,
            userAgent: userAgent,
            onStage: onStage
        )

        try Task.checkCancellation()

        // 3. Verify SHA-256 digest before mounting.
        onStage(.verifying(detail: "Verifying SHA-256 checksum for \(tagName)…"))
        let actualSha256 = try await Task.detached(priority: .userInitiated) {
            try computeFileSha256Hex(at: dmgPath)
        }.value
        guard actualSha256 == expectedSha256 else {
            try? FileManager.default.removeItem(at: dmgPath)
            throw makeError(
                "Installer SHA-256 integrity verification failed for \(assetName) (expected \(expectedSha256.prefix(12))…, got \(actualSha256.prefix(12))…)"
            )
        }

        try Task.checkCancellation()

        // 4. Mount read-only and validate candidate Orbit.app BEFORE quitting the running app.
        onStage(.verifying(detail: "Mounting and verifying macOS package…"))
        let mountDir = try createPrivateSubdir(parent: stagingDir, name: "mount")
        try await attachDmgReadOnly(dmgPath: dmgPath, mountDir: mountDir)
        mountedDir = mountDir

        guard let sourceApp = findAppBundle(in: mountDir) else {
            throw makeError("Orbit.app was not found inside the downloaded package")
        }

        let targetApp = resolveTargetAppBundleURL(bundleURL: bundle.bundleURL)
        #if DEBUG
        let requireCodesign = false
        #else
        let requireCodesign = true
        #endif

        let runningBundleURL = bundle.bundleURL
        let expectedTeamId: String? = await Task.detached(priority: .userInitiated) {
            if runningBundleURL.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
               let runningTeam = readBundleTeamIdentifier(bundle: runningBundleURL) {
                return runningTeam
            }
            return readBundleTeamIdentifier(bundle: targetApp)
        }.value

        try await Task.detached(priority: .userInitiated) {
            try preValidateCandidateBundle(
                sourceApp: sourceApp,
                expectedBundleId: expectedBundleId,
                expectedVersion: targetVersion,
                requireCodesign: requireCodesign,
                expectedTeamId: expectedTeamId
            )
        }.value

        try Task.checkCancellation()

        // 5. Persist installing transaction state & launch detached atomic-swap coordinator.
        onStage(.installing(detail: "Installing to \(targetApp.path) and restarting Orbit…"))
        let stateFile = defaultStateFileURL(bundleIdentifier: bundle.bundleIdentifier)
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
        try? saveTransactionState(
            OrbitMacUpdateTransactionState(
                state: "installing",
                fromVersion: currentVersion,
                targetVersion: targetVersion,
                packageKind: "dmg",
                message: "Installing Orbit v\(targetVersion)…",
                updatedAtMs: nowMs,
                stagingDir: stagingDir.path,
                coordinatorPid: nil
            ),
            to: stateFile
        )

        let script = buildMacOSDmgUpdaterScript(
            parentPid: UInt32(ProcessInfo.processInfo.processIdentifier),
            targetApp: targetApp,
            sourceApp: sourceApp,
            mountDir: mountDir,
            stagingDir: stagingDir,
            fromVersion: currentVersion,
            targetVersion: targetVersion,
            expectedBundleIdentifier: expectedBundleId,
            stateFile: stateFile,
            requireCodesign: requireCodesign,
            expectedTeamId: expectedTeamId
        )

        do {
            let childPid = try spawnDetachedShell(script: script)
            handedOffToDetachedCoordinator = true
            try? saveTransactionState(
                OrbitMacUpdateTransactionState(
                    state: "installing",
                    fromVersion: currentVersion,
                    targetVersion: targetVersion,
                    packageKind: "dmg",
                    message: "Installing Orbit v\(targetVersion)…",
                    updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1000),
                    stagingDir: stagingDir.path,
                    coordinatorPid: childPid
                ),
                to: stateFile
            )
        } catch {
            try? saveTransactionState(
                OrbitMacUpdateTransactionState(
                    state: "failed",
                    fromVersion: currentVersion,
                    targetVersion: targetVersion,
                    packageKind: "dmg",
                    message: error.localizedDescription,
                    updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1000),
                    stagingDir: nil,
                    coordinatorPid: nil
                ),
                to: stateFile
            )
            throw error
        }
    }

    // MARK: - Private Network & Bundle Helpers

    private final class AllowedRedirectTextDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var redirectCount = 0
        private var blockedError: String?

        var capturedError: String? {
            lock.lock()
            defer { lock.unlock() }
            return blockedError
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            redirectCount += 1
            let count = redirectCount
            lock.unlock()
            if count > maxRedirects {
                lock.lock()
                blockedError = "Too many redirects while fetching release manifest"
                lock.unlock()
                completionHandler(nil)
                task.cancel()
                return
            }
            guard OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(request.url) else {
                lock.lock()
                blockedError = "Blocked redirect to untrusted host: \(request.url?.absoluteString ?? "unknown")"
                lock.unlock()
                completionHandler(nil)
                task.cancel()
                return
            }
            completionHandler(request)
        }
    }

    private static func fetchAllowedText(url: URL, userAgent: String) async throws -> String {
        let delegate = AllowedRedirectTextDelegate()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            if let blocked = delegate.capturedError {
                throw makeError(blocked)
            }
            guard let http = response as? HTTPURLResponse else {
                throw makeError("Unexpected response while fetching \(url.lastPathComponent)")
            }
            guard (200...299).contains(http.statusCode) else {
                throw makeError(
                    "Failed to fetch SHA-256 checksum manifest (HTTP \(http.statusCode)); refusing unverified update"
                )
            }
            guard let text = String(data: data, encoding: .utf8) else {
                throw makeError("SHA-256 checksum manifest is not valid UTF-8")
            }
            return text
        } catch {
            if let blocked = delegate.capturedError {
                throw makeError(blocked)
            }
            throw error
        }
    }

    private final class ReleaseAssetDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let tagName: String
        private let destinationURL: URL
        private let onStage: @Sendable (OrbitMacAppUpdateStage) -> Void
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var pendingResult: Result<Void, Error>?
        private var didResume = false
        private var didMoveFile = false
        private var redirectCount = 0
        private var lastEmitBytes: Int64 = 0
        private var capturedError: Error?

        init(
            tagName: String,
            destinationURL: URL,
            onStage: @escaping @Sendable (OrbitMacAppUpdateStage) -> Void
        ) {
            self.tagName = tagName
            self.destinationURL = destinationURL
            self.onStage = onStage
        }

        func attach(continuation: CheckedContinuation<Void, Error>) {
            lock.lock()
            if !didResume, let pending = pendingResult {
                didResume = true
                pendingResult = nil
                lock.unlock()
                continuation.resume(with: pending)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            guard !didResume else {
                lock.unlock()
                return
            }
            guard let cont = continuation else {
                if pendingResult == nil {
                    pendingResult = result
                }
                lock.unlock()
                return
            }
            didResume = true
            continuation = nil
            pendingResult = nil
            lock.unlock()
            cont.resume(with: result)
        }

        private func recordErrorIfNeeded(_ error: Error) {
            lock.lock()
            if capturedError == nil {
                capturedError = error
            }
            lock.unlock()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            redirectCount += 1
            let count = redirectCount
            lock.unlock()
            if count > maxRedirects {
                recordErrorIfNeeded(OrbitMacSelfUpdateInstaller.makeError("Too many redirects while downloading GitHub release"))
                completionHandler(nil)
                task.cancel()
                return
            }
            guard OrbitMacSelfUpdateInstaller.isAllowedGitHubReleaseDownloadURL(request.url) else {
                recordErrorIfNeeded(
                    OrbitMacSelfUpdateInstaller.makeError(
                        "Blocked redirect to untrusted host: \(request.url?.absoluteString ?? "unknown")"
                    )
                )
                completionHandler(nil)
                task.cancel()
                return
            }
            completionHandler(request)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesWritten > OrbitMacSelfUpdateInstaller.maxDmgDownloadBytes
                || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > OrbitMacSelfUpdateInstaller.maxDmgDownloadBytes) {
                recordErrorIfNeeded(OrbitMacSelfUpdateInstaller.makeError("Installer exceeds maximum 1 GiB safety limit"))
                downloadTask.cancel()
                return
            }

            lock.lock()
            let shouldEmit = (totalBytesWritten - lastEmitBytes >= 128 * 1024)
                || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite)
            if shouldEmit {
                lastEmitBytes = totalBytesWritten
            }
            lock.unlock()
            guard shouldEmit else { return }

            let mbDone = Double(totalBytesWritten) / (1024.0 * 1024.0)
            if totalBytesExpectedToWrite > 0 {
                let ratio = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0.0), 1.0)
                let mbTotal = Double(totalBytesExpectedToWrite) / (1024.0 * 1024.0)
                let detail = String(format: "Downloading %@ (%.1f / %.1f MB)…", tagName, mbDone, mbTotal)
                onStage(.downloading(progress: 0.05 + ratio * 0.80, detail: detail))
            } else {
                let detail = String(format: "Downloading %@ (%.1f MB)…", tagName, mbDone)
                onStage(.downloading(progress: 0.50, detail: detail))
            }
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                recordErrorIfNeeded(
                    OrbitMacSelfUpdateInstaller.makeError("Failed to download installer (HTTP \(http.statusCode))")
                )
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }
                try fm.moveItem(at: location, to: destinationURL)
                lock.lock()
                didMoveFile = true
                lock.unlock()
            } catch {
                recordErrorIfNeeded(
                    OrbitMacSelfUpdateInstaller.makeError("Failed to save downloaded installer: \(error.localizedDescription)")
                )
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let storedErr = capturedError
            let moved = didMoveFile
            lock.unlock()

            if let storedErr {
                try? FileManager.default.removeItem(at: destinationURL)
                finish(.failure(storedErr))
                return
            }
            if let error {
                try? FileManager.default.removeItem(at: destinationURL)
                finish(.failure(error))
                return
            }
            if !moved {
                finish(.failure(OrbitMacSelfUpdateInstaller.makeError("Download finished without writing installer file")))
                return
            }
            finish(.success(()))
        }
    }

    private static func downloadReleaseAsset(
        url: URL,
        tagName: String,
        destinationURL: URL,
        userAgent: String,
        onStage: @escaping @Sendable (OrbitMacAppUpdateStage) -> Void
    ) async throws {
        let delegate = ReleaseAssetDownloadDelegate(
            tagName: tagName,
            destinationURL: destinationURL,
            onStage: onStage
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let task = session.downloadTask(with: request)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                delegate.attach(continuation: cont)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func attachDmgReadOnly(dmgPath: URL, mountDir: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let result = runCommand(
                "/usr/bin/hdiutil",
                arguments: [
                    "attach",
                    "-nobrowse",
                    "-readonly",
                    "-mountpoint",
                    mountDir.path,
                    dmgPath.path,
                ]
            )
            guard result.exitCode == 0 else {
                let errText = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw makeError("Failed to mount DMG: \(errText.isEmpty ? "exit \(result.exitCode)" : errText)")
            }
        }.value
    }

    private static func detachDmgQuietly(mountDir: URL) {
        let first = runCommand("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-quiet"])
        if first.exitCode != 0 {
            _ = runCommand("/usr/bin/hdiutil", arguments: ["detach", mountDir.path, "-force", "-quiet"])
        }
    }

    private static func findAppBundle(in mountDir: URL) -> URL? {
        let direct = mountDir.appendingPathComponent("Orbit.app", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: direct.path, isDirectory: &isDir), isDir.boolValue {
            return direct
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: mountDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for entry in entries {
            if entry.pathExtension.lowercased() == "app",
               (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                return entry
            }
        }
        return nil
    }

    private static func preValidateCandidateBundle(
        sourceApp: URL,
        expectedBundleId: String,
        expectedVersion: String,
        requireCodesign: Bool,
        expectedTeamId: String?
    ) throws {
        let plistURL = sourceApp
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard let plistData = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            throw makeError("Downloaded Orbit.app is missing a valid Info.plist")
        }

        let bundleId = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleIdMatches = bundleId == expectedBundleId
            || (expectedBundleId == "dev.orbit.desktop.beta" && bundleId == "dev.orbit.desktop")
        guard bundleIdMatches else {
            throw makeError(
                "macOS update rejected: bundle identifier mismatch (expected \(expectedBundleId), got \(bundleId.isEmpty ? "none" : bundleId))"
            )
        }

        let bundleVersion = ((plist["CFBundleShortVersionString"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard bundleVersion == expectedVersion else {
            throw makeError(
                "macOS update rejected: bundle version mismatch (expected \(expectedVersion), got \(bundleVersion.isEmpty ? "none" : bundleVersion))"
            )
        }

        let minOS = plist["LSMinimumSystemVersion"] as? String
        if let hostOS = readHostMacOSVersion() {
            try checkMacOSBundleOSCompatibility(hostOSVersion: hostOS, bundleMinOSVersion: minOS)
        }

        let execName = (plist["CFBundleExecutable"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !execName.isEmpty, !execName.contains("/"), execName != ".", execName != ".." else {
            throw makeError("Downloaded Orbit.app declares an invalid CFBundleExecutable")
        }
        let execPath = sourceApp
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(execName, isDirectory: false)
        guard FileManager.default.isExecutableFile(atPath: execPath.path) else {
            throw makeError("Downloaded Orbit.app executable is missing or not executable")
        }

        if requireCodesign {
            let verify = runCommand("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", sourceApp.path])
            guard verify.exitCode == 0 else {
                throw makeError("Code signature verification failed for downloaded Orbit.app")
            }
            if let expectedTeamId, !expectedTeamId.isEmpty {
                let candidateTeamId = readBundleTeamIdentifier(bundle: sourceApp)
                try verifyTeamIdentifier(expectedTeamId: expectedTeamId, candidateTeamId: candidateTeamId)
            }
        } else {
            let inspect = runCommand("/usr/bin/codesign", arguments: ["-dv", sourceApp.path])
            if inspect.exitCode == 0 {
                let verify = runCommand("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", sourceApp.path])
                guard verify.exitCode == 0 else {
                    throw makeError("Code signature verification failed for downloaded Orbit.app")
                }
            }
        }
    }

    private static func readHostMacOSVersion() -> String? {
        let out = runCommand("/usr/bin/sw_vers", arguments: ["-productVersion"])
        guard out.exitCode == 0 else { return nil }
        let trimmed = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func readBundleTeamIdentifier(bundle: URL) -> String? {
        let out = runCommand("/usr/bin/codesign", arguments: ["-dv", bundle.path])
        guard out.exitCode == 0 else { return nil }
        return extractTeamIdentifier(fromCodesignOutput: "\(out.stdout)\n\(out.stderr)")
    }

    private static func runCommand(_ executablePath: String, arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }
        let group = DispatchGroup()
        let outBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            outBox.withLock { $0 = data }
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            errBox.withLock { $0 = data }
            group.leave()
        }
        group.wait()
        proc.waitUntilExit()
        let stdoutData = outBox.withLock { $0 }
        let stderrData = errBox.withLock { $0 }
        return (
            proc.terminationStatus,
            String(data: stdoutData, encoding: .utf8) ?? "",
            String(data: stderrData, encoding: .utf8) ?? ""
        )
    }

    private static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        let fallback = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        return String(fallback.prefix(byteCount * 2))
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(
            domain: "OrbitMacSelfUpdate",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
