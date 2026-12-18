import Foundation

// MARK: - Structured FFI Error Classification (Backward-Compatible Single-Variant ABI)

/// Structured classification of non-breaking error prefixes emitted by `crates/orbit-ffi-uniffi`
/// on `FfiOrbitError.Core(detail:)`, keeping Swift and Kotlin ABI 100% backward-compatible.
public enum OrbitCoreErrorKind: Equatable, Hashable, Sendable {
    /// Another Orbit process already holds the exclusive SQLite lock (`DATABASE_LOCKED:`).
    case databaseLocked(detail: String)
    /// Attempted unkeyed open on a database protected by a one-way master key (`MASTER_KEY_REQUIRED:`).
    case masterKeyRequired(detail: String)
    /// Online backup seeding from legacy `desktop-client.sqlite` failed (`SEED_FAILED:`).
    case seedFailed(detail: String)
    /// Two tasks attempted concurrent `next_chunk` reads on one `FfiTerminalByteStream` (`CONCURRENT_READER:`).
    case concurrentReader(detail: String)
    /// Desktop-only API invoked on mobile or unsupported OS (`UNSUPPORTED_PLATFORM:`).
    case unsupportedPlatform(detail: String)
    /// Generic core error without a structured prefix.
    case other(detail: String)

    public static func parse(rawDetail: String) -> OrbitCoreErrorKind {
        let trimmed = rawDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rest = stripPrefix(trimmed, "DATABASE_LOCKED:") {
            return .databaseLocked(detail: rest)
        }
        if let rest = stripPrefix(trimmed, "MASTER_KEY_REQUIRED:") {
            return .masterKeyRequired(detail: rest)
        }
        if let rest = stripPrefix(trimmed, "SEED_FAILED:") {
            return .seedFailed(detail: rest)
        }
        if let rest = stripPrefix(trimmed, "CONCURRENT_READER:") {
            return .concurrentReader(detail: rest)
        }
        if let rest = stripPrefix(trimmed, "UNSUPPORTED_PLATFORM:") {
            return .unsupportedPlatform(detail: rest)
        }
        return .other(detail: trimmed)
    }

    public var userReadableDetail: String {
        switch self {
        case let .databaseLocked(detail),
             let .masterKeyRequired(detail),
             let .seedFailed(detail),
             let .concurrentReader(detail),
             let .unsupportedPlatform(detail),
             let .other(detail):
            return detail
        }
    }

    private static func stripPrefix(_ text: String, _ prefix: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        return text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
