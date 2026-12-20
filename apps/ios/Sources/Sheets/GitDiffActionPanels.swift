import SwiftUI
import UIKit

// MARK: - Inline Action Panels (Push, Typed-Filename Discard, Commit, Stash, PR) & Status Banners

extension GitDiffWorkspacePanel {
    @ViewBuilder
    func inlineActionPanel(_ panel: ActiveInlinePanel, totalChangedCount: Int) -> some View {
        switch panel {
        case .push:
            pushInlineCard
        case let .discard(path):
            discardConfirmationCard(targetPath: path)
        case .commit:
            commitInlineCard
        case .stash:
            stashInlineCard(totalChangedCount: totalChangedCount)
        case .pr:
            prInlineCard
        }
    }

    private func panelCloseButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 30, height: 30)
                .background(palette.subtleFill, in: Circle())
                .orbitHitTarget()
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.tr("Close"))
    }

    private var pushInlineCard: some View {
        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Push Commits"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Remote (origin)"), text: $pushRemoteInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                TextField(OrbitL10n.tr("Branch (current)"), text: $pushBranchInput)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: OrbitSpacing.sm) {
                Toggle(OrbitL10n.tr("Set upstream (-u)"), isOn: $pushSetUpstream)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.direct)

                Button {
                    Task { await runGitPushScoped() }
                } label: {
                    HStack(spacing: 5) {
                        if isMutating {
                            OrbitSpinnerRingView(color: palette.onPrimary, size: 12)
                        }
                        Text(OrbitL10n.tr("Push"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.onPrimary)
                    .padding(.horizontal, OrbitSpacing.md)
                    .frame(height: 36)
                    .background(palette.primary, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isMutating)
                .opacity(isMutating ? 0.45 : 1.0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private func discardConfirmationCard(targetPath: String) -> some View {
        let expectedBase = GitDiffHeuristics.exactBasename(targetPath)
        let matchesExact = GitDiffHeuristics.matchesDiscardConfirmation(
            targetPath: targetPath,
            userInput: discardConfirmInput
        )
        let canDiscard = matchesExact && !isMutating

        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.danger)
                    .accessibilityHidden(true)
                Text(OrbitL10n.tr("Discard Local Changes"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.danger)
                Spacer()
                panelCloseButton {
                    activePanel = nil
                    discardConfirmInput = ""
                    discardIncludeUntracked = false
                }
            }

            Text(OrbitL10n.fmt("Type \"%@\" (exact filename) to permanently discard changes to %@.", expectedBase, targetPath))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgPrimary)

            TextField(expectedBase, text: $discardConfirmInput)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(matchesExact ? palette.danger : palette.hairline, lineWidth: 1)
                )

            Toggle(OrbitL10n.tr("Delete untracked file"), isOn: $discardIncludeUntracked)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .tint(palette.danger)

            HStack(spacing: OrbitSpacing.sm) {
                Spacer()
                Button {
                    activePanel = nil
                    discardConfirmInput = ""
                    discardIncludeUntracked = false
                } label: {
                    Text(OrbitL10n.tr("Cancel"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.elevated, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    Task {
                        await runGitDiscardScoped(
                            path: targetPath,
                            includeUntracked: discardIncludeUntracked
                        )
                    }
                } label: {
                    Text(OrbitL10n.tr("Discard File"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.danger, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canDiscard)
                .opacity(canDiscard ? 1.0 : 0.45)
            }
        }
        .padding(OrbitSpacing.md)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.danger.opacity(0.35), lineWidth: 0.75)
        )
    }

    private var commitInlineCard: some View {
        let isCommitDisabled = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack(spacing: OrbitSpacing.xs) {
                Text(OrbitL10n.tr("Commit Changes"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button {
                    Task { await generateCommitMessageScoped() }
                } label: {
                    HStack(spacing: 4) {
                        if isGeneratingCommitMsg {
                            OrbitSpinnerRingView(color: palette.primary, size: 11)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11, weight: .semibold))
                                .accessibilityHidden(true)
                        }
                        Text(OrbitL10n.tr("Generate"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(palette.subtleFill, in: Capsule())
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isGeneratingCommitMsg || isMutating)
                .opacity((isGeneratingCommitMsg || isMutating) ? 0.45 : 1.0)

                panelCloseButton { activePanel = nil }
            }

            TextEditor(text: $commitMessage)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 72, maxHeight: 120)
                .padding(8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

            HStack(spacing: OrbitSpacing.sm) {
                Toggle(OrbitL10n.tr("Amend"), isOn: $commitAmend)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.direct)

                Button {
                    Task { await runGitCommitScoped() }
                } label: {
                    Text(OrbitL10n.tr("Commit"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCommitDisabled)
                .opacity(isCommitDisabled ? 0.42 : 1.0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private func stashInlineCard(totalChangedCount: Int) -> some View {
        let stashes = scopedStashes
        let isSaveDisabled = totalChangedCount == 0 || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Stash"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            HStack(spacing: OrbitSpacing.sm) {
                TextField(OrbitL10n.tr("Optional stash message"), text: $stashMessageInput)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 40)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button {
                    Task { await saveStashScoped() }
                } label: {
                    Text(OrbitL10n.tr("Save"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSaveDisabled)
                .opacity(isSaveDisabled ? 0.42 : 1.0)
            }

            Toggle(OrbitL10n.tr("Include untracked files"), isOn: $stashIncludeUntracked)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .tint(palette.direct)

            if !stashes.isEmpty {
                OrbitHairline()
                VStack(spacing: 0) {
                    ForEach(Array(stashes.prefix(8).enumerated()), id: \.element.stashRef) { idx, entry in
                        if idx > 0 {
                            OrbitHairline()
                        }
                        HStack(spacing: OrbitSpacing.xs) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.message.isEmpty ? entry.stashRef : entry.message)
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(
                                    (entry.branch ?? "").isEmpty
                                        ? entry.stashRef
                                        : "\(entry.stashRef) · \(entry.branch ?? "")"
                                )
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            }
                            Spacer(minLength: OrbitSpacing.xs)

                            Button {
                                Task { await applyStashScoped(entry, pop: true) }
                            } label: {
                                Text(OrbitL10n.tr("Pop"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm + 2)
                                    .frame(height: 32)
                                    .background(palette.subtleFill, in: Capsule())
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isMutating)

                            Menu {
                                Button {
                                    Task { await applyStashScoped(entry, pop: false) }
                                } label: {
                                    Label(OrbitL10n.tr("Apply"), systemImage: "arrow.down.doc")
                                }
                                Section {
                                    Button(role: .destructive) {
                                        dropConfirmEntry = entry
                                    } label: {
                                        Label(OrbitL10n.tr("Drop Stash"), systemImage: "trash")
                                    }
                                }
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .orbitHitTarget()
                            }
                            .disabled(isMutating)
                            .accessibilityLabel(OrbitL10n.tr("More actions"))
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else {
                Text(OrbitL10n.tr("No stashes in this repository."))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    private var prInlineCard: some View {
        let isCreateDisabled = prTitleInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isMutating
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            HStack {
                Text(OrbitL10n.tr("Create Pull Request"))
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                panelCloseButton { activePanel = nil }
            }

            TextField(OrbitL10n.tr("PR title"), text: $prTitleInput)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgPrimary)
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextField(OrbitL10n.tr("Base branch (e.g. main)"), text: $prBaseBranch)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .frame(minHeight: 40)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            TextEditor(text: $prBodyInput)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 64, maxHeight: 110)
                .padding(8)
                .background(palette.recessed, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack {
                Toggle(OrbitL10n.tr("Draft PR"), isOn: $prDraft)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .tint(palette.direct)

                Button {
                    Task { await createPrScoped() }
                } label: {
                    Text(OrbitL10n.tr("Create PR"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.md)
                        .frame(height: 36)
                        .background(palette.primary, in: Capsule())
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isCreateDisabled)
                .opacity(isCreateDisabled ? 0.42 : 1.0)
            }
        }
        .padding(OrbitSpacing.md)
        .orbitGroupedInsetCard(cornerRadius: 12)
    }

    // MARK: - Status Banners

    func errorBanner(_ err: String) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.danger)
                .accessibilityHidden(true)
            Text(err)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.danger)
                .lineLimit(2)
            Spacer(minLength: OrbitSpacing.xs)
            Button {
                localError = nil
                if matchesStoreTarget {
                    store.gitWriteError = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Dismiss"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, 2)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
    }

    func openPrStatusBanner(_ pr: GitPrStatus, number: UInt64) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: "arrow.triangle.pull")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.direct)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(OrbitL10n.fmt("PR #%@ · %@", String(number), pr.title ?? ""))
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if pr.passingChecks > 0 {
                        Text("✓\(pr.passingChecks)").foregroundStyle(palette.direct)
                    }
                    if pr.failingChecks > 0 {
                        Text("✕\(pr.failingChecks)").foregroundStyle(palette.danger)
                    }
                    if pr.pendingChecks > 0 {
                        Text("•\(pr.pendingChecks)").foregroundStyle(palette.warning)
                    }
                    if let decision = pr.reviewDecision, !decision.isEmpty {
                        Text(decision).foregroundStyle(palette.fgMuted).lineLimit(1)
                    }
                }
                .font(OrbitTypography.meta(.medium))
                .monospacedDigit()
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 4)

            if let urlStr = pr.url, let url = URL(string: urlStr) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    OrbitExternalLinkRouter.open(url)
                } label: {
                    Text(OrbitL10n.tr("Open"))
                        .font(OrbitTypography.meta(.semibold))
                        .foregroundStyle(palette.accentSky)
                        .padding(.horizontal, OrbitSpacing.sm)
                        .frame(height: 32)
                        .background(palette.subtleFill, in: Capsule())
                        .orbitHitTarget()
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button {
                        OrbitExternalLinkRouter.open(url, mode: .externalBrowser)
                    } label: {
                        Label(OrbitL10n.tr("Open in Browser"), systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.string = urlStr
                        OrbitHaptics.trigger(.selection)
                        store.showToast(OrbitL10n.tr("Link copied"))
                    } label: {
                        Label(OrbitL10n.tr("Copy Link"), systemImage: "doc.on.doc")
                    }
                }
            }
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.sm)
        .padding(.vertical, 4)
        .background(palette.recessed)
    }

    func rebaseProgressBanner(_ rebase: GitRebaseStatus) -> some View {
        HStack(spacing: OrbitSpacing.xs) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(palette.warning)
                .accessibilityHidden(true)
            Text(OrbitL10n.tr("Rebase in Progress"))
                .font(OrbitTypography.meta(.semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
            Spacer(minLength: OrbitSpacing.xs)

            Button {
                Task { await performRebaseActionScoped("continue") }
            } label: {
                Text(OrbitL10n.tr("Continue"))
                    .font(OrbitTypography.meta(.semibold))
                    .foregroundStyle(palette.direct)
                    .padding(.horizontal, OrbitSpacing.sm + 2)
                    .frame(height: 32)
                    .background(palette.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .orbitHitTarget()
            }
            .buttonStyle(.plain)
            .disabled(isMutating)

            Menu {
                Button {
                    Task { await performRebaseActionScoped("skip") }
                } label: {
                    Label(OrbitL10n.tr("Skip"), systemImage: "forward.end")
                }
                Section {
                    Button(role: .destructive) {
                        Task { await performRebaseActionScoped("abort") }
                    } label: {
                        Label(OrbitL10n.tr("Abort"), systemImage: "xmark.octagon")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .orbitHitTarget()
            }
            .disabled(isMutating)
            .accessibilityLabel(OrbitL10n.tr("More actions"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, OrbitSpacing.xs)
        .padding(.vertical, 4)
        .background(palette.warning.opacity(palette.isDark ? 0.14 : 0.10))
    }

    var conflictsBanner: some View {
        let conflicts = scopedConflicts
        return VStack(alignment: .leading, spacing: 2) {
            Text("\(OrbitL10n.tr("Merge Conflicts")) (\(conflicts.count))")
                .font(OrbitTypography.meta(.semibold))
                .monospacedDigit()
                .foregroundStyle(palette.danger)
                .padding(.top, 4)
            ForEach(conflicts.prefix(4), id: \.path) { file in
                HStack(spacing: OrbitSpacing.sm) {
                    Text(OrbitPathLogic.basename(file.path))
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: OrbitSpacing.xs)

                    Menu {
                        Button(OrbitL10n.tr("Keep Ours")) {
                            Task { await resolveConflictScoped(file: file, resolution: .ours) }
                        }
                        Button(OrbitL10n.tr("Keep Theirs")) {
                            Task { await resolveConflictScoped(file: file, resolution: .theirs) }
                        }
                        Button(OrbitL10n.tr("Keep Both")) {
                            Task { await resolveConflictScoped(file: file, resolution: .both) }
                        }
                    } label: {
                        Text(OrbitL10n.tr("Resolve"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, OrbitSpacing.sm + 2)
                            .frame(height: 32)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                            .orbitHitTarget()
                    }
                    .disabled(isMutating)
                    .accessibilityLabel(OrbitL10n.fmt("Resolve %@", OrbitPathLogic.basename(file.path)))
                }
            }
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 4)
        .background(palette.danger.opacity(palette.isDark ? 0.14 : 0.08))
    }
}

// MARK: - Git Write Actions Strip (Stage/Unstage, Commit, Push, Stash, PR, Branch)

extension GitDiffWorkspacePanel {
    func gitWriteActionsBar(totalChangedCount: Int) -> some View {
        let stashes = scopedStashes
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if store.gitReviewScope == .staged {
                    gitActionChip(OrbitL10n.tr("Unstage All"), icon: "minus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: true) }
                    }
                    .disabled(totalChangedCount == 0)
                    .opacity(totalChangedCount == 0 ? 0.45 : 1.0)
                } else {
                    gitActionChip(OrbitL10n.tr("Stage All"), icon: "plus.circle", active: false) {
                        Task { await stageOrUnstageScoped(paths: [], all: true, unstage: false) }
                    }
                    .disabled(totalChangedCount == 0)
                    .opacity(totalChangedCount == 0 ? 0.45 : 1.0)
                }

                gitActionChip(
                    OrbitL10n.tr("Commit"),
                    icon: "checkmark.circle",
                    active: activePanel == .commit
                ) {
                    togglePanel(.commit)
                }

                gitActionChip(
                    OrbitL10n.tr("Push"),
                    icon: "arrow.up.circle",
                    active: activePanel == .push
                ) {
                    if activePanel != .push && pushBranchInput.isEmpty {
                        pushBranchInput = activeReview?.branch ?? ""
                    }
                    togglePanel(.push)
                }

                gitActionChip(
                    stashes.isEmpty ? OrbitL10n.tr("Stash") : "\(OrbitL10n.tr("Stash")) (\(stashes.count))",
                    icon: "tray.and.arrow.down",
                    active: activePanel == .stash
                ) {
                    togglePanel(.stash)
                    if activePanel == .stash {
                        Task { await refreshScopedCollabMetadata() }
                    }
                }

                gitActionChip(
                    OrbitL10n.tr("PR"),
                    icon: "arrow.triangle.pull",
                    active: activePanel == .pr
                ) {
                    togglePanel(.pr)
                    if activePanel == .pr {
                        Task { await refreshScopedCollabMetadata() }
                    }
                }

                Menu {
                    Button(OrbitL10n.tr("New Branch…")) {
                        isBranchAlertPresented = true
                    }
                    Button(OrbitL10n.tr("Checkout main")) {
                        Task { await checkoutBranchScoped(branch: "main", create: false) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Branch"))
                            .font(OrbitTypography.meta(.semibold))
                    }
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 11)
                    .frame(minHeight: 34)
                    .background(palette.subtleFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.bottom, OrbitSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .disabled(isMutating || store.gitWriteBusy)
        .opacity((isMutating || store.gitWriteBusy) ? 0.65 : 1.0)
    }

    private func togglePanel(_ target: ActiveInlinePanel) {
        OrbitHaptics.trigger(.selection)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            activePanel = (activePanel == target) ? nil : target
        }
    }

    private func gitActionChip(
        _ title: String,
        icon: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(OrbitTypography.meta(.semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(active ? palette.onPrimary : palette.fgPrimary)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(active ? palette.primary : palette.subtleFill, in: Capsule())
            .overlay(
                Capsule().strokeBorder(active ? Color.clear : palette.hairline, lineWidth: 0.5)
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
