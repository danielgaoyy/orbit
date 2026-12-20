import SwiftUI
import UIKit

// MARK: - Inline Notice Row

struct TurnNoticeRow: View, Equatable {
    let level: String
    let message: String
    var retry: FfiRetryNotice? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var retryDetailExpanded = false

    static func == (lhs: TurnNoticeRow, rhs: TurnNoticeRow) -> Bool {
        lhs.level == rhs.level && lhs.message == rhs.message && lhs.retry == rhs.retry
    }

    private var trimmedMessage: String {
        message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var lowerLevel: String {
        level.lowercased()
    }

    private var isErrorLevel: Bool {
        lowerLevel.contains("err") || lowerLevel.contains("fail")
    }

    private var isWarningLevel: Bool {
        lowerLevel.contains("warn")
    }

    private var accentColor: Color {
        if isErrorLevel {
            return palette.danger
        } else if isWarningLevel {
            return palette.warning
        }
        return palette.fgSecondary
    }

    private var iconName: String {
        if isErrorLevel {
            return "exclamationmark.circle"
        } else if isWarningLevel {
            return "exclamationmark.triangle"
        }
        return "info.circle"
    }

    private var noticeAttributedEntry: (text: NSAttributedString, cacheKey: String) {
        let keyStr = "tn:\(palette.isDark ? 1 : 0):\(dynamicTypeSize):\(lowerLevel):\(trimmedMessage.utf8.count):\(trimmedMessage.hashValue)"
        let nsKey = keyStr as NSString
        if let cached = TurnNoticeRenderCache.attributedStrings.object(forKey: nsKey) {
            return (cached, keyStr)
        }
        let traits = UITraitCollection(
            preferredContentSizeCategory: ThinkingRenderCache.contentSizeCategory(for: dynamicTypeSize)
        )
        let scaledFont = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: UIFont.systemFont(ofSize: 13, weight: .regular),
            maximumPointSize: 24,
            compatibleWith: traits
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.subheadLineSpacing
        let built = NSAttributedString(
            string: trimmedMessage,
            attributes: [
                .font: scaledFont,
                .foregroundColor: UIColor(accentColor),
                .paragraphStyle: paragraph
            ]
        )
        TurnNoticeRenderCache.attributedStrings.setObject(
            built,
            forKey: nsKey,
            cost: max(64, built.length * 2)
        )
        return (built, keyStr)
    }

    var body: some View {
        if let retry, retry.recovered {
            let label = retry.attempt <= 1
                ? OrbitL10n.tr("Recovered after 1 API retry")
                : OrbitL10n.fmt("Recovered after %d API retries", Int(retry.attempt))
            let detail = retry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let headerRow = HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "arrow.clockwise")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)
                    .accessibilityHidden(true)
                Text(label)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .monospacedDigit()
                if !retry.summary.isEmpty {
                    Text(retry.summary)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !detail.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(retryDetailExpanded ? 90 : 0))
                        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: retryDetailExpanded)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .frame(minHeight: detail.isEmpty ? 36 : OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 0) {
                if !detail.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.light)
                        let nextExpanded = !retryDetailExpanded
                        manualDisclosureHandler.notify(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            retryDetailExpanded = nextExpanded
                        }
                    } label: {
                        headerRow
                    }
                    .buttonStyle(.plain)
                    .zIndex(1)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(retryDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                } else {
                    headerRow
                        .accessibilityElement(children: .combine)
                }

                if retryDetailExpanded && !detail.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        OrbitHairline()
                        Text(detail)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, OrbitSpacing.sm)
                    }
                    .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
            .background(palette.subtleFill)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        } else if let retry {
            let badgeText = retry.maxAttempts.map { "\(retry.attempt)/\($0)" } ?? "#\(retry.attempt)"
            let detailText = retry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                Image(systemName: iconName)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(retry.summary.isEmpty ? OrbitL10n.tr("API error") : retry.summary)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(accentColor)
                        Text(badgeText)
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.canvas, in: Capsule())
                    }
                    if !detailText.isEmpty {
                        Text(detailText)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(accentColor.opacity(palette.isDark ? 0.11 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.24), lineWidth: 0.5)
            )
        } else if !trimmedMessage.isEmpty {
            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                Image(systemName: iconName)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                let builtNotice = noticeAttributedEntry
                OrbitSelectableTextView(
                    attributedText: builtNotice.text,
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: builtNotice.cacheKey
                )
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(accentColor.opacity(palette.isDark ? 0.11 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.24), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Personal Agent Report Source Tag & Collapsible Detail Disclosure

private func cleanPersonalAgentReportBody(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("<orbit-system") {
        if let endTag = s.range(of: ">\n"), let closeTag = s.range(of: "</orbit-system>"),
           endTag.upperBound <= closeTag.lowerBound {
            s = String(s[endTag.upperBound..<closeTag.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
        }
    }
    var preservedErrors: [String] = []
    if let openRange = s.range(of: "<agent-response>") {
        let prefix = String(s[..<openRange.lowerBound])
        for line in prefix.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("error:") {
                preservedErrors.append(trimmed)
            }
        }
        if let closeRange = s.range(of: "</agent-response>"), openRange.upperBound <= closeRange.lowerBound {
            s = String(s[openRange.upperBound..<closeRange.lowerBound])
        } else {
            s = String(s[openRange.upperBound...])
        }
    }
    // Strip machine boilerplate lines (`Agent ... finished/failed/errored/was closed.`, `Host: ...`, `[truncated ...`)
    let lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let filtered = lines.filter { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("Agent ") && (trimmed.hasSuffix("finished.") || trimmed.hasSuffix("failed.") || trimmed.hasSuffix("errored.") || trimmed.hasSuffix("was closed.")) {
            return false
        }
        if trimmed.hasPrefix("Host: ") {
            return false
        }
        if trimmed.hasPrefix("[truncated ") && trimmed.contains("get_agent_activity") {
            return false
        }
        return true
    }
    let body = filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if preservedErrors.isEmpty {
        return body
    }
    if body.isEmpty {
        return preservedErrors.joined(separator: "\n")
    }
    return preservedErrors.joined(separator: "\n") + "\n\n" + body
}

struct PersonalAgentReportHeaderView: View {
    let selectedHostId: String?
    let sourceHostId: String?
    let sourceAgentId: String?
    let sourceTitle: String?
    let event: String?
    let text: String
    let hostName: String?
    let actions: StageTurnActions

    @Environment(\.orbitPalette) private var palette

    private var label: String {
        let name = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = name.flatMap { $0.isEmpty ? nil : $0 } ?? sourceAgentId ?? OrbitL10n.tr("Worker")
        let base = OrbitL10n.fmt("From \"%@\"", resolved)
        if let hostName, !hostName.isEmpty {
            return "\(base) · \(hostName)"
        }
        return base
    }

    private var isError: Bool {
        let ev = (event ?? "").lowercased()
        return ev == "errored" || ev == "failed"
    }

    var body: some View {
        let targetHost = sourceHostId ?? selectedHostId
        if let aid = sourceAgentId, !aid.isEmpty, let hid = targetHost {
            Button {
                actions.hapticLight()
                actions.openSourceAgent(hid, aid)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isError ? palette.danger : palette.fgMuted.opacity(0.6))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(label)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 8)
                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        } else {
            HStack(spacing: 6) {
                Circle()
                    .fill(isError ? palette.danger : palette.fgMuted.opacity(0.6))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(label)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        }
    }
}

struct PersonalAgentReportDetailDisclosure: View {
    let selectedHostId: String?
    let sourceHostId: String?
    let sourceAgentId: String?
    let sourceTitle: String?
    let text: String
    let actions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    private var hasReportText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func cachedExpandedReport() -> ReportMarkdownBox {
        let key = "par:\(text.utf8.count):\(text.hashValue)" as NSString
        if let hit = PersonalAgentReportRenderCache.details.object(forKey: key) {
            return hit
        }
        let cleaned = cleanPersonalAgentReportBody(text)
        let attributed: AttributedString? = cleaned.isEmpty
            ? nil
            : (try? AttributedString(
                markdown: cleaned,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ))
        let box = ReportMarkdownBox(cleanBody: cleaned, attributed: attributed)
        PersonalAgentReportRenderCache.details.setObject(box, forKey: key, cost: max(64, cleaned.utf8.count * 4))
        return box
    }

    var body: some View {
        if hasReportText {
            let toggleLabel = isExpanded ? OrbitL10n.tr("Hide details") : OrbitL10n.tr("Details")
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    actions.hapticLight()
                    let nextExpanded = !isExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded = nextExpanded
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isExpanded)
                            .accessibilityHidden(true)
                        Text(toggleLabel)
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .zIndex(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(toggleLabel)
                .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))

                if isExpanded {
                    let parsed = cachedExpandedReport()
                    if !parsed.cleanBody.isEmpty {
                        Group {
                            if let attributed = parsed.attributed {
                                Text(attributed)
                            } else {
                                Text(parsed.cleanBody)
                            }
                        }
                        .font(OrbitTypography.subhead())
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            }
        }
    }
}

// MARK: - Unified Delegated Directive Bubble (Scheme B Parity with Desktop)

/// Renders delegated inter-agent directives, provider-native subagent prompts, and legacy
/// managed child opening prompts using the exact same right-aligned elevated `UserPromptBubbleView`
/// surface as human prompts (never showing Undo/Rewind), paired with a quiet outside top-right
/// provenance eyebrow (`From {source}` / fallback `"Delegated directive"`).
struct DelegatedDirectiveCardView: View {
    let sourceTitle: String?
    let text: String
    var rawText: String? = nil
    var copyText: String? = nil
    var slashDirective: String? = nil
    var badges: [FfiPromptBadge] = []
    var inferredBadges: [FfiPromptBadge] = []
    var blocks: [FfiRichBlock] = []
    var timestampMs: Int64? = nil
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var hostId: String? = nil
    var workspaceCwd: String? = nil
    var onOpenSource: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    private var imageReaderActions: StageTurnActions? = nil

    @Environment(\.orbitPalette) private var palette

    init(
        sourceTitle: String?,
        text: String,
        rawText: String? = nil,
        copyText: String? = nil,
        slashDirective: String? = nil,
        badges: [FfiPromptBadge] = [],
        inferredBadges: [FfiPromptBadge] = [],
        blocks: [FfiRichBlock] = [],
        timestampMs: Int64? = nil,
        deliveryStatus: FfiAgentMessageDeliveryStatus? = nil,
        hostId: String? = nil,
        workspaceCwd: String? = nil,
        onOpenSource: (() -> Void)? = nil,
        onCopy: (() -> Void)? = nil,
        onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil,
        onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil,
        imageReaderActions: StageTurnActions? = nil
    ) {
        self.sourceTitle = sourceTitle
        self.text = text
        self.rawText = rawText
        self.copyText = copyText
        self.slashDirective = slashDirective
        self.badges = badges
        self.inferredBadges = inferredBadges
        self.blocks = blocks
        self.timestampMs = timestampMs
        self.deliveryStatus = deliveryStatus
        self.hostId = hostId
        self.workspaceCwd = workspaceCwd
        self.onOpenSource = onOpenSource
        self.onCopy = onCopy
        self.onOpenFileLink = onOpenFileLink
        self.onOpenImageGallery = onOpenImageGallery
        self.imageReaderActions = imageReaderActions
    }

    @MainActor
    init(
        selectedHostId: String?,
        actions: StageTurnActions,
        sourceHostId: String?,
        sourceAgentId: String?,
        sourceTitle: String?,
        text: String,
        rawText: String? = nil,
        copyText: String? = nil,
        slashDirective: String? = nil,
        badges: [FfiPromptBadge] = [],
        inferredBadges: [FfiPromptBadge] = [],
        blocks: [FfiRichBlock] = [],
        timestampMs: Int64? = nil,
        deliveryStatus: FfiAgentMessageDeliveryStatus? = nil,
        onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    ) {
        let resolvedTitle = actions.resolveDirectiveSourceTitle(
            hostId: sourceHostId,
            agentId: sourceAgentId,
            explicitTitle: sourceTitle
        )
        let navigableTarget = actions.resolveNavigableSourceTarget(
            sourceHostId: sourceHostId,
            sourceAgentId: sourceAgentId,
            selectedHostId: selectedHostId
        )
        let sanitizedBody = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(text)
        let effectiveCopy: String = {
            if let explicitCopy = copyText {
                let cleaned = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(explicitCopy)
                if !cleaned.isEmpty { return cleaned }
            }
            let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cleanSlash.isEmpty {
                return sanitizedBody.isEmpty ? cleanSlash : "\(cleanSlash) \(sanitizedBody)"
            }
            return sanitizedBody
        }()
        self.init(
            sourceTitle: resolvedTitle,
            text: text,
            rawText: rawText,
            copyText: effectiveCopy,
            slashDirective: slashDirective,
            badges: badges,
            inferredBadges: inferredBadges,
            blocks: blocks,
            timestampMs: timestampMs,
            deliveryStatus: deliveryStatus,
            hostId: selectedHostId,
            workspaceCwd: actions.activeCwd,
            onOpenSource: navigableTarget.map { target in
                {
                    actions.hapticLight()
                    actions.openSourceAgent(target.hostId, target.agentId)
                }
            },
            onCopy: effectiveCopy.isEmpty ? nil : {
                actions.copyPromptText(effectiveCopy)
            },
            onOpenFileLink: { target in
                actions.openWorkspaceFiles(
                    initialPath: target.path,
                    line: target.line,
                    endLine: target.endLine
                )
            },
            onOpenImageGallery: onOpenImageGallery,
            imageReaderActions: actions
        )
    }

    private static func isProvenanceBadge(_ badge: FfiPromptBadge) -> Bool {
        badge.kind == "source" || badge.kind == "provenance" || badge.kind == "channel"
    }

    private var cleanText: String {
        OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(text)
    }

    private var filteredBadges: [FfiPromptBadge] {
        badges.filter { !Self.isProvenanceBadge($0) }
    }

    private var filteredInferredBadges: [FfiPromptBadge] {
        inferredBadges.filter { !Self.isProvenanceBadge($0) }
    }

    private var hasSlashDirective: Bool {
        !(slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var visibleDelivery: OrbitVisibleDeliveryStatus? {
        OrbitSubagentDisplayLogic.visibleDeliveryStatus(deliveryStatus?.logicKind)
    }

    private var isDeliveryFailure: Bool {
        visibleDelivery?.isFailure == true
    }

    private var sourceLabel: String {
        let trimmed = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            return OrbitL10n.fmt("From %@", trimmed)
        }
        return OrbitL10n.tr("Delegated directive")
    }

    private func canRenderPrecomputedBlocks(for content: String) -> Bool {
        guard !blocks.isEmpty else { return false }
        if let rawText, content != rawText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return false
        }
        if case let .paragraph(spans)? = blocks.first,
           let firstSpan = spans.first?.text,
           OrbitSubagentDisplayLogic.isInternalDirectiveWrapperPrefix(firstSpan) {
            return false
        }
        return true
    }

    private func resolvedCopyPayload(for content: String) -> String {
        if let copyText {
            let cleaned = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(copyText)
            if !cleaned.isEmpty { return cleaned }
        }
        let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanSlash.isEmpty {
            return content.isEmpty ? cleanSlash : "\(cleanSlash) \(content)"
        }
        return content
    }

    var body: some View {
        let content = cleanText
        let promptBadges = filteredBadges
        let promptInferred = filteredInferredBadges
        let hasContent = !content.isEmpty || !promptBadges.isEmpty || !promptInferred.isEmpty || hasSlashDirective
        if hasContent {
            let copyPayload = resolvedCopyPayload(for: content)
            let usePrecomputedBlocks = canRenderPrecomputedBlocks(for: content)
            let scopedImageReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)? = {
                guard let scopedActions = imageReaderActions else { return nil }
                return { @Sendable hostId, cwd, path in
                    await scopedActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                }
            }()
            VStack(alignment: .trailing, spacing: 3) {
                provenanceRow

                UserPromptBubbleView(
                    text: rawText ?? content,
                    badges: promptBadges,
                    displayText: content,
                    slashDirective: slashDirective,
                    inferredBadges: promptInferred,
                    blocks: usePrecomputedBlocks ? blocks : [],
                    timestampMs: timestampMs,
                    hostId: hostId,
                    cwd: workspaceCwd ?? "",
                    isBusy: false,
                    onCopy: copyPayload.isEmpty ? nil : {
                        if let onCopy {
                            onCopy()
                        } else {
                            UIPasteboard.general.string = copyPayload
                            OrbitHaptics.trigger(.light)
                        }
                    },
                    onRewind: nil,
                    onOpenFileLink: onOpenFileLink.map { handler in
                        { path, line, endLine in
                            handler(OrbitPathLogic.FileTarget(path: path, line: line, endLine: endLine))
                        }
                    },
                    onOpenImageGallery: onOpenImageGallery,
                    imageReader: scopedImageReader
                )
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var provenanceRow: some View {
        HStack(spacing: 6) {
            sourceLabelView

            if let delivery = visibleDelivery {
                Text(OrbitL10n.tr(delivery.localizationKey))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(delivery.isFailure ? palette.danger : palette.warning)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, 52)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private var sourceLabelView: some View {
        let labelContent = HStack(spacing: 4) {
            Image(systemName: isDeliveryFailure ? "exclamationmark.triangle" : "text.bubble")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isDeliveryFailure ? palette.danger : palette.fgMuted)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)

            Text(sourceLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .truncationMode(.tail)

            if onOpenSource != nil {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted.opacity(0.75))
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)

        if let onOpenSource {
            Button(action: onOpenSource) {
                labelContent
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sourceLabel)
            .accessibilityHint(OrbitL10n.tr("Open"))
        } else {
            labelContent
                .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Inter-Agent Peer Message / Finish Notification / Heartbeat / Child Permission Card

struct AgentMessageCardView: View {
    let selectedHostId: String?
    let actions: StageTurnActions
    let kind: FfiAgentMessageKind
    let sourceAgentId: String?
    let sourceHostId: String?
    let sourceTitle: String?
    let event: String?
    let text: String
    let permissionContext: FfiPermissionCheckpointRef?
    var isPermissionStillLive: Bool = true
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var queuedAtMs: Int64? = nil
    var dispatchedAtMs: Int64? = nil
    var settledAtMs: Int64? = nil
    let blocks: [FfiRichBlock]
    let timestampMs: Int64?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeartbeatExpanded = false
    @State private var resolvedChildDecision: String? = nil
    @State private var asyncParsedBlocks: [FfiRichBlock]? = nil
    @State private var asyncParsedKey: String = ""

    private var effectiveMarkdownBlocks: [FfiRichBlock] {
        if !blocks.isEmpty { return blocks }
        let key = AgentMessageMarkdownCache.cacheKey(for: text)
        if asyncParsedKey == key, let parsed = asyncParsedBlocks {
            return parsed
        }
        return AgentMessageMarkdownCache.blocks.object(forKey: key as NSString)?.blocks ?? []
    }

    private func loadAsyncMarkdownIfNeeded() async {
        guard blocks.isEmpty else { return }
        let raw = text
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let key = AgentMessageMarkdownCache.cacheKey(for: raw)
        if let hit = AgentMessageMarkdownCache.blocks.object(forKey: key as NSString) {
            if asyncParsedKey != key {
                asyncParsedKey = key
                asyncParsedBlocks = hit.blocks
            }
            return
        }
        // Dwell briefly on cache miss so cards skipped during fast scrollbar scrubbing skip detached parsing.
        do {
            try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let parsed = await Task.detached(priority: .utility) {
            parseMarkdownPreview(markdown: raw, streaming: false)
        }.value
        guard !Task.isCancelled else { return }
        AgentMessageMarkdownCache.blocks.setObject(
            ParsedMarkdownBlocksBox(parsed),
            forKey: key as NSString,
            cost: max(64, raw.utf8.count * 4)
        )
        asyncParsedKey = key
        asyncParsedBlocks = parsed
    }

    private var deliveryBadgeSpec: (label: String, color: Color)? {
        guard let visible = OrbitSubagentDisplayLogic.visibleDeliveryStatus(deliveryStatus?.logicKind) else {
            return nil
        }
        return (OrbitL10n.tr(visible.localizationKey), visible.isFailure ? palette.danger : palette.warning)
    }

    private var headerTitle: String {
        let trimmed = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = (trimmed?.isEmpty == false) ? trimmed : nil
        switch kind {
        case .heartbeat:
            return sender.map { OrbitL10n.fmt("Heartbeat · %@", $0) } ?? OrbitL10n.tr("Heartbeat Wake-up")
        case .finishNotification:
            return sender.map { OrbitL10n.fmt("%@ finished", $0) } ?? OrbitL10n.tr("Child agent finished")
        case .directMessage:
            if permissionContext != nil {
                return sender.map { OrbitL10n.fmt("Approval Needed · %@", $0) } ?? OrbitL10n.tr("Child Approval Needed")
            }
            return sender.map { OrbitL10n.fmt("Message from %@", $0) } ?? OrbitL10n.tr("Peer Message")
        }
    }

    private var accentColor: Color {
        if permissionContext != nil { return palette.warning }
        switch kind {
        case .heartbeat: return palette.fgMuted
        case .finishNotification: return palette.direct
        case .directMessage: return palette.accentViolet
        }
    }

    private var iconName: String {
        if permissionContext != nil { return "exclamationmark.shield.fill" }
        switch kind {
        case .heartbeat: return "heart.text.square"
        case .finishNotification: return "checkmark.circle.fill"
        case .directMessage: return "bubble.left.and.bubble.right.fill"
        }
    }

    private var canJumpToSource: Bool {
        guard let aid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !aid.isEmpty else {
            return false
        }
        return true
    }

    var body: some View {
        if kind == .heartbeat && permissionContext == nil {
            let hasHeartbeatBody = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard hasHeartbeatBody else { return }
                    actions.hapticLight()
                    let nextExpanded = !isHeartbeatExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isHeartbeatExpanded = nextExpanded
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(headerTitle)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if hasHeartbeatBody {
                            StepDisclosureChevron(isExpanded: isHeartbeatExpanded, opacity: 1.0)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasHeartbeatBody)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headerTitle)
                .accessibilityValue(hasHeartbeatBody ? (isHeartbeatExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed")) : "")

                if isHeartbeatExpanded && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                    .padding(.bottom, OrbitSpacing.sm)
                    .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .background(palette.subtleFill.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        } else {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 8) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let badge = deliveryBadgeSpec {
                        Text(badge.label)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(badge.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(badge.color.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if canJumpToSource,
                       let rawAid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawAid.isEmpty {
                        let resolvedSourceHostId: String = {
                            if let shid = sourceHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !shid.isEmpty {
                                return shid
                            }
                            return (actions.currentHostId ?? selectedHostId ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                        }()
                        Button {
                            actions.hapticLight()
                            if !resolvedSourceHostId.isEmpty {
                                actions.openSourceAgent(resolvedSourceHostId, rawAid)
                            } else {
                                actions.selectAgent(rawAid)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(accentColor.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Open"))
                    }
                }

                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                }

                if let perm = permissionContext {
                    OrbitHairline()
                    if let decided = resolvedChildDecision {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.direct)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.fmt("Responded: %@", OrbitFormatters.decisionLabel(decided)))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else if !isPermissionStillLive {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Resolved"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        let baseDecisions = perm.allowedDecisions.isEmpty
                            ? ["deny", "allow_always", "allow"]
                            : perm.allowedDecisions
                        let canAlways = OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
                            title: headerTitle,
                            commandOrPath: text,
                            toolName: nil,
                            argumentsJson: nil,
                            allowedDecisions: baseDecisions
                        )
                        let decisions = baseDecisions
                            .filter { canAlways || OrbitDecisionLogic.classify($0) != .allowAlways }
                            .sorted { lhs, rhs in
                                let rank: (String) -> Int = { raw in
                                    switch OrbitDecisionLogic.classify(raw) {
                                    case .decline, .cancel: return 0
                                    case .allowAlways, .allowSession: return 1
                                    case .allowOnce, .custom: return 2
                                    }
                                }
                                return rank(lhs) < rank(rhs)
                            }
                        let decisionButton: (String, Bool) -> AnyView = { dec, singleLine in
                            let kind = OrbitDecisionLogic.classify(dec)
                            let isDeny = (kind == .decline || kind == .cancel)
                            let isPrimary = (kind == .allowOnce)
                            return AnyView(
                                Button {
                                    OrbitHaptics.trigger(.action)
                                    resolvedChildDecision = dec
                                    actions.resolveChildPermission(
                                        childHostId: perm.childHostId,
                                        childAgentId: perm.childAgentId,
                                        requestId: perm.permissionRequestId,
                                        decision: dec
                                    )
                                } label: {
                                    Text(OrbitFormatters.decisionLabel(dec))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(singleLine ? 1 : 2)
                                        .minimumScaleFactor(singleLine ? 0.9 : 1.0)
                                        .fixedSize(horizontal: singleLine, vertical: false)
                                        .foregroundStyle(
                                            isDeny ? palette.danger :
                                            isPrimary ? palette.onPrimary :
                                            palette.fgPrimary
                                        )
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                        .background(
                                            isDeny ? palette.danger.opacity(palette.isDark ? 0.16 : 0.12) :
                                            isPrimary ? palette.primary :
                                            palette.subtleFill,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            )
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: OrbitSpacing.sm) {
                                ForEach(decisions, id: \.self) { dec in
                                    decisionButton(dec, true)
                                }
                            }
                            VStack(spacing: OrbitSpacing.xs) {
                                ForEach(decisions.reversed(), id: \.self) { dec in
                                    decisionButton(dec, false)
                                }
                            }
                        }
                    }
                }
            }
            .padding(OrbitSpacing.md)
            .background(accentColor.opacity(palette.isDark ? 0.10 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.28), lineWidth: 0.5)
            )
        }
    }
}
