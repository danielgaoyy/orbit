import AppKit
import Observation
import OrbitAppleDesign
import SwiftUI

// MARK: - Bounded 32-Entry LRU Draft Cache for Editable Plan Approvals

@MainActor
public final class OrbitPlanDraftCache {
    public struct Entry: Equatable, Sendable {
        public enum TabMode: String, CaseIterable, Equatable, Hashable, Sendable {
            case preview
            case edit
        }

        public var markdown: String
        public var feedback: String
        public var tabMode: TabMode
        public var isFeedbackOpen: Bool
        public var isExpanded: Bool

        public init(
            markdown: String,
            feedback: String = "",
            tabMode: TabMode = .preview,
            isFeedbackOpen: Bool = false,
            isExpanded: Bool = false
        ) {
            self.markdown = markdown
            self.feedback = feedback
            self.tabMode = tabMode
            self.isFeedbackOpen = isFeedbackOpen
            self.isExpanded = isExpanded
        }
    }

    public static let shared = OrbitPlanDraftCache(maxEntries: 32)

    public let maxEntries: Int
    private var order: [String] = []
    private var entries: [String: Entry] = [:]

    public init(maxEntries: Int = 32) {
        self.maxEntries = max(1, maxEntries)
    }

    public var count: Int { entries.count }

    public func entry(for requestId: String) -> Entry? {
        guard !requestId.isEmpty, let existing = entries[requestId] else { return nil }
        touch(requestId)
        return existing
    }

    public func save(_ entry: Entry, for requestId: String) {
        guard !requestId.isEmpty else { return }
        entries[requestId] = entry
        touch(requestId)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    public func remove(for requestId: String) {
        entries.removeValue(forKey: requestId)
        if let idx = order.firstIndex(of: requestId) {
            order.remove(at: idx)
        }
    }

    public func clear() {
        order.removeAll()
        entries.removeAll()
    }

    private func touch(_ key: String) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }
}

// MARK: - Editable Plan Approval Card (Preview | Edit Segmented Mode, 32-Entry LRU Cache, Allowed Prompts, Feedback)

public struct OrbitMacEditablePlanApprovalCard: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let requestId: String
    public let title: String
    public let planPayload: FfiPlanApprovalPayload
    public let allowedDecisions: [String]
    public let hostId: String
    public let agentId: String
    var externalShortcutState: OrbitDecisionShortcutState? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var draft: OrbitPlanDraftCache.Entry
    @State private var parsedPreviewBlocks: [FfiRichBlock]?
    @State private var parsedPreviewMarkdown: String?
    @State private var parsedPreviewRevision: UInt64 = 1
    @State private var submittingAction: String?
    @State private var markdownRouter: OrbitMacStageActionRouter
    @State private var standaloneShortcutState = OrbitDecisionShortcutState()
    @State private var standaloneShortcutMonitor = OrbitDecisionShortcutMonitorHolder()

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        requestId: String,
        title: String,
        planPayload: FfiPlanApprovalPayload,
        allowedDecisions: [String],
        hostId: String,
        agentId: String
    ) {
        self.init(
            store: store,
            preferences: preferences,
            requestId: requestId,
            title: title,
            planPayload: planPayload,
            allowedDecisions: allowedDecisions,
            hostId: hostId,
            agentId: agentId,
            externalShortcutState: nil
        )
    }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        requestId: String,
        title: String,
        planPayload: FfiPlanApprovalPayload,
        allowedDecisions: [String],
        hostId: String,
        agentId: String,
        externalShortcutState: OrbitDecisionShortcutState?
    ) {
        self.store = store
        self.preferences = preferences
        self.requestId = requestId
        self.title = title
        self.planPayload = planPayload
        self.allowedDecisions = allowedDecisions
        self.hostId = hostId
        self.agentId = agentId
        self.externalShortcutState = externalShortcutState

        let cacheKey = Self.draftCacheKey(hostId: hostId, agentId: agentId, requestId: requestId)
        let cached = OrbitPlanDraftCache.shared.entry(for: cacheKey)
        _draft = State(initialValue: cached ?? OrbitPlanDraftCache.Entry(markdown: planPayload.planMarkdown))
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        _markdownRouter = State(initialValue: OrbitMacStageActionRouter(
            onOpenLink: { [weak store] target in
                guard let store else { return }
                let scopedCwd = store.stagePool.existingStoreUntracked(for: targetScope)?.agentCard?.cwd
                let resolvedCwd = (scopedCwd?.isEmpty == false) ? scopedCwd : store.activeCwd
                store.openStageLink(target, in: targetScope, cwd: resolvedCwd)
            },
            onOpenMedia: { [weak store] pathOrUrl, alt, mediaKind in
                store?.openMediaPreview(pathOrUrl: pathOrUrl, alt: alt, mediaKind: mediaKind)
            },
            onResolveMediaURL: { [weak store] pathOrUrl in
                await store?.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            },
            store: store
        ))
    }

    private static func draftCacheKey(hostId: String, agentId: String, requestId: String) -> String {
        "\(hostId)::\(agentId)::\(requestId)"
    }

    private var draftCacheKey: String {
        Self.draftCacheKey(hostId: hostId, agentId: agentId, requestId: requestId)
    }

    private var normalizedOriginalMarkdown: String {
        planPayload.planMarkdown.replacingOccurrences(of: "\r\n", with: "\n")
    }

    private func computeIsModified() -> Bool {
        let currentNorm = draft.markdown.replacingOccurrences(of: "\r\n", with: "\n")
        return currentNorm.trimmingCharacters(in: .whitespacesAndNewlines)
            != normalizedOriginalMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var headerTitle: String {
        OrbitSubagentTreeLogic.resolvePlanReviewHeaderTitle(
            planTitle: planPayload.planTitle,
            title: title,
            fallbackTitle: OrbitL10n.tr("Implementation Plan")
        )
    }

    private var sessionCwd: String {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let cwd = store.stagePool.existingStoreUntracked(for: scope)?.agentCard?.cwd, !cwd.isEmpty {
            return cwd
        }
        return store.activeCwd
    }

    private var relativePlanFilePath: String? {
        guard let raw = planPayload.planFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let rel = OrbitMacStageLogic.stripWorkspacePrefix(raw, cwd: sessionCwd)
        return rel.isEmpty ? raw : rel
    }

    private var preParsedUnmodifiedBlocks: [FfiRichBlock] {
        let scope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        if let pending = store.stagePool.existingStoreUntracked(for: scope)?.pendingPlanApproval,
           pending.requestId == requestId,
           !pending.blocks.isEmpty {
            return pending.blocks
        }
        return []
    }

    private var contentHeight: CGFloat {
        draft.isExpanded ? 460 : 240
    }

    private func allowDecisionToken(isModified: Bool) -> String {
        let allowMatch = allowedDecisions.first { raw in
            let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return norm == "allow" || norm == "allow_once" || norm == "accept" || norm == "approve"
        }
        if isModified {
            return "approve_with_edits"
        }
        return allowMatch ?? "approve_and_build"
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isBusy = submittingAction != nil
        let modified = computeIsModified()
        let canSendRevision = !draft.feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || modified
        let activeBlocks = modified ? (parsedPreviewBlocks ?? []) : (preParsedUnmodifiedBlocks.isEmpty ? (parsedPreviewBlocks ?? []) : preParsedUnmodifiedBlocks)
        let editorFontSize = round(preferences.codeFontSize)

        let _ = bindPlanShortcuts(isBusy: isBusy, modified: modified)

        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack(spacing: 8) {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 7, height: 7)

                OrbitLucideIcon(.scrollText, size: 14)
                    .foregroundStyle(palette.accentSky)

                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if modified {
                    Text(OrbitL10n.tr("Modified"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.warning.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 8)

                if let relPath = relativePlanFilePath, let fullPath = planPayload.planFilePath {
                    Button {
                        store.openStageLink(
                            fullPath,
                            in: OrbitSessionScopeKey(hostId: hostId, agentId: agentId),
                            cwd: sessionCwd
                        )
                    } label: {
                        HStack(spacing: 4) {
                            OrbitLucideIcon(.fileText, size: 12)
                            Text(relPath)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            OrbitLucideIcon(.arrowUpRight, size: 10)
                                .opacity(0.75)
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: 190)
                    .help(OrbitL10n.tr("Open plan file in File Viewer"))
                }

                Picker("", selection: $draft.tabMode) {
                    Text(OrbitL10n.tr("Preview")).tag(OrbitPlanDraftCache.Entry.TabMode.preview)
                    Text(OrbitL10n.tr("Edit")).tag(OrbitPlanDraftCache.Entry.TabMode.edit)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 128)
                .disabled(isBusy)

                if modified {
                    Button {
                        draft.markdown = planPayload.planMarkdown
                    } label: {
                        OrbitLucideIcon(.rotateCw, size: 12)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.fgSecondary)
                    .disabled(isBusy)
                    .help(OrbitL10n.tr("Reset edits to original plan"))
                }

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        draft.isExpanded.toggle()
                    }
                } label: {
                    OrbitLucideIcon(draft.isExpanded ? .minimize2 : .maximize2, size: 12)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(palette.fgSecondary)
                .disabled(isBusy)
                .help(draft.isExpanded ? OrbitL10n.tr("Collapse plan height") : OrbitL10n.tr("Expand plan height"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // Optional summary callout
            if let summary = planPayload.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
               !summary.isEmpty,
               summary != planPayload.planMarkdown.trimmingCharacters(in: .whitespacesAndNewlines) {
                OrbitMacHairline()
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.top, 2)
                    Text(summary)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill.opacity(0.5))
            }

            OrbitMacHairline()

            // Plan body: Preview or Edit
            if draft.tabMode == .preview {
                OrbitMacBoundedScrollBox(maxHeight: contentHeight) {
                    Group {
                        if draft.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(OrbitL10n.tr("Empty plan content"))
                                .font(.system(size: 13))
                                .foregroundStyle(palette.fgMuted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            let resolvedFallback = activeBlocks.isEmpty
                                ? draft.markdown
                                : (OrbitMacStageMarkdownView.containsInlineDirectiveOpenTag(draft.markdown) ? draft.markdown : "")
                            let blocksMatchCurrentMarkdown = (!modified && !preParsedUnmodifiedBlocks.isEmpty)
                                || parsedPreviewMarkdown == draft.markdown
                            let resolvedContentVersion: UInt64? = (!activeBlocks.isEmpty && blocksMatchCurrentMarkdown)
                                ? OrbitMacStageMarkdownView.stableContentVersion(
                                    scopeKey: "plan-approval::\(hostId)::\(agentId)::\(requestId)",
                                    seq: 0,
                                    text: draft.markdown,
                                    blockCount: activeBlocks.count
                                )
                                : nil
                            OrbitMacStageMarkdownView(
                                blocks: activeBlocks,
                                fallbackText: resolvedFallback,
                                density: preferences.density,
                                compact: true,
                                preferLightweightTables: activeBlocks.count > 8,
                                contentVersion: resolvedContentVersion,
                                router: markdownRouter
                            )
                            .equatable()
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            } else {
                TextEditor(text: $draft.markdown)
                    .font(.system(size: editorFontSize, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 150, maxHeight: contentHeight)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .disabled(isBusy)
            }

            // Requested permissions (`allowedPrompts`) strip
            if !planPayload.allowedPrompts.isEmpty {
                OrbitMacHairline()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Text(OrbitL10n.fmt("Requested permissions (%d):", planPayload.allowedPrompts.count))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        ForEach(planPayload.allowedPrompts, id: \.self) { perm in
                            Text(perm)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgPrimary.opacity(0.88))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(palette.subtleFill, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                }
                .background(palette.subtleFill.opacity(0.4))
            }

            // Optional inline revision feedback drawer
            if draft.isFeedbackOpen {
                OrbitMacHairline()
                VStack(alignment: .leading, spacing: 6) {
                    TextField(
                        OrbitL10n.tr("Describe requested plan changes…"),
                        text: $draft.feedback,
                        axis: .vertical
                    )
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .font(.system(size: 12))
                    .disabled(isBusy)

                    HStack(spacing: 8) {
                        Text(
                            modified
                                ? OrbitL10n.tr("Your inline Markdown edits will be included.")
                                : OrbitL10n.tr("Ask the agent to revise the plan before building.")
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)

                        Spacer()

                        Button(OrbitL10n.tr("Cancel")) {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                draft.isFeedbackOpen = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)

                        Button {
                            submitPlan(decision: "request_changes", isModified: modified)
                        } label: {
                            HStack(spacing: 5) {
                                if submittingAction == "request_changes" {
                                    OrbitMacActivitySpinner(.inline)
                                }
                                Text(OrbitL10n.tr("Send Changes"))
                            }
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        .disabled(isBusy || !canSendRevision)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(palette.subtleFill.opacity(0.4))
            }

            OrbitMacHairline()

            // Footer action bar (routed via RAII OrbitDecisionShortcutMonitor when `!isBusy && !draft.isFeedbackOpen`)
            HStack(spacing: 8) {
                Button(role: .destructive) {
                    submitPlan(decision: "reject", isModified: modified)
                } label: {
                    HStack(spacing: 5) {
                        if submittingAction == "reject" {
                            OrbitMacActivitySpinner(.inline)
                        }
                        Text(OrbitL10n.tr("Reject"))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        draft.isFeedbackOpen.toggle()
                    }
                } label: {
                    Label(OrbitL10n.tr("Request Changes"), systemImage: "text.bubble")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)

                Spacer(minLength: 6)

                Button {
                    submitPlan(decision: allowDecisionToken(isModified: modified), isModified: modified)
                } label: {
                    HStack(spacing: 5) {
                        if submittingAction == "approve" {
                            OrbitMacActivitySpinner(.inline)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10))
                        }
                        Text(
                            modified
                                ? OrbitL10n.tr("Approve with Edits")
                                : OrbitL10n.tr("Approve & Build")
                        )
                        if !isBusy && !draft.isFeedbackOpen {
                            OrbitDecisionShortcutBadge(keys: "⌘↵", inverted: true)
                        }
                    }
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isBusy)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .orbitLiquidGlassSurface(cornerRadius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .background {
            if externalShortcutState == nil {
                OrbitDecisionShortcutAnchor(
                    state: standaloneShortcutState,
                    monitorHolder: standaloneShortcutMonitor,
                    isEnabled: true
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
        }
        .environment(\.orbitPalette, palette)
        .onChange(of: draftCacheKey) { _, nextCacheKey in
            let restored = OrbitPlanDraftCache.shared.entry(for: nextCacheKey)
                ?? OrbitPlanDraftCache.Entry(markdown: planPayload.planMarkdown)
            draft = restored
            parsedPreviewBlocks = nil
            parsedPreviewMarkdown = nil
            parsedPreviewRevision &+= 1
            submittingAction = nil
        }
        .onChange(of: draft) { _, nextDraft in
            OrbitPlanDraftCache.shared.save(nextDraft, for: draftCacheKey)
        }
        .onDisappear {
            if externalShortcutState == nil {
                standaloneShortcutMonitor.stop()
            }
        }
        .task(id: "\(draft.tabMode.rawValue)::\(draft.markdown.hashValue)::\(modified)") {
            guard draft.tabMode == .preview else { return }
            if !modified && !preParsedUnmodifiedBlocks.isEmpty {
                parsedPreviewBlocks = nil
                parsedPreviewMarkdown = nil
                parsedPreviewRevision &+= 1
                return
            }
            let markdownToParse = draft.markdown
            guard !markdownToParse.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                parsedPreviewBlocks = []
                parsedPreviewMarkdown = markdownToParse
                parsedPreviewRevision &+= 1
                return
            }
            let blocks = await OrbitCoreExecutor.shared.runCancellable(lane: .userInitiated) {
                parseMarkdownPreview(markdown: markdownToParse, streaming: false)
            }
            guard !Task.isCancelled, let blocks else { return }
            parsedPreviewBlocks = blocks
            parsedPreviewMarkdown = markdownToParse
            parsedPreviewRevision &+= 1
        }
    }

    private func bindPlanShortcuts(isBusy: Bool, modified: Bool) {
        let targetState = externalShortcutState ?? standaloneShortcutState
        if externalShortcutState == nil {
            targetState.store = store
            targetState.hostId = hostId
            targetState.agentId = agentId
            targetState.isInspectorSurface = false
        }
        targetState.hasPrimaryPlanApproval = true
        if !isBusy && !draft.isFeedbackOpen {
            let token = allowDecisionToken(isModified: modified)
            targetState.onPlanApprove = {
                submitPlan(decision: token, isModified: modified)
            }
        } else {
            targetState.onPlanApprove = nil
        }
    }

    private func submitPlan(decision: String, isModified: Bool) {
        guard submittingAction == nil else { return }
        let isReject = decision == "reject" || decision == "dismiss"
        let isChanges = decision == "request_changes"
        submittingAction = isReject ? "reject" : (isChanges ? "request_changes" : "approve")

        let editedMarkdown: String? = (!isReject && isModified) ? draft.markdown : nil
        let feedbackText: String? = {
            guard !isReject else { return nil }
            let trimmed = draft.feedback.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        let cacheKey = draftCacheKey
        Task { @MainActor in
            let ok = await store.resolvePlanApprovalWithEdits(
                hostId: hostId,
                agentId: agentId,
                requestId: requestId,
                decision: decision,
                editedPlanMarkdown: editedMarkdown,
                feedback: feedbackText
            )
            if ok {
                OrbitPlanDraftCache.shared.remove(for: cacheKey)
            }
            submittingAction = nil
        }
    }
}
