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

// MARK: - Immutable Pre-`await` Submission Target (`P2-STATE-01`)

public struct DraftSubmissionSnapshot: Equatable, Sendable {
    public let hostId: String?
    public let cwd: String
    public let workspaceId: String?
    public let provider: FfiProviderKind
    public let acpAgentId: String?
    public let model: String?
    public let effort: FfiReasoningEffort?
    public let fastMode: Bool?
    public let mode: FfiSessionMode
    public let profileId: String?
    public let useWorktree: Bool
    public let worktreeBranch: String
    public let worktreeRepoPath: String?
    public let worktreeBranchPrefix: String
    public let isDirectGit: Bool
    public let draftKey: String
    public let accountSlotId: String?

    public init(
        hostId: String?,
        cwd: String,
        workspaceId: String?,
        provider: FfiProviderKind,
        acpAgentId: String?,
        model: String?,
        effort: FfiReasoningEffort?,
        fastMode: Bool?,
        mode: FfiSessionMode,
        profileId: String?,
        useWorktree: Bool,
        worktreeBranch: String,
        worktreeRepoPath: String?,
        worktreeBranchPrefix: String,
        isDirectGit: Bool,
        draftKey: String,
        accountSlotId: String? = nil
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.workspaceId = workspaceId
        self.provider = provider
        self.acpAgentId = acpAgentId
        self.model = model
        self.effort = effort
        self.fastMode = fastMode
        self.mode = mode
        self.profileId = profileId
        self.useWorktree = useWorktree
        self.worktreeBranch = worktreeBranch
        self.worktreeRepoPath = worktreeRepoPath
        self.worktreeBranchPrefix = worktreeBranchPrefix
        self.isDirectGit = isDirectGit
        self.draftKey = draftKey
        self.accountSlotId = accountSlotId
    }
}

public enum SubmissionTarget: Equatable, Sendable {
    case newDraft(DraftSubmissionSnapshot)
    case existingSession(
        scope: OrbitSessionScopeKey,
        cwd: String,
        draftKey: String,
        provider: FfiProviderKind,
        isBusy: Bool,
        isAwaitingDecision: Bool,
        isPersonalRouter: Bool,
        supportsServerQueue: Bool,
        deliveryBehavior: FfiActiveTurnSendBehavior
    )

    public var hostId: String? {
        switch self {
        case let .newDraft(snap): return snap.hostId
        case let .existingSession(scope, _, _, _, _, _, _, _, _): return scope.hostId
        }
    }

    public var cwd: String {
        switch self {
        case let .newDraft(snap): return snap.cwd
        case let .existingSession(_, cwd, _, _, _, _, _, _, _): return cwd
        }
    }

    public var draftKey: String {
        switch self {
        case let .newDraft(snap): return snap.draftKey
        case let .existingSession(_, _, draftKey, _, _, _, _, _, _): return draftKey
        }
    }

    public var provider: FfiProviderKind {
        switch self {
        case let .newDraft(snap): return snap.provider
        case let .existingSession(_, _, _, provider, _, _, _, _, _): return provider
        }
    }

    public var existingScope: OrbitSessionScopeKey? {
        switch self {
        case .newDraft: return nil
        case let .existingSession(scope, _, _, _, _, _, _, _, _): return scope
        }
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

// MARK: - Stored Observable Composer Parity Sub-Store (`OrbitMacAppStore.composerParity`)

@MainActor
@Observable
public final class OrbitMacComposerParityState {
    public var richAttachmentsByDraftKey: [String: [OrbitMacRichAttachment]] = [:]
    public var draftWorkspaceId: String? = nil
    public var draftProfileId: String? = nil
    public var draftUseWorktreeOverride: Bool? = nil
    public var draftWorktreeBranch: String = ""
    public var draftWorktreeRepoPath: String? = nil
    /// Ephemeral per-draft account overrides (`"<hostId>::<providerSlug>" -> slotId`) that do not
    /// mutate host defaults or project pins.
    public var draftAccountSlotsByKey: [String: String] = [:]
    /// Passive fallback account-slots snapshots fetched before `FfiHostDetail` delivers one.
    public var fallbackAccountSlotsByHost: [String: OrbitAccountSlotsSnapshot] = [:]
    public var gitReposCache: [String: FfiGitReposInspection] = [:]
    public var pendingReplaceGoalRequest: OrbitMacReplaceGoalRequest? = nil
    public var managedSkillsByScopeKey: [String: [FfiManagedSkillRecord]] = [:]
    public var profilesByHost: [String: [OrbitMacAgentProfileSummary]] = [:]
    public var acpAgentsByHost: [String: [FfiAcpAgentAvailability]] = [:]
    public var inFlightSubmitKeys: Set<String> = []
    public var activeSlashDirective: OrbitSlashDirectiveKind? = nil

    @ObservationIgnored
    public var planShelfCache = OrbitPlanShelfCache()
    @ObservationIgnored
    public var goalShelfCache = OrbitGoalShelfCache()

    @ObservationIgnored
    var draftEpochByKey: [String: UInt64] = [:]
    @ObservationIgnored
    var inFlightGitInspectionKeys: Set<String> = []
    @ObservationIgnored
    var failedUploadSourceURLById: [String: URL] = [:]
    @ObservationIgnored
    var dirtyRichAttachmentDraftKeys: Set<String> = []
    @ObservationIgnored
    var typedAccountSlotsCacheByHost: [String: (ffi: FfiAccountSlotsSnapshot, snapshot: OrbitAccountSlotsSnapshot)] = [:]
    @ObservationIgnored
    var decodedAccountSlotsCacheByHost: [String: (json: String, snapshot: OrbitAccountSlotsSnapshot)] = [:]
    @ObservationIgnored
    var inFlightAccountSlotsFetchHosts: Set<String> = []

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
        var retainedAttachmentIds = Set<String>()
        for list in trimmed.values {
            for item in list {
                retainedAttachmentIds.insert(item.id)
            }
        }
        if !failedUploadSourceURLById.isEmpty {
            failedUploadSourceURLById = failedUploadSourceURLById.filter { retainedAttachmentIds.contains($0.key) }
        }
        gitReposCache.removeAll()
        if managedSkillsByScopeKey.count > 16 {
            managedSkillsByScopeKey.removeAll()
        }
    }

    public func pruneRemovedHosts(keeping liveHostIds: Set<String>) {
        func belongsToLiveHostDraftKey(_ key: String) -> Bool {
            guard !liveHostIds.isEmpty else { return false }
            if key.hasPrefix("draft::") {
                return liveHostIds.contains(String(key.dropFirst("draft::".count)))
            }
            guard let sep = key.range(of: "::") else { return false }
            return liveHostIds.contains(String(key[..<sep.lowerBound]))
        }
        func belongsToLiveHostScoped(_ key: String) -> Bool {
            guard !liveHostIds.isEmpty, let sep = key.range(of: "::") else { return false }
            return liveHostIds.contains(String(key[..<sep.lowerBound]))
        }

        if acpAgentsByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            acpAgentsByHost = acpAgentsByHost.filter { liveHostIds.contains($0.key) }
        }
        if draftAccountSlotsByKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            draftAccountSlotsByKey = draftAccountSlotsByKey.filter { belongsToLiveHostScoped($0.key) }
        }
        if fallbackAccountSlotsByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            fallbackAccountSlotsByHost = fallbackAccountSlotsByHost.filter { liveHostIds.contains($0.key) }
        }
        if typedAccountSlotsCacheByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            typedAccountSlotsCacheByHost = typedAccountSlotsCacheByHost.filter { liveHostIds.contains($0.key) }
        }
        if decodedAccountSlotsCacheByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            decodedAccountSlotsCacheByHost = decodedAccountSlotsCacheByHost.filter { liveHostIds.contains($0.key) }
        }
        inFlightAccountSlotsFetchHosts = inFlightAccountSlotsFetchHosts.filter { liveHostIds.contains($0) }
        if profilesByHost.keys.contains(where: { !liveHostIds.contains($0) }) {
            profilesByHost = profilesByHost.filter { liveHostIds.contains($0.key) }
        }
        if richAttachmentsByDraftKey.keys.contains(where: { !belongsToLiveHostDraftKey($0) }) {
            var evictedIds = Set<String>()
            richAttachmentsByDraftKey = richAttachmentsByDraftKey.filter { key, list in
                let keep = belongsToLiveHostDraftKey(key)
                if !keep {
                    for item in list { evictedIds.insert(item.id) }
                }
                return keep
            }
            for id in evictedIds {
                failedUploadSourceURLById.removeValue(forKey: id)
            }
        }
        if dirtyRichAttachmentDraftKeys.contains(where: { !belongsToLiveHostDraftKey($0) }) {
            dirtyRichAttachmentDraftKeys = dirtyRichAttachmentDraftKeys.filter { belongsToLiveHostDraftKey($0) }
        }
        if draftEpochByKey.keys.contains(where: { !belongsToLiveHostDraftKey($0) }) {
            draftEpochByKey = draftEpochByKey.filter { belongsToLiveHostDraftKey($0.key) }
        }
        if inFlightSubmitKeys.contains(where: { !belongsToLiveHostDraftKey($0) }) {
            inFlightSubmitKeys = inFlightSubmitKeys.filter { belongsToLiveHostDraftKey($0) }
        }
        if gitReposCache.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            gitReposCache = gitReposCache.filter { belongsToLiveHostScoped($0.key) }
        }
        if inFlightGitInspectionKeys.contains(where: { !belongsToLiveHostScoped($0) }) {
            inFlightGitInspectionKeys = inFlightGitInspectionKeys.filter { belongsToLiveHostScoped($0) }
        }
        if managedSkillsByScopeKey.keys.contains(where: { !belongsToLiveHostScoped($0) }) {
            managedSkillsByScopeKey = managedSkillsByScopeKey.filter { belongsToLiveHostScoped($0.key) }
        }
        if let pending = pendingReplaceGoalRequest, !liveHostIds.contains(pending.hostId) {
            pendingReplaceGoalRequest = nil
        }
        if liveHostIds.isEmpty {
            failedUploadSourceURLById.removeAll()
        }
    }

    public func resetAll() {
        richAttachmentsByDraftKey.removeAll()
        draftWorkspaceId = nil
        draftProfileId = nil
        draftUseWorktreeOverride = nil
        draftWorktreeBranch = ""
        draftWorktreeRepoPath = nil
        draftAccountSlotsByKey.removeAll()
        fallbackAccountSlotsByHost.removeAll()
        typedAccountSlotsCacheByHost.removeAll()
        decodedAccountSlotsCacheByHost.removeAll()
        inFlightAccountSlotsFetchHosts.removeAll()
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
