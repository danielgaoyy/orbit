import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Automations Tab 4: Workflows (Arena / Batch CSV / DAG + Visual Step Cards + Apply Winner)

extension OrbitMacAutomationsView {
    @ViewBuilder
    func workflowsTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        sectionBlock(title: OrbitL10n.tr("Workflow Runs"), count: allWorkflows.count, palette: palette) {
            if allWorkflows.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.subtleFill) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("No workflows launched yet"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitL10n.tr("Run multi-model Best-of-N Arena bakeoffs, CSV batch fan-outs, or multi-step DAG pipelines in parallel worktrees."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        OrbitMacPillButton(
                            title: OrbitL10n.tr("Launch Workflow"),
                            systemImage: "play.fill",
                            isProminent: true
                        ) {
                            isWorkflowLauncherPresented = true
                        }
                    }
                    .padding(16)
                }
            } else {
                VStack(spacing: 12) {
                    ForEach(allWorkflows, id: \.key) { entry in
                        workflowRunCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func workflowRunCard(
        entry: (key: String, hostId: String, hostName: String, workflow: FfiWorkflowRunRecord),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let wf = entry.workflow
        let key = entry.key
        let isActive = wf.status == .pending || wf.status == .running
        let isCollapsed = collapsedWorkflowKeys.contains(key)
        let showAllSteps = expandedAllStepsWorkflowKeys.contains(key)
        let visibleSteps = showAllSteps ? wf.steps : Array(wf.steps.prefix(12))
        let succeededCount = wf.steps.filter { $0.status == .succeeded }.count

        OrbitMacSurfaceCard(cornerRadius: 12) {
            VStack(alignment: .leading, spacing: 11) {
                // Workflow Header
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Label(workflowKindLabel(wf.kind), systemImage: workflowKindIcon(wf.kind))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(palette.subtleFill, in: Capsule())

                            Text(wf.name)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            statusPill(
                                workflowStatusLabel(wf.status),
                                color: workflowStatusColor(wf.status, palette: palette)
                            )

                            if multiHost {
                                metaChip(entry.hostName, palette: palette)
                            }
                        }

                        HStack(spacing: 8) {
                            Text("\(succeededCount)/\(wf.steps.count) \(OrbitL10n.tr("steps succeeded"))")
                                .font(.system(size: 12, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgSecondary)
                            if !wf.workspaceCwd.isEmpty {
                                Label(OrbitPathLogic.basename(wf.workspaceCwd), systemImage: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            if let verifyCmd = wf.verifyCommand, !verifyCmd.isEmpty {
                                metaChip("\(OrbitL10n.tr("Verify")): \(verifyCmd)", palette: palette)
                            }
                            if wf.winnerStepId != nil {
                                statusPill(OrbitL10n.tr("Winner Applied"), color: palette.direct)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        if isActive {
                            OrbitMacPillButton(
                                title: OrbitL10n.tr("Cancel Workflow"),
                                systemImage: "stop.fill",
                                tint: palette.danger
                            ) {
                                pendingCancelWorkflow = (entry.hostId, wf)
                            }
                        }
                        if let ownerId = wf.ownerAgentId, !ownerId.isEmpty {
                            OrbitMacPillButton(title: OrbitL10n.tr("Open"), systemImage: "arrow.up.right") {
                                store.selectSession(hostId: entry.hostId, agentId: ownerId)
                            }
                        }
                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                if isCollapsed {
                                    collapsedWorkflowKeys.remove(key)
                                } else {
                                    collapsedWorkflowKeys.insert(key)
                                }
                            }
                        } label: {
                            Image(systemName: isCollapsed ? "chevron.down" : "chevron.up")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 26, height: 26)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Visual Step Cards Grid / List
                if !isCollapsed && !wf.steps.isEmpty {
                    OrbitMacHairline()

                    if wf.kind == .bestOfN {
                        OrbitMacAdaptiveGridLayout(
                            minItemWidth: 260,
                            horizontalSpacing: 10,
                            verticalSpacing: 8
                        ) {
                            ForEach(visibleSteps, id: \.stepId) { step in
                                workflowStepCard(
                                    hostId: entry.hostId,
                                    workflow: wf,
                                    step: step,
                                    palette: palette
                                )
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(visibleSteps, id: \.stepId) { step in
                                workflowStepCard(
                                    hostId: entry.hostId,
                                    workflow: wf,
                                    step: step,
                                    palette: palette
                                )
                            }
                        }
                    }

                    if wf.steps.count > 12 {
                        Button {
                            if showAllSteps {
                                expandedAllStepsWorkflowKeys.remove(key)
                            } else {
                                expandedAllStepsWorkflowKeys.insert(key)
                            }
                        } label: {
                            Text(
                                showAllSteps
                                    ? OrbitL10n.tr("Show fewer steps")
                                    : OrbitL10n.fmt("Show all %d steps", wf.steps.count)
                            )
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func workflowStepCard(
        hostId: String,
        workflow: FfiWorkflowRunRecord,
        step: FfiWorkflowStepRecord,
        palette: OrbitPalette
    ) -> some View {
        let isWinner = step.isWinner || workflow.winnerStepId == step.stepId
        let canApplyWinner = workflow.kind == .bestOfN && step.status == .succeeded
        let applyKey = "\(hostId)::\(workflow.runId)::\(step.stepId)"
        let isApplying = applyingWinnerKeys.contains(applyKey)
        let durationLabel: String? = {
            guard let start = step.startedAtMs, start > 0 else { return nil }
            let end = step.finishedAtMs ?? UInt64(max(0, Int64(Date().timeIntervalSince1970 * 1_000)))
            guard end >= start else { return nil }
            return OrbitMacStageOverviewLogic.formatDurationCompact(milliseconds: Int64(clamping: end - start))
        }()

        VStack(alignment: .leading, spacing: 7) {
            // Step Title & Status
            HStack(spacing: 6) {
                Image(systemName: stepStatusIcon(step.status))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(stepStatusColor(step.status, palette: palette))

                OrbitProviderIcon(provider: step.provider, size: 13)

                Text(step.name.isEmpty ? step.stepId : step.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                if isWinner {
                    Label(OrbitL10n.tr("Winner"), systemImage: "crown.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.direct)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.direct.opacity(0.14), in: Capsule())
                }

                Spacer(minLength: 4)

                if let durationLabel {
                    Text(durationLabel)
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgFaint)
                }
            }

            // Provider / Model / Diff / Verify / Dependencies
            HStack(spacing: 6) {
                if let model = step.model, !model.isEmpty {
                    Text(model)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                } else {
                    Text(OrbitAutomationsProviderCatalog.label(for: OrbitAutomationsProviderCatalog.slug(for: step.provider)))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                }

                if step.diffFiles > 0 || step.diffAdditions > 0 || step.diffDeletions > 0 {
                    HStack(spacing: 3) {
                        Text("+\(step.diffAdditions)")
                            .foregroundStyle(palette.added)
                        Text("-\(step.diffDeletions)")
                            .foregroundStyle(palette.removed)
                        if step.diffFiles > 0 {
                            Text("(\(step.diffFiles)f)")
                                .foregroundStyle(palette.fgFaint)
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                }

                if let verifyPassed = step.verifyPassed {
                    statusPill(
                        verifyPassed ? OrbitL10n.tr("Verified") : OrbitL10n.tr("Verify Failed"),
                        color: verifyPassed ? palette.direct : palette.danger
                    )
                }

                if !step.dependsOn.isEmpty {
                    metaChip("← \(step.dependsOn.joined(separator: ", "))", palette: palette)
                }
            }

            // Output Preview or Error
            if let err = step.error, !err.isEmpty {
                Text(err)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.danger)
                    .lineLimit(3)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else if let preview = step.outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
                Text(preview)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(3)
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            // Actions: Jump to Step Session + Apply Winner (Best-of-N Arena)
            HStack(spacing: 6) {
                if let stepAgentId = step.agentId, !stepAgentId.isEmpty {
                    OrbitMacPillButton(title: OrbitL10n.tr("Open Session"), systemImage: "arrow.up.right") {
                        store.selectSession(hostId: hostId, agentId: stepAgentId)
                    }
                }
                Spacer()
                if canApplyWinner {
                    OrbitMacPillButton(
                        title: isApplying
                            ? OrbitL10n.tr("Applying…")
                            : (isWinner ? OrbitL10n.tr("Re-Apply Winner") : OrbitL10n.tr("Apply Winner")),
                        systemImage: "crown.fill",
                        isProminent: !isWinner && workflow.winnerStepId == nil
                    ) {
                        Task { @MainActor in
                            await applyArenaWinner(hostId: hostId, runId: workflow.runId, stepId: step.stepId)
                        }
                    }
                    .disabled(isApplying)
                }
            }
        }
        .padding(11)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isWinner ? palette.direct.opacity(0.45) : palette.hairline,
                    lineWidth: isWinner ? 1.0 : 0.5
                )
        )
    }

    // MARK: - Workflow Status Formatters & Operations

    func workflowKindLabel(_ kind: FfiWorkflowKind) -> String {
        switch kind {
        case .bestOfN: return OrbitL10n.tr("Arena")
        case .batchCsv: return OrbitL10n.tr("Batch CSV")
        case .dag: return OrbitL10n.tr("DAG")
        }
    }

    func workflowKindIcon(_ kind: FfiWorkflowKind) -> String {
        switch kind {
        case .bestOfN: return "trophy"
        case .batchCsv: return "tablecells"
        case .dag: return "point.3.connected.trianglepath.dotted"
        }
    }

    func workflowStatusLabel(_ status: FfiWorkflowRunStatus) -> String {
        switch status {
        case .pending: return OrbitL10n.tr("Pending")
        case .running: return OrbitL10n.tr("Running")
        case .succeeded: return OrbitL10n.tr("Succeeded")
        case .partialFailure: return OrbitL10n.tr("Partial Failure")
        case .failed: return OrbitL10n.tr("Failed")
        case .canceled: return OrbitL10n.tr("Canceled")
        }
    }

    func workflowStatusColor(_ status: FfiWorkflowRunStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .pending: return palette.fgMuted
        case .running: return palette.accentSky
        case .succeeded: return palette.direct
        case .partialFailure: return palette.warning
        case .failed: return palette.danger
        case .canceled: return palette.fgMuted
        }
    }

    func stepStatusIcon(_ status: FfiWorkflowStepStatus) -> String {
        switch status {
        case .pending: return "clock"
        case .running: return "bolt.circle.fill"
        case .verifying: return "checkmark.shield"
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .canceled: return "stop.circle"
        case .skipped: return "forward.circle"
        }
    }

    func stepStatusColor(_ status: FfiWorkflowStepStatus, palette: OrbitPalette) -> Color {
        switch status {
        case .pending, .skipped, .canceled: return palette.fgMuted
        case .running, .verifying: return palette.accentSky
        case .succeeded: return palette.direct
        case .failed: return palette.danger
        }
    }

    func cancelWorkflowRun(hostId: String, runId: String) async {
        guard let core = store.session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cancelWorkflowRun(hostId: hostId, runId: runId)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Canceled workflow run"), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func applyArenaWinner(hostId: String, runId: String, stepId: String) async {
        guard let desktop = store.session?.desktop, let core = store.session?.core else { return }
        let key = "\(hostId)::\(runId)::\(stepId)"
        applyingWinnerKeys.insert(key)
        defer { applyingWinnerKeys.remove(key) }

        let payload = OrbitSelectBestOfNWinnerPayload(
            hostId: hostId,
            runId: runId,
            winnerStepId: stepId,
            applyToWorkspace: true
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            guard let reqJson = String(data: encoded, encoding: .utf8) else { return }
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.selectBestOfNWinnerJson(reqJson: reqJson)
            }
            await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            store.showToast(OrbitL10n.tr("Applied winning candidate to workspace"), style: .success)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }
}
