import AppKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

// MARK: - Inline Slash Directive Alias & Helpers

public typealias OrbitSlashDirectiveKind = OrbitComposerInlineDirective

public extension OrbitSlashDirectiveKind {
    var ffiDirective: FfiSlashDirective? {
        switch self {
        case .btw: return nil
        case .goal: return .goal
        case .plan: return .plan
        case .review: return .review
        case .compact: return .compact
        case .orbit: return .orbit
        case .orbitHandoff: return .orbitHandoff
        case .orbitCommittee: return .orbitCommittee
        case .orbitAdvisor: return .orbitAdvisor
        }
    }

    var displayLabel: String {
        "/\(rawValue)"
    }

    var sfSymbolName: String {
        OrbitSlashCommandLogic.sfSymbolName(id: rawValue)
    }

    var allowsEmptySubmission: Bool {
        switch self {
        case .review, .compact, .btw, .goal:
            return true
        case .plan, .orbit, .orbitHandoff, .orbitCommittee, .orbitAdvisor:
            return false
        }
    }

    static func parse(_ raw: String?) -> OrbitSlashDirectiveKind? {
        guard let raw else { return nil }
        let normalized = OrbitSlashCommandLogic.normalizeDirectiveLabel(raw).lowercased()
        guard !normalized.isEmpty else { return nil }
        return OrbitSlashDirectiveKind(rawValue: normalized)
    }
}

// MARK: - Rich Composer Attachment Model (Files, Images, Large Pastes, Diff Quotes, Media, Skills, Symbols, DOM)

public struct OrbitMacRichAttachment: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case file
        case image(thumbnailData: Data?)
        case largePaste(content: String, lineCount: Int, charCount: Int)
        case diffQuote(path: String, lineRange: String, snippet: String)
        case pdfCitation(path: String, page: Int)
        case mediaTimestamp(path: String, timestamp: String)
        case skill(name: String)
        case domElement(selector: String, summary: String)
        case symbolMention(token: String, path: String, line: Int)
    }

    public let id: String
    public var kind: Kind
    public var displayName: String
    public var referencePath: String?
    public var subtitle: String?
    public var sizeBytes: UInt64?
    public var wasStagedToHost: Bool
    public var isUploading: Bool
    public var errorMessage: String?

    public init(
        id: String = UUID().uuidString,
        kind: Kind,
        displayName: String,
        referencePath: String? = nil,
        subtitle: String? = nil,
        sizeBytes: UInt64? = nil,
        wasStagedToHost: Bool = false,
        isUploading: Bool = false,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.referencePath = referencePath
        self.subtitle = subtitle
        self.sizeBytes = sizeBytes
        self.wasStagedToHost = wasStagedToHost
        self.isUploading = isUploading
        self.errorMessage = errorMessage
    }

    public var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    public var thumbnailData: Data? {
        if case let .image(data) = kind { return data }
        return nil
    }

    public var sfSymbolName: String {
        switch kind {
        case .file:
            if let path = referencePath {
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if OrbitMacComposerParityLogic.pdfExtensions.contains(ext) { return "doc.richtext" }
                if OrbitMacComposerParityLogic.audioExtensions.contains(ext) { return "waveform" }
                if OrbitMacComposerParityLogic.videoExtensions.contains(ext) { return "film" }
            }
            return "doc.text"
        case .image:
            return "photo"
        case .largePaste:
            return "doc.on.clipboard"
        case .diffQuote:
            return "text.quote"
        case .pdfCitation:
            return "doc.richtext"
        case .mediaTimestamp:
            return "clock.badge.checkmark"
        case .skill:
            return "sparkles"
        case .domElement:
            return "scope"
        case .symbolMention:
            return "curlybraces"
        }
    }
}

// MARK: - Host Agent Profile Summary & Replace-Goal Request

public struct OrbitMacAgentProfileSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String { profileId }
    public let profileId: String
    public let name: String
    public let provider: String
    public let acpAgentId: String?
    public let model: String?
    public let effort: String?
    public let fastMode: Bool
    public let mode: String
    public let whenToUse: String

    enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case name
        case provider
        case acpAgentId = "acp_agent_id"
        case model
        case effort
        case fastMode = "fast_mode"
        case mode
        case whenToUse = "when_to_use"
    }

    public init(
        profileId: String,
        name: String,
        provider: String,
        acpAgentId: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool = false,
        mode: String = "accept_edits",
        whenToUse: String = ""
    ) {
        self.profileId = profileId
        self.name = name
        self.provider = provider
        self.acpAgentId = acpAgentId
        self.model = model
        self.effort = effort
        self.fastMode = fastMode
        self.mode = mode
        self.whenToUse = whenToUse
    }

    public var providerKind: FfiProviderKind? {
        OrbitStageFailoverLogic.parseProviderKind(from: provider)
    }
}

public struct OrbitMacReplaceGoalRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let currentGoal: FfiGoalRunRecord
    public let newObjective: String
    public let verifyCommand: String?
    public let maxIterations: UInt32
    public let maxDurationSecs: UInt64
    public let criteria: [String]

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        agentId: String,
        currentGoal: FfiGoalRunRecord,
        newObjective: String,
        verifyCommand: String? = nil,
        maxIterations: UInt32 = 25,
        maxDurationSecs: UInt64 = 3_600,
        criteria: [String] = []
    ) {
        self.id = id
        self.hostId = hostId
        self.agentId = agentId
        self.currentGoal = currentGoal
        self.newObjective = newObjective
        self.verifyCommand = verifyCommand
        self.maxIterations = maxIterations
        self.maxDurationSecs = maxDurationSecs
        self.criteria = criteria
    }
}

// MARK: - Pure Composer Parity Helpers (Testable, Zero Main-Actor Coupling)

public enum OrbitMacComposerParityLogic {
    public static let largePasteLineThreshold: Int = 60
    public static let largePasteCharThreshold: Int = 4_800
    public static let maxAttachmentUploadBytes: Int = 50 * 1024 * 1024

    public static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "tiff", "tif",
    ]
    public static let pdfExtensions: Set<String> = ["pdf"]
    public static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "ogg", "aac", "flac"]
    public static let videoExtensions: Set<String> = ["mp4", "mov", "webm", "m4v", "mkv"]

    public static func isImageURL(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if imageFileExtensions.contains(ext) {
            return true
        }
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext), utType.conforms(to: .image) {
            return true
        }
        return false
    }

    public static func lineCount(of content: String) -> Int {
        guard !content.isEmpty else { return 0 }
        var lines = 1
        var prevWasCR = false
        for scalar in content.unicodeScalars {
            if scalar == "\n" {
                if !prevWasCR {
                    lines += 1
                }
                prevWasCR = false
            } else if scalar == "\r" {
                lines += 1
                prevWasCR = true
            } else {
                prevWasCR = false
            }
        }
        return lines
    }

    public static func shouldCollapseLargePaste(_ content: String) -> Bool {
        content.count >= largePasteCharThreshold || lineCount(of: content) >= largePasteLineThreshold
    }

    public static func parseLineNumber(from lineRange: String) -> UInt32? {
        let digits = lineRange
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { !$0.isNumber })
            .prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let parsed = UInt32(digits), parsed > 0 else { return nil }
        return parsed
    }

    public static func slugifyPrefixedBranch(prefix: String, seed: String) -> String {
        let cleanPrefix = prefix
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let lowered = seed.lowercased()
        var slugChars: [Character] = []
        slugChars.reserveCapacity(40)
        var lastWasDash = false
        for ch in lowered {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                slugChars.append(ch)
                lastWasDash = false
            } else if !lastWasDash && !slugChars.isEmpty {
                slugChars.append("-")
                lastWasDash = true
            }
            if slugChars.count >= 36 { break }
        }
        let slug = String(slugChars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let tail = slug.isEmpty ? "task" : slug
        if cleanPrefix.isEmpty || cleanPrefix.lowercased() == "auto" {
            return "auto"
        }
        return "\(cleanPrefix)/\(tail)"
    }

    public static func parseSlashStandaloneCommand(_ trimmed: String) -> (command: String, arguments: String)? {
        guard trimmed.hasPrefix("/") else { return nil }
        let afterSlash = trimmed.dropFirst()
        guard let first = afterSlash.first, first.isLetter || first.isNumber else { return nil }
        if let wsIdx = afterSlash.firstIndex(where: { $0.isWhitespace }) {
            let cmd = String(afterSlash[..<wsIdx]).lowercased()
            let args = afterSlash[wsIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
            return (cmd, args)
        }
        return (String(afterSlash).lowercased(), "")
    }

    public static func compactParentDirectory(_ path: String) -> String {
        let clean = OrbitProjectMatcher.normalizeProjectPath(path)
        let tilde = OrbitProjectMatcher.formatTildeProjectPath(clean)
        guard let idx = tilde.lastIndex(of: "/"), idx > tilde.startIndex else {
            return tilde
        }
        return String(tilde[..<idx])
    }

    /// Generates a small PNG/JPEG preview thumbnail off the main thread using thread-safe ImageIO.
    nonisolated public static func makeImageThumbnailData(from imageData: Data, maxPixelSize: Int = 160) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let destProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.78,
        ]
        CGImageDestinationAddImage(destination, cgThumb, destProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }
}

// MARK: - Per-Store Isolated Observable Composer Parity Sub-Store

/// Holds all Batch 4A composer parity state (rich attachments, hero draft selectors, git repo cache,
/// goal/plan shelf caches, ACP/profile registries) keyed strictly per `OrbitMacAppStore` instance
/// via a weak-key `NSMapTable` (zero `unsafe`, automatic deallocation, isolated across unit tests).
@MainActor
@Observable
public final class OrbitMacComposerParityState {
    public var richAttachmentsByDraftKey: [String: [OrbitMacRichAttachment]] = [:]
    public var draftWorkspaceId: String? = nil
    public var draftProfileId: String? = nil
    public var draftUseWorktreeOverride: Bool? = nil
    public var draftWorktreeBranch: String = ""
    public var draftWorktreeRepoPath: String? = nil
    public var gitReposCache: [String: FfiGitReposInspection] = [:]
    public var pendingReplaceGoalRequest: OrbitMacReplaceGoalRequest? = nil
    public var managedSkillsByScopeKey: [String: [FfiManagedSkillRecord]] = [:]
    public var profilesByHost: [String: [OrbitMacAgentProfileSummary]] = [:]
    public var acpAgentsByHost: [String: [FfiAcpAgentAvailability]] = [:]
    public var inFlightSubmitKeys: Set<String> = []
    public var activeSlashDirective: OrbitSlashDirectiveKind? = nil
    public var planShelfCache = OrbitPlanShelfCache()
    public var goalShelfCache = OrbitGoalShelfCache()

    @ObservationIgnored
    var draftEpochByKey: [String: UInt64] = [:]
    @ObservationIgnored
    var inFlightGitInspectionKeys: Set<String> = []
    @ObservationIgnored
    var failedUploadSourceURLById: [String: URL] = [:]
    @ObservationIgnored
    var dirtyRichAttachmentDraftKeys: Set<String> = []

    public init() {}

    public func trimForMemoryPressure(keepingDraftKey activeDraft: String) {
        var trimmed: [String: [OrbitMacRichAttachment]] = [:]
        var nonActiveRetainedCount = 0
        for (key, list) in richAttachmentsByDraftKey {
            if key == activeDraft || list.contains(where: \.isUploading) {
                trimmed[key] = list
                continue
            }
            var approxPayloadBytes = 0
            let strippedList: [OrbitMacRichAttachment] = list.map { item in
                var copy = item
                switch copy.kind {
                case .image(let thumb) where thumb != nil:
                    copy.kind = .image(thumbnailData: nil)
                case let .largePaste(content, _, _):
                    approxPayloadBytes += content.utf8.count
                case let .diffQuote(_, _, snippet):
                    approxPayloadBytes += snippet.utf8.count
                default:
                    break
                }
                return copy
            }
            let isDirty = dirtyRichAttachmentDraftKeys.contains(key)
            if !isDirty && (approxPayloadBytes > 16 * 1024 || nonActiveRetainedCount >= 8) {
                continue
            }
            if !strippedList.isEmpty {
                trimmed[key] = strippedList
                nonActiveRetainedCount += 1
            }
        }
        richAttachmentsByDraftKey = trimmed
        gitReposCache.removeAll()
        if managedSkillsByScopeKey.count > 16 {
            managedSkillsByScopeKey.removeAll()
        }
    }

    public func resetAll() {
        richAttachmentsByDraftKey.removeAll()
        draftWorkspaceId = nil
        draftProfileId = nil
        draftUseWorktreeOverride = nil
        draftWorktreeBranch = ""
        draftWorktreeRepoPath = nil
        gitReposCache.removeAll()
        pendingReplaceGoalRequest = nil
        managedSkillsByScopeKey.removeAll()
        profilesByHost.removeAll()
        acpAgentsByHost.removeAll()
        inFlightSubmitKeys.removeAll()
        activeSlashDirective = nil
        planShelfCache = OrbitPlanShelfCache()
        goalShelfCache = OrbitGoalShelfCache()
        draftEpochByKey.removeAll()
        inFlightGitInspectionKeys.removeAll()
        failedUploadSourceURLById.removeAll()
        dirtyRichAttachmentDraftKeys.removeAll()
    }
}

@MainActor
private enum OrbitMacComposerParityRegistry {
    private static let table = NSMapTable<OrbitMacAppStore, OrbitMacComposerParityState>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory]
    )

    static func state(for store: OrbitMacAppStore) -> OrbitMacComposerParityState {
        if let existing = table.object(forKey: store) {
            return existing
        }
        let created = OrbitMacComposerParityState()
        table.setObject(created, forKey: store)
        return created
    }
}

private struct MentionSearchBatch: Sendable {
    let base: [FfiMentionCandidate]
    let symbols: [FfiMentionCandidate]
}

// MARK: - Private Wire Decoders (Workspace Symbols & Git Repo Inspection)

private struct DecodedWorkspaceSymbolEntry: Decodable {
    let name: String
    let kind: String
    let path: String
    let start_line: UInt32
    let end_line: UInt32
    let signature: String?
    let container: String?
    let language: String
}

private struct DecodedWorkspaceSymbolsView: Decodable {
    let symbols: [DecodedWorkspaceSymbolEntry]
}

private struct DecodedNestedGitRepo: Decodable {
    let path: String
    let relative_path: String
    let name: String
    let git_branch: String?
}

private struct DecodedGitReposInspectionView: Decodable {
    let path: String
    let is_git_repo: Bool
    let git_branch: String?
    let nested_git_repos: [DecodedNestedGitRepo]
}

private struct PersistedLargePasteEnvelope: Codable {
    let id: String
    let label: String
    let content: String
    let lineCount: Int
    let charCount: Int
}

private struct PersistedDiffQuoteEnvelope: Codable {
    let id: String
    let path: String
    let lineRange: String
    let snippet: String
}

private struct PersistedRichAttachmentEnvelope: Codable {
    let id: String
    let kind: String
    let displayName: String
    let referencePath: String?
    let subtitle: String?
    let sizeBytes: UInt64?
    let wasStagedToHost: Bool?
    let page: Int?
    let timestamp: String?
    let skillName: String?
    let selector: String?
    let summary: String?
    let token: String?
    let line: Int?

    init?(from item: OrbitMacRichAttachment) {
        if item.isUploading && (item.referencePath?.isEmpty ?? true) {
            return nil
        }
        self.id = item.id
        self.displayName = item.displayName
        self.subtitle = item.subtitle
        self.sizeBytes = item.sizeBytes
        self.wasStagedToHost = item.wasStagedToHost
        switch item.kind {
        case .file:
            self.kind = "file"
            self.referencePath = item.referencePath
            self.page = nil
            self.timestamp = nil
            self.skillName = nil
            self.selector = nil
            self.summary = nil
            self.token = nil
            self.line = nil
        case .image:
            self.kind = "image"
            self.referencePath = item.referencePath
            self.page = nil
            self.timestamp = nil
            self.skillName = nil
            self.selector = nil
            self.summary = nil
            self.token = nil
            self.line = nil
        case let .pdfCitation(path, page):
            self.kind = "pdf_citation"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = page
            self.timestamp = nil
            self.skillName = nil
            self.selector = nil
            self.summary = nil
            self.token = nil
            self.line = nil
        case let .mediaTimestamp(path, timestamp):
            self.kind = "media_timestamp"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = nil
            self.timestamp = timestamp
            self.skillName = nil
            self.selector = nil
            self.summary = nil
            self.token = nil
            self.line = nil
        case let .skill(name):
            self.kind = "skill"
            self.referencePath = item.referencePath
            self.page = nil
            self.timestamp = nil
            self.skillName = name
            self.selector = nil
            self.summary = nil
            self.token = nil
            self.line = nil
        case let .domElement(selector, summary):
            self.kind = "dom_element"
            self.referencePath = item.referencePath
            self.page = nil
            self.timestamp = nil
            self.skillName = nil
            self.selector = selector
            self.summary = summary
            self.token = nil
            self.line = nil
        case let .symbolMention(token, path, line):
            self.kind = "symbol_mention"
            self.referencePath = (item.referencePath?.isEmpty == false) ? item.referencePath : path
            self.page = nil
            self.timestamp = nil
            self.skillName = nil
            self.selector = nil
            self.summary = nil
            self.token = token
            self.line = line
        case .largePaste, .diffQuote:
            return nil
        }
    }

    func toRichAttachment() -> OrbitMacRichAttachment? {
        let resolvedKind: OrbitMacRichAttachment.Kind
        switch kind {
        case "image":
            resolvedKind = .image(thumbnailData: nil)
        case "pdf_citation":
            guard let path = referencePath, !path.isEmpty else { return nil }
            resolvedKind = .pdfCitation(path: path, page: max(1, page ?? 1))
        case "media_timestamp":
            guard let path = referencePath, !path.isEmpty else { return nil }
            resolvedKind = .mediaTimestamp(path: path, timestamp: timestamp ?? "0:00")
        case "skill":
            let name = (skillName?.isEmpty == false ? skillName : nil) ?? displayName
            guard !name.isEmpty else { return nil }
            resolvedKind = .skill(name: name)
        case "dom_element":
            resolvedKind = .domElement(selector: selector ?? displayName, summary: summary ?? subtitle ?? "")
        case "symbol_mention":
            resolvedKind = .symbolMention(
                token: token ?? displayName,
                path: referencePath ?? "",
                line: max(1, line ?? 1)
            )
        default:
            resolvedKind = .file
        }
        return OrbitMacRichAttachment(
            id: id,
            kind: resolvedKind,
            displayName: displayName,
            referencePath: referencePath,
            subtitle: subtitle,
            sizeBytes: sizeBytes,
            wasStagedToHost: wasStagedToHost ?? false,
            isUploading: false
        )
    }
}

// MARK: - OrbitMacAppStore + Composer Parity Extension

extension OrbitMacAppStore {
    /// Isolated per-store reactive state for Hero Launchpad, Rich Attachments, Shelves, Profiles & ACP.
    public var composerParity: OrbitMacComposerParityState {
        OrbitMacComposerParityRegistry.state(for: self)
    }

    /// Merged view of rich attachments for the active composer draft scope (automatically surfaces
    /// legacy `attachmentsByDraftKey` items staged by clipboard paste so both paths stay in sync).
    public var activeRichAttachments: [OrbitMacRichAttachment] {
        richAttachments(forDraftKey: composer.activeDraftKey)
    }

    public func richAttachments(forDraftKey key: String) -> [OrbitMacRichAttachment] {
        guard !key.isEmpty else { return [] }
        let rich: [OrbitMacRichAttachment] = {
            if let inMemory = composerParity.richAttachmentsByDraftKey[key] {
                return inMemory
            }
            if composer.activeDraftKey == key {
                return decodePersistedRichAttachmentsFromActiveComposerDraft()
            }
            return []
        }()
        let legacy = attachmentsByDraftKey[key] ?? []
        return Self.mergeRichAttachments(rich, withLegacy: legacy)
    }

    /// Synchronizes parity composer state immediately after `composer.switchScope(to:)` finishes:
    /// aligns `activeSlashDirective`, flushes any off-scope staged rich attachments into `composer`,
    /// or hydrates persisted rich attachments from SQLite JSON.
    func hydrateComposerScopeStateAfterSwitch(forDraftKey key: String) {
        guard !key.isEmpty, composer.activeDraftKey == key else { return }
        composerParity.activeSlashDirective = OrbitSlashDirectiveKind.parse(composer.slashDirectiveRaw)
        if composerParity.dirtyRichAttachmentDraftKeys.remove(key) != nil {
            syncRichAttachmentsToDraftStore(forDraftKey: key)
        } else {
            hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        }
    }

    /// Hydrates `composerParity.richAttachmentsByDraftKey[key]` from `composer.pastedAttachmentsJson`,
    /// `composer.diffQuotesJson`, and `composer.attachmentsJson` whenever the in-memory cache entry
    /// is absent for the active scope (e.g., after app restart, scope switch, or cache eviction).
    public func hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey key: String) {
        guard !key.isEmpty,
              composer.activeDraftKey == key,
              composerParity.richAttachmentsByDraftKey[key] == nil else {
            return
        }
        let decoded = decodePersistedRichAttachmentsFromActiveComposerDraft()
        guard !decoded.isEmpty else { return }
        composerParity.richAttachmentsByDraftKey[key] = decoded
        pruneRichAttachmentsCacheIfNeeded(keeping: key)
    }

    private func decodePersistedRichAttachmentsFromActiveComposerDraft() -> [OrbitMacRichAttachment] {
        var result: [OrbitMacRichAttachment] = []
        var seenIds = Set<String>()

        if let rawAttachments = composer.attachmentsJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawAttachments),
           let data = rawAttachments.data(using: .utf8) {
            if let envelopes = try? JSONDecoder().decode([PersistedRichAttachmentEnvelope].self, from: data) {
                for env in envelopes {
                    if let item = env.toRichAttachment(), seenIds.insert(item.id).inserted {
                        result.append(item)
                    }
                }
            } else if let legacyPaths = try? JSONDecoder().decode([String].self, from: data) {
                for rawPath in legacyPaths {
                    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    let id = "persisted::\(trimmed)"
                    guard seenIds.insert(id).inserted else { continue }
                    let isImg = OrbitMacComposerParityLogic.isImageURL(URL(fileURLWithPath: trimmed))
                    result.append(
                        OrbitMacRichAttachment(
                            id: id,
                            kind: isImg ? .image(thumbnailData: nil) : .file,
                            displayName: OrbitPathLogic.basename(trimmed),
                            referencePath: trimmed,
                            wasStagedToHost: isImg,
                            isUploading: false
                        )
                    )
                }
            }
        }

        if let rawPastes = composer.pastedAttachmentsJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawPastes),
           let data = rawPastes.data(using: .utf8),
           let pastes = try? JSONDecoder().decode([PersistedLargePasteEnvelope].self, from: data) {
            for paste in pastes where seenIds.insert(paste.id).inserted {
                result.append(
                    OrbitMacRichAttachment(
                        id: paste.id,
                        kind: .largePaste(
                            content: paste.content,
                            lineCount: paste.lineCount,
                            charCount: paste.charCount
                        ),
                        displayName: paste.label,
                        subtitle: "\(paste.charCount) chars",
                        sizeBytes: UInt64(paste.content.utf8.count),
                        isUploading: false
                    )
                )
            }
        }

        if let rawQuotes = composer.diffQuotesJson,
           !OrbitComposerDraftRecord.isEmptyJsonPayload(rawQuotes),
           let data = rawQuotes.data(using: .utf8),
           let quotes = try? JSONDecoder().decode([PersistedDiffQuoteEnvelope].self, from: data) {
            for quote in quotes where seenIds.insert(quote.id).inserted {
                result.append(
                    OrbitMacRichAttachment(
                        id: quote.id,
                        kind: .diffQuote(
                            path: quote.path,
                            lineRange: quote.lineRange,
                            snippet: quote.snippet
                        ),
                        displayName: OrbitPathLogic.basename(quote.path),
                        referencePath: quote.path,
                        subtitle: quote.lineRange,
                        isUploading: false
                    )
                )
            }
        }

        return result
    }

    private static func mergeRichAttachments(
        _ rich: [OrbitMacRichAttachment],
        withLegacy legacy: [OrbitMacComposerAttachment]
    ) -> [OrbitMacRichAttachment] {
        guard !legacy.isEmpty else { return rich }

        var existingIds = Set(rich.map(\.id))
        var existingPaths = Set(rich.compactMap(\.referencePath))
        var merged = rich
        for item in legacy {
            if existingIds.contains(item.id) || existingPaths.contains(item.referencePath) {
                continue
            }
            existingIds.insert(item.id)
            existingPaths.insert(item.referencePath)
            merged.append(
                OrbitMacRichAttachment(
                    id: item.id,
                    kind: item.isImage ? .image(thumbnailData: nil) : .file,
                    displayName: item.displayName,
                    referencePath: item.referencePath,
                    wasStagedToHost: item.isImage,
                    isUploading: false
                )
            )
        }
        return merged
    }

    public var hasUploadingRichAttachments: Bool {
        activeRichAttachments.contains(where: \.isUploading)
    }

    public var effectiveDraftUseWorktree: Bool {
        composerParity.draftUseWorktreeOverride ?? windowPreferences?.defaultUseWorktree ?? false
    }

    public var activeComposerSlashDirective: OrbitSlashDirectiveKind? {
        if let parsed = OrbitSlashDirectiveKind.parse(composer.slashDirectiveRaw) {
            return parsed
        }
        return composerParity.activeSlashDirective
    }

    public var isComposerSubmitting: Bool {
        let key = composer.activeDraftKey
        return inFlightSubmitKeys.contains(key) || composerParity.inFlightSubmitKeys.contains(key)
    }

    public var activeHostAcpAgents: [FfiAcpAgentAvailability] {
        guard let hostId = activeComposerHostId else { return [] }
        if let detailAgents = fleet.hostDetailsById[hostId]?.acpAgents, !detailAgents.isEmpty {
            return detailAgents
        }
        return composerParity.acpAgentsByHost[hostId] ?? []
    }

    public var activeHostProfiles: [OrbitMacAgentProfileSummary] {
        guard let hostId = activeComposerHostId else { return [] }
        return composerParity.profilesByHost[hostId] ?? []
    }

    public func setComposerSlashDirective(_ directive: OrbitSlashDirectiveKind?) {
        composerParity.activeSlashDirective = directive
        composer.slashDirectiveRaw = directive?.rawValue
        scheduleComposerDraftPersist()
    }

    // MARK: - P0 Smart File & Image Drop Staging (Local vs Remote Host Safe)

    /// Stages dropped or picked local URLs cleanly:
    /// - Detects local vs remote host (`FfiHostCard.isLocal`) AND image files (`.png/.jpg/.jpeg/.webp/.gif/.heic/.tiff`).
    /// - On remote hosts OR for any image file, reads bytes off-main, generates an off-main ImageIO
    ///   thumbnail, and uploads via `desktop.stageHostAttachmentBytes(hostId:filename:bytes:)` with a live
    ///   `isUploading` spinner state before settling. Never stores broken local Mac paths for remote hosts!
    public func stageDroppedFilesSmart(_ urls: [URL]) {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty, !urls.isEmpty else { return }

        let targetHostId = activeComposerHostId
        let hostCard: FfiHostCard? = targetHostId.flatMap { hid in
            fleet.hostDetailsById[hid]?.host ?? fleet.hosts.first(where: { $0.hostId == hid })
        }
        let isRemoteHost = !(hostCard?.isLocal ?? false)

        for url in urls {
            let isImage = OrbitMacComposerParityLogic.isImageURL(url)
            let filename = url.lastPathComponent.isEmpty ? OrbitPathLogic.basename(url.path) : url.lastPathComponent
            let requiresHostStaging = isImage || isRemoteHost

            if !requiresHostStaging {
                let existing = richAttachments(forDraftKey: draftKey)
                guard !existing.contains(where: { $0.referencePath == url.path }) else { continue }
                let sizeBytes: UInt64? = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }
                let attachment = OrbitMacRichAttachment(
                    kind: .file,
                    displayName: filename,
                    referencePath: url.path,
                    subtitle: OrbitMacComposerParityLogic.compactParentDirectory(url.path),
                    sizeBytes: sizeBytes,
                    wasStagedToHost: false,
                    isUploading: false
                )
                appendRichAttachment(attachment, forDraftKey: draftKey)
                syncLegacyAttachmentMirror(attachment, forDraftKey: draftKey)
                continue
            }

            guard let desktop = session?.desktop, let hostId = targetHostId else {
                showToast(
                    OrbitL10n.tr("Connect a host before attaching files"),
                    style: .warning
                )
                return
            }

            let attachmentId = UUID().uuidString
            let placeholder = OrbitMacRichAttachment(
                id: attachmentId,
                kind: isImage ? .image(thumbnailData: nil) : .file,
                displayName: filename,
                referencePath: nil,
                subtitle: isRemoteHost ? hostCard?.displayName : nil,
                wasStagedToHost: true,
                isUploading: true
            )
            appendRichAttachment(placeholder, forDraftKey: draftKey)
            composerParity.failedUploadSourceURLById[attachmentId] = url
            let expectedEpoch = composerParity.draftEpochByKey[draftKey] ?? 0

            uploadLocalURLToHost(
                url: url,
                filename: filename,
                isImage: isImage,
                attachmentId: attachmentId,
                draftKey: draftKey,
                expectedEpoch: expectedEpoch,
                hostId: hostId,
                desktop: desktop
            )
        }
    }

    public func retryFailedRichAttachment(id: String) {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty,
              let sourceURL = composerParity.failedUploadSourceURLById[id],
              let list = composerParity.richAttachmentsByDraftKey[draftKey],
              let existing = list.first(where: { $0.id == id }),
              let desktop = session?.desktop,
              let hostId = activeComposerHostId else {
            return
        }
        let expectedEpoch = composerParity.draftEpochByKey[draftKey] ?? 0
        mutateRichAttachment(id: id, inDraftKey: draftKey) { item in
            item.isUploading = true
            item.errorMessage = nil
        }
        uploadLocalURLToHost(
            url: sourceURL,
            filename: existing.displayName,
            isImage: existing.isImage,
            attachmentId: id,
            draftKey: draftKey,
            expectedEpoch: expectedEpoch,
            hostId: hostId,
            desktop: desktop
        )
    }

    private func uploadLocalURLToHost(
        url: URL,
        filename: String,
        isImage: Bool,
        attachmentId: String,
        draftKey: String,
        expectedEpoch: UInt64,
        hostId: String,
        desktop: OrbitDesktopCore
    ) {
        Task { @MainActor [weak self] in
            do {
                let prepared: (bytes: Data, thumb: Data?) = try await Task.detached(priority: .userInitiated) {
                    let resourceValues = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                    if resourceValues.isDirectory == true {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 400,
                            userInfo: [NSLocalizedDescriptionKey: "Folders cannot be uploaded as binary attachments"]
                        )
                    }
                    if let fileSize = resourceValues.fileSize,
                       fileSize > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Attachment exceeds 50 MB upload limit"]
                        )
                    }
                    let rawData = try Data(contentsOf: url, options: [.mappedIfSafe])
                    if rawData.count > OrbitMacComposerParityLogic.maxAttachmentUploadBytes {
                        throw NSError(
                            domain: "OrbitMacAttachmentUpload",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Attachment exceeds 50 MB upload limit"]
                        )
                    }
                    let thumb = isImage
                        ? OrbitMacComposerParityLogic.makeImageThumbnailData(from: rawData, maxPixelSize: 160)
                        : nil
                    return (rawData, thumb)
                }.value

                guard let self else { return }
                guard (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch,
                      self.hasRichAttachment(id: attachmentId, inDraftKey: draftKey) else {
                    self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)
                    return
                }

                if isImage, let thumb = prepared.thumb {
                    self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                        item.kind = .image(thumbnailData: thumb)
                        item.sizeBytes = UInt64(prepared.bytes.count)
                    }
                }

                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(
                        hostId: hostId,
                        filename: filename,
                        bytes: prepared.bytes
                    )
                }

                guard (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch,
                      self.hasRichAttachment(id: attachmentId, inDraftKey: draftKey) else {
                    self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)
                    return
                }

                var settledAttachment: OrbitMacRichAttachment?
                self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                    item.referencePath = staged.path
                    item.sizeBytes = staged.sizeBytes
                    item.wasStagedToHost = true
                    item.isUploading = false
                    item.errorMessage = nil
                    settledAttachment = item
                }
                self.composerParity.failedUploadSourceURLById.removeValue(forKey: attachmentId)

                if let settled = settledAttachment {
                    self.syncLegacyAttachmentMirror(settled, forDraftKey: draftKey)
                }
                if self.composer.activeDraftKey == draftKey {
                    self.showToast(OrbitL10n.fmt("Attached %@", filename), style: .success)
                }
            } catch {
                guard let self else { return }
                let message = error.localizedDescription
                self.lastActionError = message
                if (self.composerParity.draftEpochByKey[draftKey] ?? 0) == expectedEpoch {
                    self.mutateRichAttachment(id: attachmentId, inDraftKey: draftKey) { item in
                        item.isUploading = false
                        item.errorMessage = message
                    }
                }
                self.showToast(message, style: .error)
            }
        }
    }

    // MARK: - Large Paste Chips & Rich Attachment Mutations

    public func addLargePasteChip(content: String) {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty, !content.isEmpty else { return }
        let lines = OrbitMacComposerParityLogic.lineCount(of: content)
        let chars = content.count
        let label = OrbitL10n.fmt("Pasted text · %d lines", max(1, lines))
        let item = OrbitMacRichAttachment(
            kind: .largePaste(content: content, lineCount: lines, charCount: chars),
            displayName: label,
            subtitle: "\(chars) chars",
            sizeBytes: UInt64(content.utf8.count),
            isUploading: false
        )
        appendRichAttachment(item, forDraftKey: draftKey)
    }

    public func addRichAttachment(_ attachment: OrbitMacRichAttachment) {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty else { return }
        addRichAttachment(attachment, forDraftKey: draftKey)
    }

    func addRichAttachment(_ attachment: OrbitMacRichAttachment, forDraftKey draftKey: String) {
        guard !draftKey.isEmpty else { return }
        appendRichAttachment(attachment, forDraftKey: draftKey)
        if !attachment.isUploading, attachment.referencePath != nil {
            syncLegacyAttachmentMirror(attachment, forDraftKey: draftKey)
        }
    }

    /// Maps queued prompt attachment badges (`image`, `file`, `pdf`, `audio`, `video`) back into
    /// Composer `OrbitMacRichAttachment` items when the user clicks Edit on a queued prompt.
    static func restoredRichAttachments(
        from badges: [FfiPromptBadge],
        existingPaths: Set<String> = []
    ) -> [OrbitMacRichAttachment] {
        var seen = existingPaths
        var restored: [OrbitMacRichAttachment] = []
        for badge in badges {
            let trimmedPath = (badge.path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty, seen.insert(trimmedPath).inserted else { continue }
            let trimmedLabel = badge.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedLabel.isEmpty ? OrbitPathLogic.basename(trimmedPath) : trimmedLabel
            switch badge.kind {
            case "image":
                restored.append(
                    OrbitMacRichAttachment(
                        kind: .image(thumbnailData: nil),
                        displayName: displayName,
                        referencePath: trimmedPath,
                        wasStagedToHost: true,
                        isUploading: false
                    )
                )
            case "file", "pdf", "audio", "video":
                let isStaged = trimmedPath.contains("/.orbit/attachments/")
                    || trimmedPath.contains("/orbit-attachments/")
                restored.append(
                    OrbitMacRichAttachment(
                        kind: .file,
                        displayName: displayName,
                        referencePath: trimmedPath,
                        wasStagedToHost: isStaged,
                        isUploading: false
                    )
                )
            default:
                continue
            }
        }
        return restored
    }

    public func removeRichAttachment(id: String) {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty else { return }
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        composerParity.failedUploadSourceURLById.removeValue(forKey: id)
        if var list = composerParity.richAttachmentsByDraftKey[draftKey] {
            list.removeAll { $0.id == id }
            if list.isEmpty {
                composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey)
            } else {
                composerParity.richAttachmentsByDraftKey[draftKey] = list
            }
        }
        attachmentsByDraftKey[draftKey]?.removeAll { $0.id == id }
        syncRichAttachmentsToDraftStore(forDraftKey: draftKey)
    }

    public func clearRichAttachments(forDraftKey draftKey: String) {
        guard !draftKey.isEmpty else { return }
        composerParity.draftEpochByKey[draftKey] = (composerParity.draftEpochByKey[draftKey] ?? 0) &+ 1
        if let existing = composerParity.richAttachmentsByDraftKey.removeValue(forKey: draftKey) {
            for item in existing {
                composerParity.failedUploadSourceURLById.removeValue(forKey: item.id)
            }
        }
        attachmentsByDraftKey.removeValue(forKey: draftKey)
        syncRichAttachmentsToDraftStore(forDraftKey: draftKey)
    }

    private func appendRichAttachment(_ item: OrbitMacRichAttachment, forDraftKey key: String) {
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        var list = composerParity.richAttachmentsByDraftKey[key] ?? []
        list.append(item)
        composerParity.richAttachmentsByDraftKey[key] = list
        pruneRichAttachmentsCacheIfNeeded(keeping: key)
        syncRichAttachmentsToDraftStore(forDraftKey: key)
    }

    private func hasRichAttachment(id: String, inDraftKey key: String) -> Bool {
        composerParity.richAttachmentsByDraftKey[key]?.contains(where: { $0.id == id }) == true
    }

    private func mutateRichAttachment(
        id: String,
        inDraftKey key: String,
        _ transform: (inout OrbitMacRichAttachment) -> Void
    ) {
        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: key)
        guard var list = composerParity.richAttachmentsByDraftKey[key],
              let idx = list.firstIndex(where: { $0.id == id }) else {
            return
        }
        transform(&list[idx])
        composerParity.richAttachmentsByDraftKey[key] = list
        syncRichAttachmentsToDraftStore(forDraftKey: key)
    }

    private func syncLegacyAttachmentMirror(_ item: OrbitMacRichAttachment, forDraftKey key: String) {
        guard let refPath = item.referencePath, !refPath.isEmpty else { return }
        switch item.kind {
        case .file, .image:
            var list = attachmentsByDraftKey[key] ?? []
            if let existingIdx = list.firstIndex(where: { $0.id == item.id }) {
                list[existingIdx] = OrbitMacComposerAttachment(
                    id: item.id,
                    displayName: item.displayName,
                    referencePath: refPath,
                    isImage: item.isImage
                )
            } else {
                list.append(
                    OrbitMacComposerAttachment(
                        id: item.id,
                        displayName: item.displayName,
                        referencePath: refPath,
                        isImage: item.isImage
                    )
                )
            }
            attachmentsByDraftKey[key] = list
        default:
            break
        }
    }

    func syncRichAttachmentsToDraftStore(forDraftKey key: String) {
        guard !key.isEmpty else { return }
        let items = Self.mergeRichAttachments(
            composerParity.richAttachmentsByDraftKey[key] ?? [],
            withLegacy: attachmentsByDraftKey[key] ?? []
        )
        let pastes: [PersistedLargePasteEnvelope] = items.compactMap { item in
            guard case let .largePaste(content, lineCount, charCount) = item.kind else { return nil }
            return PersistedLargePasteEnvelope(
                id: item.id,
                label: item.displayName,
                content: content,
                lineCount: lineCount,
                charCount: charCount
            )
        }
        let quotes: [PersistedDiffQuoteEnvelope] = items.compactMap { item in
            guard case let .diffQuote(path, lineRange, snippet) = item.kind else { return nil }
            return PersistedDiffQuoteEnvelope(
                id: item.id,
                path: path,
                lineRange: lineRange,
                snippet: snippet
            )
        }
        let persistedAttachments: [PersistedRichAttachmentEnvelope] = items.compactMap {
            PersistedRichAttachmentEnvelope(from: $0)
        }
        let pastesJson = pastes.isEmpty ? nil : Self.encodeCompactJson(pastes)
        let quotesJson = quotes.isEmpty ? nil : Self.encodeCompactJson(quotes)
        let attachmentsJson = persistedAttachments.isEmpty ? nil : Self.encodeCompactJson(persistedAttachments)

        if composer.activeDraftKey == key {
            composerParity.dirtyRichAttachmentDraftKeys.remove(key)
            composer.pastedAttachmentsJson = pastesJson
            composer.diffQuotesJson = quotesJson
            composer.attachmentsJson = attachmentsJson
            scheduleComposerDraftPersist()
            return
        }

        // Non-active draft scope (e.g. background upload or clipboard paste settled after switching tabs):
        // mark dirty so `hydrateComposerScopeStateAfterSwitch` syncs `composer`'s in-memory record on switch,
        // AND persist directly to SQLite so restarting before switching back never drops staged attachments.
        composerParity.dirtyRichAttachmentDraftKeys.insert(key)
        guard let core = session?.core else { return }
        let cachedBase = composer.cachedDraftRecord(forKey: key)
        let fallbackMode = composer.deliveryMode
        let expectedEpoch = composerParity.draftEpochByKey[key] ?? 0
        Task { @MainActor [weak self] in
            guard let self,
                  self.session != nil,
                  (self.composerParity.draftEpochByKey[key] ?? 0) == expectedEpoch else {
                return
            }
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                let diskBase: OrbitComposerDraftRecord? = {
                    guard let raw = try? core.getComposerDraft(draftKey: key),
                          let data = raw.data(using: .utf8) else {
                        return nil
                    }
                    return try? JSONDecoder().decode(OrbitComposerDraftRecord.self, from: data)
                }()
                var record = cachedBase ?? diskBase ?? OrbitComposerDraftRecord(deliveryMode: fallbackMode)
                record.pastedAttachmentsJson = pastesJson
                record.diffQuotesJson = quotesJson
                record.attachmentsJson = attachmentsJson
                record.updatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                if record.isEmpty {
                    try? core.deleteComposerDraft(draftKey: key)
                } else if let encoded = try? JSONEncoder().encode(record),
                          let json = String(data: encoded, encoding: .utf8) {
                    try? core.setComposerDraft(draftKey: key, draftJson: json)
                }
            }
        }
    }

    private func pruneRichAttachmentsCacheIfNeeded(keeping activeKey: String) {
        guard composerParity.richAttachmentsByDraftKey.count > 32 else { return }
        composerParity.richAttachmentsByDraftKey = composerParity.richAttachmentsByDraftKey.filter {
            $0.key == activeKey || !$0.value.isEmpty
        }
        if composerParity.richAttachmentsByDraftKey.count > 32 {
            for key in composerParity.richAttachmentsByDraftKey.keys where key != activeKey {
                composerParity.richAttachmentsByDraftKey.removeValue(forKey: key)
                if composerParity.richAttachmentsByDraftKey.count <= 32 { break }
            }
        }
    }

    private static func encodeCompactJson<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Queued Prompts Strip Actions (Steer Now, Remove Confirmed, Edit-to-Draft, Reorder)

    public func steerQueuedPrompt(hostId: String, agentId: String, queueId: String) {
        guard !hostId.isEmpty, !agentId.isEmpty, !queueId.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.flushQueuedPromptNow(hostId: hostId, agentId: agentId, queueId: queueId)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let stage = self.stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            self.syncDerivedActiveState()
        }
    }

    public func removeQueuedPrompt(hostId: String, agentId: String, queueId: String) {
        guard !hostId.isEmpty, !agentId.isEmpty, !queueId.isEmpty, let core = session?.core else { return }
        let desktop = session?.desktop
        Task { @MainActor [weak self] in
            do {
                if let desktop {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.removeQueuedPromptConfirmed(hostId: hostId, agentId: agentId, queueId: queueId)
                    }
                } else {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: queueId)
                    }
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                self.syncDerivedActiveState()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func editQueuedPrompt(hostId: String, agentId: String, item: FfiQueuedPrompt) {
        guard !hostId.isEmpty, !agentId.isEmpty, !item.queueId.isEmpty, let core = session?.core else { return }
        let desktop = session?.desktop
        let expectedDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)

        Task { @MainActor [weak self] in
            do {
                if let desktop {
                    try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.removeQueuedPromptConfirmed(
                            hostId: hostId,
                            agentId: agentId,
                            queueId: item.queueId
                        )
                    }
                } else {
                    await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                        core.removeQueuedPrompt(hostId: hostId, agentId: agentId, queueId: item.queueId)
                    }
                }
                guard let self, self.session != nil else { return }
                if self.composer.activeDraftKey == expectedDraftKey {
                    let existingText = self.composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let restoredText = item.displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !restoredText.isEmpty {
                        self.composer.text = existingText.isEmpty
                            ? restoredText
                            : "\(restoredText)\n\n\(self.composer.text)"
                    }
                    let existingPaths = Set(
                        self.activeRichAttachments.compactMap {
                            $0.referencePath?.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    )
                    let restoredAttachments = Self.restoredRichAttachments(
                        from: item.badges,
                        existingPaths: existingPaths
                    )
                    for attachment in restoredAttachments {
                        self.addRichAttachment(attachment, forDraftKey: expectedDraftKey)
                    }
                    if self.activeComposerSlashDirective == nil,
                       let slashBadge = item.badges.first(where: { $0.kind == "slash" }),
                       let parsed = OrbitSlashDirectiveKind.parse(slashBadge.label) {
                        self.setComposerSlashDirective(parsed)
                    } else {
                        self.scheduleComposerDraftPersist()
                    }
                }
                await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                self.syncDerivedActiveState()
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    public func reorderQueuedPrompts(hostId: String, agentId: String, orderedIds: [String]) {
        guard !hostId.isEmpty, !agentId.isEmpty, !orderedIds.isEmpty, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.reorderQueuedPrompts(hostId: hostId, agentId: agentId, queueIds: orderedIds)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            self.syncDerivedActiveState()
        }
    }

    // MARK: - Autonomous Goal Lifecycle Actions

    public func activeGoalForSession(hostId: String, agentId: String) -> FfiGoalRunRecord? {
        OrbitMacStageOverviewLogic.activeGoal(
            for: agentId,
            in: fleet.hostDetailsById[hostId]
        )
    }

    /// Resolves the Goal record eligible for docking above Composer (matches Desktop `selectDockGoalForAgent`:
    /// active/verifying/paused goal first, else most recently updated terminal goal — including `.failed`
    /// and `.canceled` for the active session so failure diagnostics render in `OrbitMacComposerGoalShelfView`).
    public func dockGoalForSession(hostId: String, agentId: String) -> FfiGoalRunRecord? {
        guard let detail = fleet.hostDetailsById[hostId] else { return nil }
        if let active = detail.goalRuns.first(where: {
            $0.agentId == agentId && ($0.status == .running || $0.status == .verifying || $0.status == .paused)
        }) {
            return active
        }
        let matchesActiveSession = activeScope == nil
            || activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        return detail.goalRuns
            .filter { run in
                guard run.agentId == agentId else { return false }
                switch run.status {
                case .succeeded:
                    return true
                case .failed, .canceled:
                    return matchesActiveSession
                case .running, .verifying, .paused:
                    return false
                }
            }
            .max(by: { lhs, rhs in
                let lhsTs = lhs.finishedAtMs ?? lhs.updatedAtMs
                let rhsTs = rhs.finishedAtMs ?? rhs.updatedAtMs
                return lhsTs < rhsTs
            })
    }

    public func startAutonomousGoal(
        hostId: String,
        agentId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64,
        criteria: [String]
    ) async {
        await startAutonomousGoal(
            hostId: hostId,
            agentId: agentId,
            objective: objective,
            verifyCommand: verifyCommand,
            maxIterations: maxIterations,
            maxDurationSecs: maxDurationSecs,
            criteria: criteria,
            replaceExisting: false
        )
    }

    public func startAutonomousGoal(
        hostId: String,
        agentId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64,
        criteria: [String],
        replaceExisting: Bool
    ) async {
        let trimmedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedObjective.isEmpty, let core = session?.core else {
            showToast(OrbitL10n.tr("Enter a goal objective first"), style: .warning)
            return
        }
        let cleanVerify = verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVerify = (cleanVerify?.isEmpty == false) ? cleanVerify : nil
        let cleanCriteria = criteria
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let req = StartGoalRunRequest(
            hostId: hostId,
            agentId: agentId,
            objective: trimmedObjective,
            criteria: cleanCriteria,
            verifyCommand: resolvedVerify,
            maxIterations: maxIterations > 0 ? maxIterations : nil,
            maxDurationSecs: maxDurationSecs > 0 ? maxDurationSecs : nil,
            replaceExisting: replaceExisting,
            dispatchInitialPrompt: true
        )
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.startGoal(req: req)
            }
            guard session != nil else { return }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            if let stage = stagePool.existingStore(for: scope) {
                await stage.refreshDelta(core: core)
            }
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Started autonomous goal"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func confirmPendingReplaceGoal(_ request: OrbitMacReplaceGoalRequest) async {
        composerParity.pendingReplaceGoalRequest = nil
        let draftKey = OrbitComposerDomainStore.draftKey(hostId: request.hostId, agentId: request.agentId)
        if let core = session?.core {
            composer.recordSubmittedPrompt("/goal \(request.newObjective)")
            if composer.activeDraftKey == draftKey {
                composerParity.activeSlashDirective = nil
            }
            composer.clearDraft(forKey: draftKey, core: core)
            publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
            clearRichAttachments(forDraftKey: draftKey)
            composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
        }
        await startAutonomousGoal(
            hostId: request.hostId,
            agentId: request.agentId,
            objective: request.newObjective,
            verifyCommand: request.verifyCommand,
            maxIterations: request.maxIterations,
            maxDurationSecs: request.maxDurationSecs,
            criteria: request.criteria,
            replaceExisting: true
        )
    }

    public func updateGoalSettings(
        hostId: String,
        goalId: String,
        objective: String,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64
    ) async {
        _ = await updateGoalSettings(
            hostId: hostId,
            goalId: goalId,
            objective: objective,
            criteria: nil,
            verifyCommand: verifyCommand,
            maxIterations: maxIterations,
            maxDurationSecs: maxDurationSecs
        )
    }

    @discardableResult
    public func updateGoalSettings(
        hostId: String,
        goalId: String,
        objective: String,
        criteria: [String]?,
        verifyCommand: String?,
        maxIterations: UInt32,
        maxDurationSecs: UInt64
    ) async -> Bool {
        let trimmedObjective = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedObjective.isEmpty, let core = session?.core else {
            showToast(OrbitL10n.tr("Goal objective cannot be empty"), style: .warning)
            return false
        }
        let trimmedVerify = verifyCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let clearVerify = trimmedVerify.isEmpty
        let resolvedVerify: String? = clearVerify ? nil : trimmedVerify
        let cleanCriteria = criteria?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let clampedIterations: UInt32? = maxIterations > 0 ? min(200, max(1, maxIterations)) : nil
        let clampedDuration: UInt64? = maxDurationSecs > 0 ? maxDurationSecs : nil

        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.updateGoalRun(
                    hostId: hostId,
                    goalId: goalId,
                    objective: trimmedObjective,
                    criteria: cleanCriteria,
                    verifyCommand: resolvedVerify,
                    clearVerifyCommand: clearVerify,
                    maxIterations: clampedIterations,
                    maxDurationSecs: clampedDuration
                )
            }
            guard session != nil else { return true }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Updated goal settings"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func pauseOrResumeGoal(hostId: String, goalId: String, pause: Bool) async {
        guard let core = session?.core else { return }
        let action: FfiGoalControlAction = pause ? .pause : .resume
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: action)
            }
            guard session != nil else { return }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(
                pause ? OrbitL10n.tr("Paused autonomous goal") : OrbitL10n.tr("Resumed autonomous goal"),
                style: .info
            )
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func cancelGoal(hostId: String, goalId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: .cancel)
            }
            guard session != nil else { return }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Canceled autonomous goal"), style: .info)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    public func triggerGoalVerify(hostId: String, goalId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.controlGoalRun(hostId: hostId, goalId: goalId, action: .verifyNow)
            }
            guard session != nil else { return }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            syncDerivedActiveState()
            showToast(OrbitL10n.tr("Running goal verification…"), style: .info)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    // MARK: - ACP / Hermes Agent, Agent Profiles & Hero Launchpad Draft Controls

    public func selectComposerAcpAgent(_ acpAgentId: String?) {
        let trimmed = acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = (trimmed?.isEmpty == false) ? trimmed : nil

        if let scope = activeScope, let core = session?.core {
            guard let cleanId else { return }
            let targetModel = activeHostAcpAgents
                .first(where: { $0.spec.id == cleanId })?
                .availableModels
                .first(where: \.isDefault)?
                .id
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.switchAgentProvider(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        provider: .acp,
                        model: targetModel,
                        effort: nil,
                        acpAgentId: cleanId
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
            return
        }

        if let cleanId {
            draftProvider = .acp
            draftAcpAgentId = cleanId
            composerParity.draftProfileId = nil
            let matchedAgent = activeHostAcpAgents.first(where: { $0.spec.id == cleanId })
            if matchedAgent == nil {
                Task { @MainActor [weak self] in
                    await self?.refreshHostAcpAgents()
                }
            }
            let savedAcpModel = draftModelsByProvider[.acp]
            let defaultAcpModel = matchedAgent?.availableModels.first(where: \.isDefault)?.id
                ?? matchedAgent?.availableModels.first?.id
            draftModel = savedAcpModel ?? defaultAcpModel
            draftEffort = nil
            draftFastMode = false
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(providerChanged: true, modelChanged: true)
        } else {
            draftAcpAgentId = nil
            if draftProvider == .acp {
                let fallback = activeProviderCatalogs.first(where: { $0.provider != .acp })?.provider ?? .claudeCode
                draftProvider = fallback
                draftModel = draftModelsByProvider[fallback]
                draftEffort = draftEffortsByProvider[fallback]
                draftFastMode = draftFastModeByProvider[fallback] ?? false
            }
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(providerChanged: true)
        }
    }

    public func refreshHostAcpAgents(hostId explicitHostId: String? = nil) async {
        guard let core = session?.core,
              let hostId = explicitHostId ?? activeComposerHostId else { return }
        let fetched: [FfiAcpAgentAvailability] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.refreshAcpAgents(hostId: hostId)
            return core.listAcpAgents(hostId: hostId)
        }
        guard session != nil else { return }
        if composerParity.acpAgentsByHost[hostId] != fetched {
            composerParity.acpAgentsByHost[hostId] = fetched
        }
    }

    public func selectComposerProfile(_ profileId: String?) {
        let trimmed = profileId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanId = (trimmed?.isEmpty == false) ? trimmed : nil
        composerParity.draftProfileId = cleanId

        guard let cleanId, activeAgent == nil else { return }
        guard let profile = activeHostProfiles.first(where: { $0.profileId == cleanId }) else {
            return
        }

        if let provider = profile.providerKind {
            draftProvider = provider
        }
        draftAcpAgentId = profile.acpAgentId
        if let model = profile.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            draftModel = model
            draftModelsByProvider[draftProvider] = model
        }
        if let rawEffort = profile.effort, let effort = Self.parseReasoningEffort(rawEffort) {
            draftEffort = effort
            draftEffortsByProvider[draftProvider] = effort
        }
        draftFastMode = profile.fastMode
        draftFastModeByProvider[draftProvider] = profile.fastMode
        if let mode = Self.parseSessionMode(profile.mode) {
            draftMode = OrbitMacComposerLogic.normalizePermissionMode(mode)
        }
        hasHydratedLiveDraftConfig = true
        syncDraftConfigToPeersAndPreferences(
            providerChanged: true,
            modelChanged: true,
            effortChanged: draftEffort != nil,
            fastModeChanged: true,
            modeChanged: true
        )
    }

    public func registerHostProfiles(_ profiles: [OrbitMacAgentProfileSummary], forHostId hostId: String) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        if composerParity.profilesByHost[cleanHost] != profiles {
            composerParity.profilesByHost[cleanHost] = profiles
        }
    }

    public func selectDraftProject(hostId: String, cwd: String) {
        let normalized = OrbitProjectMatcher.normalizeProjectPath(cwd)
        let nextCwd = normalized.isEmpty ? "~" : normalized
        composerParity.draftWorkspaceId = nil
        composerParity.draftWorktreeRepoPath = nil
        startNewSessionDraft(hostId: hostId, cwd: nextCwd)
        inspectDraftGitReposIfNeeded(hostId: hostId, path: nextCwd)
    }

    public func selectDraftHost(_ hostId: String, preserveDraftText: Bool = true) {
        guard !hostId.isEmpty else { return }
        let previousText = preserveDraftText && isDraftNewSession ? composer.text : ""
        let previousDirective = preserveDraftText && isDraftNewSession ? activeComposerSlashDirective : nil
        composerParity.draftWorkspaceId = nil
        composerParity.draftWorktreeRepoPath = nil
        composerParity.draftProfileId = nil

        let defaultCwd: String = {
            if let sidebar = fleet.sidebar {
                if let firstProject = sidebar.projects.first(where: { $0.hostId == hostId && !$0.isHomeWorkspace }) {
                    return firstProject.primaryCwd
                }
                if let firstLaunchpad = sidebar.launchpadProjects.first(where: { $0.hostId == hostId }) {
                    return firstLaunchpad.path
                }
            }
            return "~"
        }()

        startNewSessionDraft(hostId: hostId, cwd: defaultCwd)
        inspectDraftGitReposIfNeeded(hostId: hostId, path: defaultCwd)

        guard let core = session?.core else { return }
        Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
            if preserveDraftText,
               !previousText.isEmpty,
               self.isDraftNewSession,
               self.fleet.selectedHostId == hostId,
               self.composer.text.isEmpty {
                self.composer.text = previousText
                if let previousDirective {
                    self.setComposerSlashDirective(previousDirective)
                } else {
                    self.scheduleComposerDraftPersist()
                }
            }
        }
    }

    public func setDraftWorkspaceGroup(_ workspaceId: String?) {
        let trimmed = workspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
        composerParity.draftWorkspaceId = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    public func setDraftWorktreeConfig(useWorktree: Bool, repoPath: String? = nil, branch: String = "") {
        composerParity.draftUseWorktreeOverride = useWorktree
        composerParity.draftWorktreeRepoPath = useWorktree ? repoPath : nil
        composerParity.draftWorktreeBranch = useWorktree ? branch : ""
    }

    public func inspectDraftGitReposIfNeeded(hostId: String, path: String, extraDirs: [String] = []) {
        let normPath = OrbitProjectMatcher.normalizeProjectPath(path)
        guard !hostId.isEmpty, !normPath.isEmpty, normPath != "~" else { return }
        let cacheKey = "\(hostId)::\(normPath)"
        if composerParity.gitReposCache[cacheKey] != nil
            || fleet.hostDetailsById[hostId]?.gitReposByCwd[normPath] != nil
            || composerParity.inFlightGitInspectionKeys.contains(cacheKey) {
            return
        }
        guard let core = session?.core else { return }
        let desktop = session?.desktop
        composerParity.inFlightGitInspectionKeys.insert(cacheKey)

        Task { @MainActor [weak self] in
            defer {
                self?.composerParity.inFlightGitInspectionKeys.remove(cacheKey)
            }
            let inspected: FfiGitReposInspection? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                if let desktop,
                   let json = try? desktop.inspectGitReposJson(hostId: hostId, path: normPath, extraDirs: extraDirs),
                   let data = json.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(DecodedGitReposInspectionView.self, from: data) {
                    return FfiGitReposInspection(
                        path: decoded.path,
                        isGitRepo: decoded.is_git_repo,
                        gitBranch: decoded.git_branch,
                        nestedGitRepos: decoded.nested_git_repos.map {
                            FfiNestedGitRepo(
                                path: $0.path,
                                relativePath: $0.relative_path,
                                name: $0.name,
                                gitBranch: $0.git_branch
                            )
                        }
                    )
                }
                if let cached = core.gitReposInspection(hostId: hostId, path: normPath) {
                    return cached
                }
                core.requestGitReposInspection(hostId: hostId, path: normPath, extraDirs: extraDirs)
                return nil
            }
            guard let self, let inspected, !Task.isCancelled else { return }
            self.composerParity.gitReposCache[cacheKey] = inspected
        }
    }

    // MARK: - Ranked Mentions & Managed Skills (Off-Main Rust FFI)

    public func fetchRankedMentions(query: String) async -> [FfiMentionCandidate] {
        guard let core = session?.core,
              let hostId = activeComposerHostId else { return [] }
        let desktop = session?.desktop
        let cwd = activeCwd
        let workspaceId = activeWorkspaceId ?? composerParity.draftWorkspaceId
        let activeAgentId = activeScope?.agentId
        let parsed = OrbitSymbolMentionsLogic.parseSymbolMentionQuery(query)
        let shouldSearchSymbols = parsed.symbolOnly || parsed.query.count >= 2

        let results: MentionSearchBatch =
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                let baseCandidates: [FfiMentionCandidate] = parsed.symbolOnly
                    ? []
                    : core.rankMentionCandidatesWithWorkspace(
                        hostId: hostId,
                        cwd: cwd,
                        query: query,
                        limit: 16,
                        workspaceId: workspaceId,
                        activeAgentId: activeAgentId
                    )

                var symbolCandidates: [FfiMentionCandidate] = []
                if shouldSearchSymbols, let desktop {
                    let payload: [String: Any] = [
                        "host_id": hostId,
                        "cwd": cwd,
                        "query": parsed.query,
                        "limit": parsed.symbolOnly ? 16 : 8,
                    ]
                    if let reqData = try? JSONSerialization.data(withJSONObject: payload),
                       let reqJson = String(data: reqData, encoding: .utf8),
                       let respJson = try? desktop.searchWorkspaceSymbolsJson(reqJson: reqJson),
                       let respData = respJson.data(using: .utf8),
                       let decoded = try? JSONDecoder().decode(DecodedWorkspaceSymbolsView.self, from: respData) {
                        symbolCandidates = decoded.symbols.enumerated().map { idx, sym in
                            let token = OrbitSymbolMentionsLogic.formatSymbolMentionToken(sym.name)
                            let location = "\(sym.path):L\(sym.start_line)"
                            let subtitle: String = {
                                if let container = sym.container, !container.isEmpty {
                                    return "\(container) · \(location)"
                                }
                                return location
                            }()
                            return FfiMentionCandidate(
                                key: "symbol:\(sym.path):\(sym.start_line):\(sym.name)",
                                kind: "code_symbol",
                                tokenLabel: token,
                                title: sym.name,
                                subtitle: subtitle,
                                filePath: sym.path,
                                gitStatus: sym.kind,
                                score: Int32(max(1, 200 - idx))
                            )
                        }
                    }
                }
                return MentionSearchBatch(base: baseCandidates, symbols: symbolCandidates)
            }

        guard !Task.isCancelled else { return [] }
        if parsed.symbolOnly {
            return Array(results.symbols.prefix(16))
        }
        var seen = Set<String>()
        var merged: [FfiMentionCandidate] = []
        let maxBase = results.symbols.isEmpty ? 16 : 8
        for item in results.base {
            if merged.count >= maxBase { break }
            if seen.insert(item.key).inserted {
                merged.append(item)
            }
        }
        for sym in results.symbols {
            if merged.count >= 16 { break }
            if seen.insert(sym.key).inserted {
                merged.append(sym)
            }
        }
        return merged
    }

    public func fetchManagedSkillsForSlash() async -> [OrbitSlashCommandItem] {
        guard let core = session?.core,
              let hostId = activeComposerHostId else { return [] }
        let cwd = activeCwd
        let scopeKey = "\(hostId)::\(cwd)"

        let records: [FfiManagedSkillRecord] = await OrbitCoreExecutor.shared.run(lane: .utility) {
            (try? core.listManagedSkills(hostId: hostId, cwd: cwd.isEmpty ? nil : cwd)) ?? []
        }
        guard !Task.isCancelled, session != nil else { return [] }
        if composerParity.managedSkillsByScopeKey[scopeKey] != records {
            composerParity.managedSkillsByScopeKey[scopeKey] = records
        }

        return records
            .filter(\.enabled)
            .map { skill in
                let cleanSlug = skill.slug.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
                var keywords = skill.triggers
                if !cleanSlug.isEmpty { keywords.append(cleanSlug) }
                if !label.isEmpty { keywords.append(label) }
                return OrbitSlashCommandItem(
                    id: skill.isCommand ? "cmd:\(cleanSlug)" : "skill:\(cleanSlug)",
                    command: "/\(cleanSlug)",
                    label: label.isEmpty ? cleanSlug : label,
                    description: skill.description,
                    iconKey: skill.isCommand ? "command" : "skill",
                    keywords: keywords
                )
            }
    }

    // MARK: - Full Local Command Dispatch + `core.composePrompt` Submission Pipeline

    public func submitComposerWithDirective(
        directive: OrbitSlashDirectiveKind?,
        steerOverride: Bool?
    ) async {
        let draftKey = composer.activeDraftKey
        guard !draftKey.isEmpty,
              let core = session?.core,
              !inFlightSubmitKeys.contains(draftKey),
              !composerParity.inFlightSubmitKeys.contains(draftKey) else {
            return
        }

        hydrateRichAttachmentsFromComposerDraftIfNeeded(forDraftKey: draftKey)
        let currentAttachments = richAttachments(forDraftKey: draftKey)
        if currentAttachments.contains(where: \.isUploading) {
            showToast(OrbitL10n.tr("Waiting for attachments to finish uploading…"), style: .info)
            return
        }
        if let failedAttachment = currentAttachments.first(where: { $0.errorMessage != nil }) {
            showToast(
                OrbitL10n.fmt("Remove or retry failed attachment %@", failedAttachment.displayName),
                style: .warning
            )
            return
        }

        let rawText = composer.text
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeDirective = directive ?? activeComposerSlashDirective

        // 1. Standalone immediate local UI & mode slash commands (when no directive chip is active).
        if activeDirective == nil,
           let parsedCmd = OrbitMacComposerParityLogic.parseSlashStandaloneCommand(trimmed) {
            if await handleLocalStandaloneSlashCommand(
                command: parsedCmd.command,
                arguments: parsedCmd.arguments,
                draftKey: draftKey,
                core: core
            ) {
                return
            }
        }

        // 2. Inline directive submission resolution (`/btw`, `/goal inspect|clear|edit`, etc.).
        let resolution = OrbitSlashCommandLogic.resolveComposerSubmission(
            directive: activeDirective,
            draft: rawText
        )
        switch resolution {
        case let .btw(question):
            clearSubmittedDraft(draftKey: draftKey, core: core)
            let threadKey = question.isEmpty ? "default" : "btw-\(UUID().uuidString.prefix(8).lowercased())"
            if activeInspectorScope != nil {
                openInspectorTab(
                    .sideQuestion,
                    title: OrbitL10n.tr("Side Question"),
                    threadKey: threadKey
                )
            }
            if !question.isEmpty {
                composer.recordSubmittedPrompt("/btw \(question)")
                if let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId {
                    let aid = activeScope?.agentId ?? ""
                    Task { @MainActor [weak self] in
                        await self?.askSideQuestionScoped(
                            hostId: hostId,
                            agentId: aid,
                            threadKey: threadKey,
                            question: question
                        )
                    }
                }
            } else if activeInspectorScope == nil {
                showToast(OrbitL10n.tr("Type a question after /btw"), style: .info)
            }
            return

        case .goalInspect:
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if let scope = activeScope,
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                ui.openOverviewSectionRequest = .goals
                if let prefs = windowPreferences {
                    toggleOverviewPanel(preferences: prefs, openOverride: true)
                }
                showToast(
                    OrbitL10n.fmt("Active goal: %@", existingGoal.objective),
                    style: .info
                )
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal — type /goal <objective> to start one"), style: .info)
            }
            return

        case .goalClear:
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if let scope = activeScope,
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                await cancelGoal(hostId: scope.hostId, goalId: existingGoal.goalId)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal to cancel"), style: .info)
            }
            return

        case .goalEdit:
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if let scope = activeScope,
               let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
                ui.editGoalRequest = OrbitMacEditGoalRequest(hostId: scope.hostId, goal: existingGoal)
            } else {
                showToast(OrbitL10n.tr("No active autonomous goal to edit"), style: .info)
            }
            return

        case let .prompt(resolvedDirective):
            if resolvedDirective == .compact {
                await executeCompactCommand(draftKey: draftKey, core: core)
                return
            }
            if resolvedDirective == .goal || (resolvedDirective == nil && trimmed.lowercased().hasPrefix("/goal ")) {
                let objectiveText: String = {
                    if resolvedDirective == .goal {
                        return trimmed
                    }
                    return String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                await handleStartGoalFromComposer(objective: objectiveText, draftKey: draftKey, core: core)
                return
            }

            // 3. Full Rust `core.composePrompt` pipeline (badges, directives, contexts, quotes, pastes).
            let effectiveDirective = resolvedDirective
            let canSendEmpty = effectiveDirective?.allowsEmptySubmission == true
            guard !trimmed.isEmpty || !currentAttachments.isEmpty || canSendEmpty else {
                return
            }

            composerParity.inFlightSubmitKeys.insert(draftKey)
            defer { composerParity.inFlightSubmitKeys.remove(draftKey) }

            let hostId = activeComposerHostId
            let cwd = activeCwd
            let provider = effectiveComposerProvider
            let inlineMentions = OrbitComposerInlineMentionRecord.decodeArray(from: composer.inlineMentionsJson)
            let resolvedWorkspaceFiles = await resolveWorkspaceFilesForInlineMentions(
                inlineMentions,
                rawText: rawText,
                hostId: hostId,
                cwd: cwd,
                core: core
            )
            guard session != nil else { return }
            let resolvedTerminalOutput = await resolveTerminalOutputForInlineMentions(
                inlineMentions,
                rawText: rawText,
                hostId: hostId,
                core: core
            )
            guard session != nil else { return }
            let mapped = buildComposeInputs(
                from: currentAttachments,
                inlineMentions: inlineMentions,
                rawText: rawText,
                workspaceFiles: resolvedWorkspaceFiles,
                terminalOutput: resolvedTerminalOutput
            )

            let composeReq = FfiComposePromptRequest(
                provider: provider,
                rawText: rawText,
                explicitDirective: effectiveDirective?.ffiDirective,
                hostId: hostId,
                cwd: cwd.isEmpty ? nil : cwd,
                contexts: mapped.contexts,
                quotes: mapped.quotes,
                pastes: mapped.pastes
            )

            let composed: FfiComposedPrompt = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.composePrompt(req: composeReq)
            }
            guard session != nil else { return }

            if composed.isCompact {
                await executeCompactCommand(draftKey: draftKey, core: core)
                return
            }
            if composed.isBtw {
                let q = composed.btwQuestion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                clearSubmittedDraft(draftKey: draftKey, core: core)
                let threadKey = q.isEmpty ? "default" : "btw-\(UUID().uuidString.prefix(8).lowercased())"
                if activeInspectorScope != nil {
                    openInspectorTab(
                        .sideQuestion,
                        title: OrbitL10n.tr("Side Question"),
                        threadKey: threadKey
                    )
                }
                if !q.isEmpty {
                    composer.recordSubmittedPrompt("/btw \(q)")
                    if let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId {
                        let aid = activeScope?.agentId ?? ""
                        Task { @MainActor [weak self] in
                            await self?.askSideQuestionScoped(
                                hostId: hostId,
                                agentId: aid,
                                threadKey: threadKey,
                                question: q
                            )
                        }
                    }
                }
                return
            }
            if composed.isFork {
                guard activeScope != nil else {
                    showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                    return
                }
                clearSubmittedDraft(draftKey: draftKey, core: core)
                forkActiveSession(upToSeq: nil, worktree: composed.forkWorktree)
                return
            }
            if let fastAction = composed.fastModeAction {
                clearSubmittedDraft(draftKey: draftKey, core: core)
                applyFastModeSlashAction(fastAction)
                return
            }
            if composed.effectiveDirective == .goal {
                let obj = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                await handleStartGoalFromComposer(objective: obj, draftKey: draftKey, core: core)
                return
            }

            let skillPrefix = mapped.skillSlugs.isEmpty
                ? ""
                : mapped.skillSlugs.map { "Use skill /\($0)." }.joined(separator: "\n")
            let wirePrompt: String = {
                if skillPrefix.isEmpty { return composed.wirePrompt }
                return composed.wirePrompt.isEmpty ? skillPrefix : "\(skillPrefix)\n\n\(composed.wirePrompt)"
            }()
            let finalBadges = composed.badges + mapped.skillBadges
            let displayPrompt = composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !composed.isEmpty || !skillPrefix.isEmpty || !finalBadges.isEmpty else {
                return
            }

            let historyEntry = displayPrompt.isEmpty ? trimmed : displayPrompt
            if !historyEntry.isEmpty {
                composer.recordSubmittedPrompt(historyEntry)
            }

            if isDraftNewSession || activeScope == nil {
                await submitNewDraftSession(
                    core: core,
                    draftKey: draftKey,
                    wirePrompt: wirePrompt,
                    displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                    badges: finalBadges,
                    effectiveDirective: effectiveDirective
                )
            } else if let scope = activeScope {
                do {
                    let dispatchMode = try await dispatchPromptRespectingActiveTurnBehavior(
                        to: scope,
                        prompt: wirePrompt,
                        displayPrompt: displayPrompt.isEmpty ? nil : displayPrompt,
                        badges: finalBadges,
                        steerOverride: steerOverride,
                        core: core
                    )
                    clearSubmittedDraft(draftKey: draftKey, core: core)
                    if activeScope == scope && dispatchMode != .enqueueServer {
                        stageScrollToBottomNonce &+= 1
                    }
                } catch {
                    lastActionError = error.localizedDescription
                    showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    // MARK: - Unified Active-Turn Prompt Dispatch (`sendIdle | steer | enqueueServer | sendQueueFallback`)

    func resolvePromptDispatchMode(
        for scope: OrbitSessionScopeKey,
        steerOverride: Bool? = nil
    ) -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        let detail = fleet.hostDetailsById[scope.hostId]
        let agent = detail?.agents.first(where: { $0.agentId == scope.agentId })
            ?? stagePool.existingStoreUntracked(for: scope)?.agentCard
        let host = detail?.host ?? fleet.hosts.first(where: { $0.hostId == scope.hostId })

        let isActiveScope = activeScope == scope
        let isAwaitingPermission = (agent?.isAwaitingPermission == true)
            || (agent?.activityState == .awaitingPermission)
            || (isActiveScope && composer.isAwaitingDecision)
        let isForegroundRunning = agent?.isForegroundRunning
            ?? (isActiveScope && activeAgentBusy)
        let isPersonalRouter = (agent?.isPersonalRouter == true)
            || (isActiveScope && isActiveSessionPersonalRouter)
        let supportsServerQueue = host?.supportsServerQueue ?? false
        let wantsSteer = steerOverride ?? (composer.deliveryMode == .steer)

        return OrbitMacComposerLogic.resolvePromptDispatchMode(
            isForegroundRunning: isForegroundRunning,
            isAwaitingPermission: isAwaitingPermission,
            isPersonalRouter: isPersonalRouter,
            supportsServerQueue: supportsServerQueue,
            wantsSteer: wantsSteer
        )
    }

    @discardableResult
    func dispatchPromptRespectingActiveTurnBehavior(
        to scope: OrbitSessionScopeKey,
        prompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge] = [],
        steerOverride: Bool? = nil,
        core: OrbitMobileCore
    ) async throws -> OrbitMacComposerLogic.OrbitPromptDispatchMode {
        let mode = resolvePromptDispatchMode(for: scope, steerOverride: steerOverride)
        switch mode {
        case .enqueueServer:
            _ = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.enqueuePrompt(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    prompt: prompt,
                    displayPrompt: displayPrompt,
                    badges: badges,
                    queueId: nil
                )
            }
            if session != nil {
                await fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                syncDerivedActiveState()
            }
            return .enqueueServer

        case .steer:
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: displayPrompt,
                        badges: badges,
                        behavior: .steer,
                        messageId: UUID().uuidString
                    )
                )
            }
            return .steer

        case .sendIdle, .sendQueueFallback:
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.sendPromptWithBehavior(
                    req: FfiSendPromptWithBehaviorRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        prompt: prompt,
                        displayPrompt: displayPrompt,
                        badges: badges,
                        behavior: .queue,
                        messageId: UUID().uuidString
                    )
                )
            }
            return mode
        }
    }

    // MARK: - Private Command Dispatch & Session Creation Helpers

    private func handleLocalStandaloneSlashCommand(
        command: String,
        arguments: String,
        draftKey: String,
        core: OrbitMobileCore
    ) async -> Bool {
        switch command {
        case "diff":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if activeScope != nil {
                toggleOrOpenInspectorTab(.review)
            } else {
                showToast(OrbitL10n.tr("Select a conversation to view Diff Review"), style: .info)
            }
            return true

        case "files":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if activeScope != nil {
                openInspectorTab(.files)
            } else {
                showToast(OrbitL10n.tr("Select a conversation to browse Files"), style: .info)
            }
            return true

        case "browser":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if activeScope != nil {
                openInspectorTab(.browser)
            } else {
                showToast(OrbitL10n.tr("Select a conversation to open Browser"), style: .info)
            }
            return true

        case "terminal":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            if activeScope != nil {
                openInspectorTab(.terminal)
                startTerminalInActiveWorkspace()
            } else {
                showToast(OrbitL10n.tr("Select a conversation to open Terminal"), style: .info)
            }
            return true

        case "settings":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            requestedSettingsSection = .general
            onOpenSettingsRequested?(.general)
            return true

        case "export":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            openExportTranscriptSheet()
            return true

        case "copy":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            openCopyCodeBlocksSheet()
            return true

        case "new":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            startNewSessionDraft()
            return true

        case "fast":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            let argLower = arguments.lowercased()
            let action: FfiFastModeSlashAction
            if argLower == "on" || argLower == "enable" || argLower == "true" {
                action = .enable
            } else if argLower == "off" || argLower == "disable" || argLower == "false" {
                action = .disable
            } else {
                action = .toggle
            }
            applyFastModeSlashAction(action)
            return true

        case "default", "supervised", "ask":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.default)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.default)), style: .info)
            return true

        case "auto":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.auto)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.auto)), style: .info)
            return true

        case "accept-edits", "accept_edits", "edits":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.acceptEdits)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.acceptEdits)), style: .info)
            return true

        case "bypass", "full", "full-access", "full_access":
            clearSubmittedDraft(draftKey: draftKey, core: core)
            selectComposerMode(.fullAccess)
            showToast(OrbitL10n.fmt("Switched mode to %@", OrbitMacComposerLogic.permissionModeLabel(.fullAccess)), style: .info)
            return true

        case "fork":
            guard activeScope != nil else {
                showToast(OrbitL10n.tr("Select a conversation to fork"), style: .warning)
                return true
            }
            clearSubmittedDraft(draftKey: draftKey, core: core)
            let lowerArgs = arguments.lowercased()
            let wantsWorktree = lowerArgs.contains("worktree")
            forkActiveSession(upToSeq: nil, worktree: wantsWorktree)
            return true

        case "compact":
            await executeCompactCommand(draftKey: draftKey, core: core)
            return true

        case "plan":
            if arguments.isEmpty && richAttachments(forDraftKey: draftKey).isEmpty {
                composer.text = ""
                setComposerSlashDirective(.plan)
                return true
            }
            return false

        default:
            return false
        }
    }

    private func applyFastModeSlashAction(_ action: FfiFastModeSlashAction) {
        guard effectiveComposerSupportsFastMode else {
            showToast(OrbitL10n.tr("Fast Mode is not supported by the active model"), style: .info)
            return
        }
        let nextEnabled: Bool = {
            switch action {
            case .enable: return true
            case .disable: return false
            case .toggle: return !effectiveComposerFastMode
            }
        }()
        setComposerFastMode(nextEnabled)
        showToast(
            nextEnabled ? OrbitL10n.tr("Fast Mode enabled") : OrbitL10n.tr("Fast Mode disabled"),
            style: .info
        )
    }

    private func executeCompactCommand(draftKey: String, core: OrbitMobileCore) async {
        guard let scope = activeScope else {
            showToast(OrbitL10n.tr("Select a conversation to compact"), style: .warning)
            return
        }
        clearSubmittedDraft(draftKey: draftKey, core: core)
        do {
            try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.compactAgentContext(hostId: scope.hostId, agentId: scope.agentId)
            }
            showToast(OrbitL10n.tr("Compacting conversation context…"), style: .success)
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
        }
    }

    private func handleStartGoalFromComposer(
        objective: String,
        draftKey: String,
        core: OrbitMobileCore
    ) async {
        let trimmed = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Enter an objective after /goal"), style: .warning)
            return
        }
        guard let scope = activeScope else {
            showToast(OrbitL10n.tr("Start a conversation before launching an autonomous goal"), style: .warning)
            return
        }
        if let existingGoal = activeGoalForSession(hostId: scope.hostId, agentId: scope.agentId) {
            composerParity.pendingReplaceGoalRequest = OrbitMacReplaceGoalRequest(
                hostId: scope.hostId,
                agentId: scope.agentId,
                currentGoal: existingGoal,
                newObjective: trimmed
            )
            return
        }
        composer.recordSubmittedPrompt("/goal \(trimmed)")
        clearSubmittedDraft(draftKey: draftKey, core: core)
        await startAutonomousGoal(
            hostId: scope.hostId,
            agentId: scope.agentId,
            objective: trimmed,
            verifyCommand: nil,
            maxIterations: 25,
            maxDurationSecs: 3_600,
            criteria: [],
            replaceExisting: false
        )
    }

    private func submitNewDraftSession(
        core: OrbitMobileCore,
        draftKey: String,
        wirePrompt: String,
        displayPrompt: String?,
        badges: [FfiPromptBadge],
        effectiveDirective: OrbitSlashDirectiveKind?
    ) async {
        guard let hostId = activeComposerHostId else {
            showToast(OrbitL10n.tr("Connect or pair a host first"), style: .warning)
            return
        }

        let baseCwd = draftCwd.isEmpty ? "~" : draftCwd
        let normCwd = OrbitProjectMatcher.normalizeProjectPath(baseCwd)
        let inspection = composerParity.gitReposCache["\(hostId)::\(normCwd)"]
            ?? fleet.hostDetailsById[hostId]?.gitReposByCwd[normCwd]
        let sidebarProject = fleet.sidebar?.projects.first(where: { proj in
            proj.hostId == hostId && (
                OrbitProjectMatcher.normalizeProjectPath(proj.primaryCwd) == normCwd
                    || proj.directories.contains(where: { OrbitProjectMatcher.normalizeProjectPath($0) == normCwd })
            )
        })
        let isDirectGit = inspection?.isGitRepo ?? sidebarProject?.isGitRepo ?? false
        let chosenNestedRepo = composerParity.draftWorktreeRepoPath

        var effectiveCwd = baseCwd
        var extraDirs: [String] = []
        var worktreeBranch: String? = nil

        if effectiveDraftUseWorktree && (isDirectGit || chosenNestedRepo != nil) {
            let manualBranch = composerParity.draftWorktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !manualBranch.isEmpty {
                worktreeBranch = manualBranch
            } else {
                let prefix = windowPreferences?.worktreeBranchPrefix ?? "auto"
                let seed = displayPrompt
                    ?? effectiveDirective?.rawValue
                    ?? badges.first?.label
                    ?? "task"
                worktreeBranch = OrbitMacComposerParityLogic.slugifyPrefixedBranch(prefix: prefix, seed: seed)
            }
            if !isDirectGit, let nestedPath = chosenNestedRepo, !nestedPath.isEmpty {
                effectiveCwd = nestedPath
                if baseCwd != "~" && baseCwd != nestedPath {
                    extraDirs.append(baseCwd)
                }
            }
        }

        let provider = draftProvider
        let acpAgentId: String? = provider == .acp ? draftAcpAgentId : nil
        let model = draftModel
        let effort = effectiveComposerEffort
        let fastMode: Bool? = effectiveComposerSupportsFastMode ? effectiveComposerFastMode : nil
        let mode = OrbitMacComposerLogic.normalizePermissionMode(draftMode)
        let workspaceId = composerParity.draftWorkspaceId
        let profileId = composerParity.draftProfileId
        let desktop = session?.desktop

        let req = FfiCreateSessionRequest(
            hostId: hostId,
            cwd: effectiveCwd,
            extraDirs: extraDirs,
            provider: provider,
            acpAgentId: acpAgentId,
            model: model,
            effort: effort,
            fastMode: fastMode,
            mode: mode,
            initialPrompt: wirePrompt,
            initialDisplayPrompt: displayPrompt,
            initialBadges: badges,
            worktreeBranch: worktreeBranch,
            workspaceId: workspaceId,
            handle: nil,
            autoCluster: nil,
            accountSlotId: nil
        )

        let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            if let desktop {
                return desktop.createSessionWithProfile(req: req, profileId: profileId)
            }
            return core.createSession(req: req)
        }
        guard !createdAgentId.isEmpty else {
            showToast(OrbitL10n.tr("Failed to start new session"), style: .error)
            return
        }

        clearSubmittedDraft(draftKey: draftKey, core: core)
        promoteDraftSidePanelScope(hostId: hostId, toAgentId: createdAgentId)
        if composer.activeDraftKey == draftKey {
            selectSession(hostId: hostId, agentId: createdAgentId)
        }
        await fleet.refreshSidebar(core: core)
        if activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: createdAgentId) {
            revealSessionInSidebar(hostId: hostId, agentId: createdAgentId)
        }
    }

    private func clearSubmittedDraft(draftKey: String, core: OrbitMobileCore) {
        if composer.activeDraftKey == draftKey {
            composerParity.activeSlashDirective = nil
        }
        composer.clearDraft(forKey: draftKey, core: core)
        publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
        clearRichAttachments(forDraftKey: draftKey)
        composerParity.dirtyRichAttachmentDraftKeys.remove(draftKey)
    }

    private func resolveWorkspaceFilesForInlineMentions(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        hostId: String?,
        cwd: String,
        core: OrbitMobileCore
    ) async -> [String] {
        let cached = workspaceFiles(hostId: hostId, cwd: cwd)
        let checkDraftPresence = !rawText.isEmpty
        let hasFolderMention = inlineMentions.contains { mention in
            guard mention.kind.lowercased() == "folder", !mention.token.isEmpty else { return false }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                return false
            }
            return true
        }
        guard hasFolderMention, cached.isEmpty else { return cached }
        let normCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty,
              !normCwd.isEmpty,
              normCwd != "~" else {
            return cached
        }

        var fetched: [String] = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            let direct = core.workspaceFiles(hostId: hid, cwd: normCwd)
            if !direct.isEmpty { return direct }
            core.fetchWorkspaceFiles(hostId: hid, cwd: normCwd)
            return []
        }
        if fetched.isEmpty {
            for _ in 0..<10 {
                guard !Task.isCancelled, session != nil else { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
                let polled = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.workspaceFiles(hostId: hid, cwd: normCwd)
                }
                if !polled.isEmpty {
                    fetched = polled
                    break
                }
            }
        }
        if !fetched.isEmpty, session != nil {
            let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: normCwd)
            workbench.workspaceFilesByKey[key] = fetched
            workbench.workspaceFilesPhaseByKey[key] = .loaded
            let activeNorm = OrbitMacWorkbenchDomainStore.normalizeCwd(activeCwd)
            if activeComposerHostId == hid && activeNorm == normCwd && activeWorkspaceFiles != fetched {
                activeWorkspaceFiles = fetched
            }
            return fetched
        }
        return cached
    }

    private func resolveTerminalOutputForInlineMentions(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        hostId: String?,
        core: OrbitMobileCore
    ) async -> String? {
        let checkDraftPresence = !rawText.isEmpty
        let hasTerminalMention = inlineMentions.contains { mention in
            let kind = mention.kind.lowercased()
            guard (kind == "terminal" || kind == "terminal_output"), !mention.token.isEmpty else {
                return false
            }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                return false
            }
            return true
        }
        guard hasTerminalMention,
              let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hid.isEmpty else {
            return nil
        }

        let desktop = session?.desktop
        let activeTermId = ui.activeTerminalIdByHost[hid]
            ?? fleet.hostDetailsById[hid]?.activeTerminalId
        let detailActiveSlot = fleet.hostDetailsById[hid]?.activeTerminalSlot ?? 0

        return await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            var targetSlot: UInt8 = detailActiveSlot > 0 ? detailActiveSlot : 1
            if let termId = activeTermId, !termId.isEmpty {
                if termId.hasPrefix("slot-"),
                   let parsed = UInt8(termId.dropFirst(5)),
                   parsed > 0 {
                    targetSlot = parsed
                } else if let desktop {
                    if let ensured = try? desktop.ensureTerminalSlot(hostId: hid, terminalId: termId),
                       ensured > 0 {
                        targetSlot = ensured
                    }
                }
            }

            let screen = core.terminalScreenSlot(hostId: hid, slot: targetSlot)
                ?? core.terminalScreen(hostId: hid)
            var lines: [String] = []
            if let screen {
                if !screen.scrollbackLines.isEmpty {
                    lines.append(contentsOf: screen.scrollbackLines)
                } else {
                    let fallbackScrollback = core.terminalScrollback(hostId: hid)
                    if !fallbackScrollback.isEmpty {
                        lines.append(contentsOf: fallbackScrollback)
                    }
                }
                var visibleRows = screen.rowsData.map { row -> String in
                    let joined = row.spans.map(\.text).joined()
                    var end = joined.endIndex
                    while end > joined.startIndex {
                        let prev = joined.index(before: end)
                        if joined[prev] == " " || joined[prev] == "\t" {
                            end = prev
                        } else {
                            break
                        }
                    }
                    return String(joined[..<end])
                }
                while let last = visibleRows.last, last.isEmpty {
                    visibleRows.removeLast()
                }
                lines.append(contentsOf: visibleRows)
            } else {
                lines = core.terminalScrollback(hostId: hid)
            }

            while let first = lines.first, first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.removeFirst()
            }
            while let last = lines.last, last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.removeLast()
            }
            guard !lines.isEmpty else { return nil }
            let bounded = lines.suffix(200)
            return bounded.joined(separator: "\n")
        }
    }

    private struct MappedComposeInputs {
        var contexts: [FfiComposerContextInput] = []
        var quotes: [FfiComposerQuoteInput] = []
        var pastes: [FfiComposerPasteInput] = []
        var skillSlugs: [String] = []
        var skillBadges: [FfiPromptBadge] = []
    }

    private func buildComposeInputs(
        from attachments: [OrbitMacRichAttachment],
        inlineMentions: [OrbitComposerInlineMentionRecord] = [],
        rawText: String = "",
        workspaceFiles: [String]? = nil,
        terminalOutput: String? = nil
    ) -> MappedComposeInputs {
        var out = MappedComposeInputs()
        for item in attachments {
            switch item.kind {
            case .file:
                guard let path = item.referencePath, !path.isEmpty else { continue }
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                if OrbitMacComposerParityLogic.pdfExtensions.contains(ext) {
                    out.contexts.append(.pdf(path: path, filename: item.displayName))
                } else if OrbitMacComposerParityLogic.audioExtensions.contains(ext) {
                    out.contexts.append(.audio(path: path, filename: item.displayName))
                } else if OrbitMacComposerParityLogic.videoExtensions.contains(ext) {
                    out.contexts.append(.video(path: path, filename: item.displayName))
                } else if item.wasStagedToHost {
                    out.contexts.append(.stagedFile(path: path, filename: item.displayName))
                } else {
                    out.contexts.append(.workspaceFile(path: path))
                }

            case .image:
                guard let path = item.referencePath, !path.isEmpty else { continue }
                out.contexts.append(.image(path: path, filename: item.displayName))

            case let .largePaste(content, _, _):
                out.pastes.append(
                    FfiComposerPasteInput(
                        label: item.displayName,
                        filename: nil,
                        content: content
                    )
                )

            case let .diffQuote(path, lineRange, snippet):
                out.quotes.append(
                    FfiComposerQuoteInput(
                        path: path,
                        lineNumber: OrbitMacComposerParityLogic.parseLineNumber(from: lineRange),
                        code: snippet
                    )
                )

            case let .pdfCitation(path, page):
                let name = "\(OrbitPathLogic.basename(path)) (p.\(page))"
                out.contexts.append(.pdf(path: path, filename: name))

            case let .mediaTimestamp(path, timestamp):
                let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
                let label = "\(OrbitPathLogic.basename(path)) @ \(timestamp)"
                if OrbitMacComposerParityLogic.audioExtensions.contains(ext) {
                    out.contexts.append(.audio(path: path, filename: label))
                } else {
                    out.contexts.append(.video(path: path, filename: label))
                }

            case let .skill(name):
                let cleanSlug = OrbitSlashCommandLogic.normalizeDirectiveLabel(name)
                if !cleanSlug.isEmpty, !out.skillSlugs.contains(cleanSlug) {
                    out.skillSlugs.append(cleanSlug)
                    out.skillBadges.append(
                        FfiPromptBadge(kind: "skill", label: "/\(cleanSlug)", path: item.referencePath)
                    )
                }

            case let .domElement(selector, summary):
                out.contexts.append(
                    .domElement(
                        selector: selector,
                        tag: "",
                        textPreview: summary,
                        attributes: [:],
                        computedBox: nil,
                        outerHtmlExcerpt: "",
                        pageUrl: item.referencePath ?? ""
                    )
                )

            case let .symbolMention(token, path, line):
                let cleanName = token.hasPrefix("@") ? String(token.dropFirst()) : token
                let lineNum = UInt32(max(1, line))
                out.contexts.append(
                    .codeSymbol(
                        name: cleanName,
                        symbolKind: "symbol",
                        path: path,
                        startLine: lineNum,
                        endLine: lineNum,
                        signature: nil,
                        container: nil,
                        language: "",
                        snippet: nil
                    )
                )
            }
        }

        appendInlineMentionComposeInputs(
            inlineMentions,
            rawText: rawText,
            workspaceFiles: workspaceFiles ?? activeWorkspaceFiles,
            terminalOutput: terminalOutput,
            into: &out
        )
        return out
    }

    private func appendInlineMentionComposeInputs(
        _ inlineMentions: [OrbitComposerInlineMentionRecord],
        rawText: String,
        workspaceFiles: [String],
        terminalOutput: String?,
        into out: inout MappedComposeInputs
    ) {
        guard !inlineMentions.isEmpty else { return }
        let checkDraftPresence = !rawText.isEmpty

        func appendUniqueContext(_ context: FfiComposerContextInput) {
            if !out.contexts.contains(context) {
                out.contexts.append(context)
            }
        }

        for mention in inlineMentions {
            guard !mention.token.isEmpty else { continue }
            if checkDraftPresence,
               !OrbitSymbolMentionsLogic.containsInlineMentionToken(draft: rawText, token: mention.token) {
                continue
            }

            switch mention.kind.lowercased() {
            case "code_symbol":
                let cleanName = (mention.symbolName?.isEmpty == false ? mention.symbolName : nil)
                    ?? (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? Self.stripInlineMentionDecorations(mention.token)
                let cleanPath = Self.cleanInlineMentionPath(mention.path ?? "")
                guard !cleanName.isEmpty || !cleanPath.isEmpty else { continue }
                let startLine = UInt32(max(1, mention.startLine ?? 1))
                let endLine = UInt32(max(Int(startLine), mention.endLine ?? Int(startLine)))
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .codeSymbol(eName, _, ePath, eStart, _, _, _, _, _) = existing {
                        return eName == cleanName && ePath == cleanPath && eStart == startLine
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .codeSymbol(
                            name: cleanName,
                            symbolKind: (mention.symbolKind?.isEmpty == false ? mention.symbolKind : nil) ?? "symbol",
                            path: cleanPath,
                            startLine: startLine,
                            endLine: endLine,
                            signature: mention.symbolSignature,
                            container: mention.symbolContainer,
                            language: mention.language ?? "",
                            snippet: nil
                        )
                    )
                }

            case "folder":
                var folderPath = Self.cleanInlineMentionPath(mention.path ?? mention.token)
                if folderPath.lowercased().hasPrefix("folder:") {
                    folderPath = String(folderPath.dropFirst(7))
                }
                folderPath = folderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                guard !folderPath.isEmpty else { continue }
                let matchedFiles = workspaceFiles.filter { file in
                    file == folderPath || file.hasPrefix("\(folderPath)/")
                }
                let treeSummary: String? = matchedFiles.isEmpty
                    ? nil
                    : matchedFiles.prefix(80).joined(separator: "\n")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .workspaceFolder(ePath, _, _) = existing {
                        return ePath == folderPath
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .workspaceFolder(
                            path: folderPath,
                            fileCount: UInt32(clamping: matchedFiles.count),
                            treeSummary: treeSummary
                        )
                    )
                }

            case "git_diff", "git_staged_diff", "staged":
                let isStaged = mention.kind.lowercased() == "git_staged_diff"
                    || mention.kind.lowercased() == "staged"
                    || mention.staged == true
                let label = (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? (isStaged ? "Staged Diff" : "Working Tree Diff")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .gitDiff(eStaged, _, _) = existing {
                        return eStaged == isStaged
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.gitDiff(staged: isStaged, label: label, diffText: nil))
                }

            case "terminal_output", "terminal":
                let label = (mention.label?.isEmpty == false ? mention.label : nil) ?? "Terminal Output"
                let trimmedLive = terminalOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
                let storedTitle = mention.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackStored: String? = {
                    guard let s = storedTitle,
                          !s.isEmpty,
                          s.caseInsensitiveCompare("Recent active terminal output") != .orderedSame else {
                        return nil
                    }
                    return s
                }()
                let content = (trimmedLive?.isEmpty == false ? trimmedLive : nil)
                    ?? fallbackStored
                    ?? "(Terminal buffer is empty)"
                let alreadyPresent = out.contexts.contains { existing in
                    if case .terminalOutput = existing { return true }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.terminalOutput(label: label, content: content))
                }

            case "pr":
                let prNumber = mention.number
                    ?? Self.extractFirstPositiveInt(from: mention.token)
                    ?? Self.extractFirstPositiveInt(from: mention.label ?? "")
                    ?? 0
                let prTitle = (mention.title?.isEmpty == false ? mention.title : nil)
                    ?? (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? "Pull Request"
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .pullRequest(eNum, _, _, _, _, _, _) = existing {
                        return eNum == UInt32(max(0, prNumber))
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(
                        .pullRequest(
                            number: UInt32(max(0, prNumber)),
                            title: prTitle,
                            url: mention.url,
                            state: nil,
                            headRef: nil,
                            baseRef: nil,
                            summary: mention.title
                        )
                    )
                }

            case "web":
                var rawUrl = (mention.url?.isEmpty == false ? mention.url : nil)
                    ?? Self.cleanInlineMentionPath(mention.path ?? mention.token)
                if rawUrl.lowercased().hasPrefix("web:") {
                    rawUrl = String(rawUrl.dropFirst(4))
                }
                let trimmedUrl = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                guard Self.isAllowedDirectRemoteMediaURL(trimmedUrl) != nil else { continue }
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .webUrl(eUrl, _) = existing {
                        return eUrl == trimmedUrl
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.webUrl(url: trimmedUrl, label: mention.label))
                }

            case "workspace_peer", "subagent":
                let rawHandle = Self.stripInlineMentionDecorations(mention.token)
                let cleanHandle = rawHandle.lowercased().hasPrefix("subagent:")
                    ? String(rawHandle.dropFirst(9))
                    : rawHandle
                guard !cleanHandle.isEmpty else { continue }
                let summary = [mention.label, mention.title]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " — ")
                let alreadyPresent = out.contexts.contains { existing in
                    if case let .workspacePeer(eHandle, _) = existing {
                        return eHandle == cleanHandle
                    }
                    return false
                }
                if !alreadyPresent {
                    out.contexts.append(.workspacePeer(handle: cleanHandle, summary: summary))
                }

            case "artifact":
                let rawRef = Self.stripInlineMentionDecorations(mention.token)
                let artifactId = rawRef.lowercased().hasPrefix("artifact:")
                    ? String(rawRef.dropFirst(9))
                    : rawRef
                let label = (mention.label?.isEmpty == false ? mention.label : nil)
                    ?? (artifactId.isEmpty ? "Artifact" : "Artifact \(artifactId)")
                let detail = [
                    artifactId.isEmpty ? nil : "Artifact ID: \(artifactId)",
                    mention.title?.isEmpty == false ? mention.title : nil,
                    mention.path?.isEmpty == false ? "Path: \(mention.path ?? "")" : nil,
                ]
                .compactMap { $0 }
                .joined(separator: "\n")
                appendUniqueContext(
                    .assistantQuote(
                        label: "Artifact: \(label)",
                        content: detail.isEmpty ? label : detail
                    )
                )

            case "skill":
                let rawSkill = Self.stripInlineMentionDecorations(mention.token)
                let slugSource = rawSkill.lowercased().hasPrefix("skill:")
                    ? String(rawSkill.dropFirst(6))
                    : rawSkill
                let cleanSlug = OrbitSlashCommandLogic.normalizeDirectiveLabel(slugSource)
                if !cleanSlug.isEmpty, !out.skillSlugs.contains(cleanSlug) {
                    out.skillSlugs.append(cleanSlug)
                    out.skillBadges.append(
                        FfiPromptBadge(kind: "skill", label: "/\(cleanSlug)", path: mention.path)
                    )
                }

            default:
                // Covers `"file"`, `"path_rule"`, and any workspace-path mention.
                let cleanPath = Self.cleanInlineMentionPath(mention.path ?? mention.token)
                guard !cleanPath.isEmpty else { continue }
                let alreadyPresent = out.contexts.contains { existing in
                    switch existing {
                    case let .workspaceFile(ePath), let .stagedFile(ePath, _):
                        return ePath == cleanPath
                    default:
                        return false
                    }
                }
                if !alreadyPresent {
                    out.contexts.append(.workspaceFile(path: cleanPath))
                }
            }
        }
    }

    private static func stripInlineMentionDecorations(_ token: String) -> String {
        var value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") {
            value = String(value.dropFirst())
        }
        if value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanInlineMentionPath(_ raw: String) -> String {
        stripInlineMentionDecorations(raw)
    }

    private static func extractFirstPositiveInt(from raw: String) -> Int? {
        let digits = raw
            .drop(while: { !$0.isNumber })
            .prefix(while: { $0.isNumber })
        guard !digits.isEmpty, let value = Int(digits), value > 0 else { return nil }
        return value
    }
}
