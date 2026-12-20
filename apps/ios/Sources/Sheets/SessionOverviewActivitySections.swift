import SwiftUI

// MARK: - Session Overview Activity Sections (Subagents, Turn Outline, Background Tasks, Touched Files)

extension SessionOverviewPanel {
    func subagentsSection(
        managed: [(hostId: String, agent: FfiAgentCard)],
        native: [FfiProviderSubagentDescriptor],
        standaloneInsights: [FfiSessionSubagentEntry]
    ) -> some View {
        let managedRows = managed.enumerated().map { idx, entry in
            ManagedSubagentRow(index: idx, hostId: entry.hostId, agent: entry.agent)
        }
        let total = managed.count + native.count + standaloneInsights.count
        let parentHost = store.selectedHostId ?? ""
        let parentAgent = store.selectedAgentId ?? ""
        let parentInFlight = store.activeAgent?.isSessionInFlight ?? false
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
            HStack {
                Text(OrbitL10n.fmt("Subagents (%d)", total))
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: OrbitSpacing.sm)
                Button {
                    store.hapticLight()
                    onNavigateAction?()
                    store.presentSheetSafely(.subagentsList)
                } label: {
                    Text(OrbitL10n.tr("Manage"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.primary)
                        .padding(.horizontal, OrbitSpacing.xs)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Manage subagents"))
            }
            .padding(.horizontal, 4)

            LazyVStack(spacing: 0) {
                ForEach(managedRows) { row in
                    let child = row.agent
                    let isArchived = child.archivedAtRfc3339 != nil
                    let lowerLabel = child.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let isFailed = lowerLabel.contains("error") || lowerLabel.contains("fail")
                    let isStopped = lowerLabel == "closed" || lowerLabel.contains("stopped") || lowerLabel.contains("cancel")
                    let dotColor: Color? = !isArchived && child.isAwaitingPermission
                        ? palette.warning
                        : (!isArchived && child.isRunning ? palette.direct : (isFailed ? palette.danger : nil))
                    let displayTitle = child.title.isEmpty ? child.providerLabel : child.title
                    let statusText: String = {
                        if isFailed { return OrbitL10n.tr("Failed") }
                        if isStopped { return OrbitL10n.tr("Canceled") }
                        if isArchived { return OrbitL10n.tr("Completed") }
                        return OrbitFormatters.localizedStatusLabel(child.statusLabel)
                    }()
                    Button {
                        store.hapticLight()
                        store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                            hostId: row.hostId,
                            parentHostId: child.parentHostId ?? parentHost,
                            parentAgentId: child.parentAgentId ?? parentAgent,
                            childAgentId: child.agentId,
                            providerSubagentId: nil,
                            title: displayTitle,
                            fallbackPrompt: child.taskSummary
                        )
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            CachedSubagentAvatarView(
                                seed: child.agentId,
                                size: 22,
                                statusDotColor: dotColor
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayTitle)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(statusText)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(!isArchived && child.isAwaitingPermission ? palette.warning : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)

                    if row.index < managedRows.count - 1 || !native.isEmpty || !standaloneInsights.isEmpty {
                        OrbitHairline().padding(.leading, 44)
                    }
                }

                ForEach(Array(native.enumerated()), id: \.element.subagentId) { idx, desc in
                    let isRunning = desc.status == .running && parentInFlight
                    let dotColor: Color? = isRunning
                        ? palette.direct
                        : (desc.status == .failed ? palette.danger : nil)
                    let displayTitle = desc.title.isEmpty ? desc.subagentId : desc.title
                    let statusLabel: String = {
                        switch desc.status {
                        case .running: return isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
                        case .completed: return OrbitL10n.tr("Completed")
                        case .failed: return OrbitL10n.tr("Failed")
                        case .canceled: return OrbitL10n.tr("Canceled")
                        }
                    }()
                    Button {
                        store.hapticLight()
                        store.subagentInspectorTarget = OrbitSubagentInspectorTarget(
                            hostId: parentHost,
                            parentHostId: parentHost,
                            parentAgentId: desc.parentAgentId.isEmpty ? parentAgent : desc.parentAgentId,
                            childAgentId: nil,
                            providerSubagentId: desc.subagentId,
                            title: displayTitle,
                            fallbackPrompt: OrbitSubagentDisplayLogic.sanitizedProviderFallbackPrompt(desc.subtitle)
                        )
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            CachedSubagentAvatarView(
                                seed: desc.subagentId,
                                size: 22,
                                statusDotColor: dotColor
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayTitle)
                                    .font(OrbitTypography.subhead(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(statusLabel)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(desc.status == .failed ? palette.danger : palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)

                    if idx < native.count - 1 || !standaloneInsights.isEmpty {
                        OrbitHairline().padding(.leading, 44)
                    }
                }

                ForEach(Array(standaloneInsights.enumerated()), id: \.element.id) { idx, entry in
                    let isRunning = entry.status == .running && parentInFlight
                    let dotColor: Color? = isRunning
                        ? palette.direct
                        : (entry.status == .failed ? palette.danger : nil)
                    let displayTitle = entry.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? OrbitL10n.tr("Subagent")
                        : entry.role
                    let statusLabel: String = {
                        switch entry.status {
                        case .running: return isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Completed")
                        case .completed: return OrbitL10n.tr("Completed")
                        case .failed: return OrbitL10n.tr("Failed")
                        case .denied: return OrbitL10n.tr("Canceled")
                        }
                    }()
                    HStack(spacing: OrbitSpacing.sm) {
                        CachedSubagentAvatarView(
                            seed: entry.avatarSlug ?? entry.id,
                            size: 22,
                            statusDotColor: dotColor
                        )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(displayTitle)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                            Text(statusLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(entry.status == .failed ? palette.danger : palette.fgMuted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, 8)
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)

                    if idx < standaloneInsights.count - 1 {
                        OrbitHairline().padding(.leading, 44)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
        }
    }

    func turnOutlineSection(_ items: [OutlineItem]) -> some View {
        let partial = cachedIsOutlinePartial
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.tr("Turn Outline"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            if partial {
                Text(OrbitL10n.tr("Showing loaded history"))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 4)
                    .accessibilityHint(OrbitL10n.tr("Load older messages in the stage to view earlier prompts."))
            }

            if let outlineError {
                Text(outlineError)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 4)
            }

            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    Button {
                        store.hapticLight()
                        outlineError = nil
                        pendingOutlineJump = item
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Text(partial ? "…" : "#\(item.index)")
                                .font(OrbitTypography.code(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(palette.primary)
                                .frame(minWidth: 26, alignment: .leading)

                            Text(item.preview)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            Spacer(minLength: OrbitSpacing.xs)

                            if pendingOutlineJump == item {
                                OrbitSpinnerRingView(color: palette.fgSecondary, size: 12)
                            } else {
                                Image(systemName: "arrow.up.forward")
                                    .font(OrbitTypography.iconMicro)
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        partial
                            ? OrbitL10n.fmt("Loaded turn: %@", item.preview)
                            : OrbitL10n.fmt("Turn %d: %@", item.index, item.preview)
                    )

                    if item.id != items.last?.id {
                        OrbitHairline().padding(.leading, OrbitSpacing.md)
                    }
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(palette.hairline, lineWidth: 0.5))
        }
    }

    // MARK: - 3. Live Background Tasks

    func backgroundTasksSection(_ tasks: [FfiSessionBackgroundTask]) -> some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.fmt("Background Tasks (%d)", tasks.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            LazyVStack(spacing: OrbitSpacing.sm) {
                ForEach(tasks, id: \.id) { task in
                    backgroundTaskCard(task)
                }
            }
        }
    }

    private func backgroundTaskCard(_ task: FfiSessionBackgroundTask) -> some View {
        let isExpanded = expandedTaskIds.contains(task.id)
        let isRunning = task.status == .running
        let hasLogPath = !(task.logPath?.isEmpty ?? true)
        let activeHostId = store.selectedHostId

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.sm) {
                if isRunning {
                    PulsingDotView(color: palette.direct, size: 7)
                } else {
                    Circle()
                        .fill(palette.fgMuted)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        if !task.subtitle.isEmpty {
                            Text(task.subtitle)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        if isRunning, let startMs = task.startedAtMs {
                            OverviewElapsedTickerView(startedAtMs: startMs, color: palette.direct)
                        }
                    }
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: 4)

                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        if isExpanded {
                            expandedTaskIds.remove(task.id)
                        } else {
                            expandedTaskIds.insert(task.id)
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 28, height: 28)
                        .background(palette.subtleFill, in: Circle())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isExpanded
                        ? OrbitL10n.tr("Collapse task details")
                        : OrbitL10n.tr("Expand task details")
                )
                .accessibilityValue(
                    isExpanded
                        ? OrbitL10n.tr("Expanded")
                        : OrbitL10n.tr("Collapsed")
                )
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    if let cmd = task.command, !cmd.isEmpty {
                        Text("$ \(cmd)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(palette.code)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    if let preview = task.outputPreview, !preview.isEmpty {
                        Text(preview)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(8)
                    }
                }
                .transition(.orbitDisclosure(reduceMotion: reduceMotion))
            }

            if hasLogPath || isRunning {
                HStack(spacing: OrbitSpacing.md) {
                    if let logPath = task.logPath, !logPath.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            onNavigateAction?()
                            store.openWorkspaceFiles(initialPath: logPath, hostId: activeHostId)
                        } label: {
                            Label(OrbitL10n.tr("Open Log"), systemImage: "doc.text")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.primary)
                                .padding(.vertical, 10)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Spacer(minLength: 0)

                    if isRunning {
                        Button {
                            OrbitHaptics.trigger(.warning)
                            pendingStopTask = task
                            isStopTaskConfirmPresented = true
                        } label: {
                            Label(OrbitL10n.tr("Stop Task"), systemImage: "stop.circle")
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(palette.danger)
                                .padding(.vertical, 10)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isRunning ? palette.direct.opacity(0.32) : palette.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - 4. Touched Files Section

    private func deduplicatedTouchedFileRows(_ files: [FfiSessionTouchedFile]) -> [TouchedFileRow] {
        var counts: [String: Int] = [:]
        return files.prefix(20).enumerated().map { idx, tf in
            let base = tf.path.isEmpty ? tf.displayPath : tf.path
            let seen = counts[base, default: 0]
            counts[base] = seen + 1
            let id = seen == 0 ? base : "\(base)#\(seen)"
            return TouchedFileRow(id: id, index: idx, file: tf)
        }
    }

    func touchedFilesSection(_ files: [FfiSessionTouchedFile]) -> some View {
        let rows = deduplicatedTouchedFileRows(files)
        let activeHostId = store.selectedHostId
        return VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
            Text(OrbitL10n.fmt("Touched Files (%d)", files.count))
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 4)
                .accessibilityAddTraits(.isHeader)

            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    let tf = row.file
                    if row.index > 0 { OrbitHairline().padding(.leading, 40) }
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onNavigateAction?()
                        if tf.action == .edited || tf.action == .created {
                            store.openGitDiff(focusFilePath: tf.path, hostId: activeHostId)
                        } else {
                            let target = tf.path.isEmpty ? tf.displayPath : tf.path
                            store.openWorkspaceFiles(initialPath: target, hostId: activeHostId)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(tf.displayPath)))
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 18)
                                .accessibilityHidden(true)

                            Text(tf.displayPath)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 4)

                            if tf.additions > 0 || tf.deletions > 0 {
                                HStack(spacing: 4) {
                                    if tf.additions > 0 {
                                        Text("+\(tf.additions)")
                                            .font(OrbitTypography.code(.regular))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.added)
                                    }
                                    if tf.deletions > 0 {
                                        Text("-\(tf.deletions)")
                                            .font(OrbitTypography.code(.regular))
                                            .monospacedDigit()
                                            .foregroundStyle(palette.removed)
                                    }
                                }
                            } else {
                                Text(actionLabel(tf.action))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 10)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .combine)
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
    }

    private func actionLabel(_ action: FfiSessionTouchedFileAction) -> String {
        switch action {
        case .created: return OrbitL10n.tr("New")
        case .edited: return OrbitL10n.tr("Edited")
        case .read: return OrbitL10n.tr("Read")
        }
    }
}

/// Isolated elapsed ticker that pauses when the app leaves the foreground.
struct OverviewElapsedTickerView: View {
    let startedAtMs: Int64
    let color: Color

    @Environment(\.scenePhase) private var scenePhase

    private func formatted(at date: Date) -> String {
        let sec = max(0, Int(date.timeIntervalSince1970) - Int(startedAtMs / 1000))
        return String(format: "%d:%02d", sec / 60, sec % 60)
    }

    var body: some View {
        if scenePhase == .active {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(formatted(at: ctx.date))
                    .font(OrbitTypography.code(.regular))
                    .monospacedDigit()
                    .foregroundStyle(color)
            }
        } else {
            Text(formatted(at: Date()))
                .font(OrbitTypography.code(.regular))
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }
}
