import AppKit
import Foundation
import SwiftUI

// MARK: - Compact Changed-File Picker Popover (<= 280pt, Tauri Parity)

struct OrbitReviewFilePickerPopover: View {
    let rawFiles: [FfiDiffFile]
    @Binding var filterQuery: String
    @Binding var showAllFiles: Bool
    @Binding var selectedFilePath: String?
    let viewedPaths: Set<String>
    let untrackedPaths: Set<String>
    let palette: OrbitPalette
    let onSelectFile: (FfiDiffFile) -> Void
    let onSelectAll: () -> Void

    @State private var hoveredPath: String? = nil

    private var filtered: [FfiDiffFile] {
        let q = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return rawFiles }
        return rawFiles.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter changed files…"),
                text: $filterQuery,
                palette: palette
            )

            Button {
                onSelectAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showAllFiles ? "checkmark" : "square.stack.3d.up")
                        .font(.system(size: 11, weight: showAllFiles ? .semibold : .regular))
                        .foregroundStyle(showAllFiles ? palette.fgPrimary : palette.fgMuted)
                        .frame(width: 14)

                    Text(OrbitL10n.fmt("All Files (%d)", filtered.count))
                        .font(.system(size: 13, weight: showAllFiles ? .semibold : .regular))
                        .foregroundStyle(palette.fgPrimary)

                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    showAllFiles ? palette.activeRowFill : (hoveredPath == "__all__" ? palette.subtleFill : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                    return
                }
                hoveredPath = hovering ? "__all__" : (hoveredPath == "__all__" ? nil : hoveredPath)
            }

            OrbitMacHairline()

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No matching changed files"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered, id: \.path) { file in
                            let isSelected = !showAllFiles && selectedFilePath == file.path
                            let isViewed = viewedPaths.contains(file.path)
                            let isUntracked = untrackedPaths.contains(file.path)

                            Button {
                                onSelectFile(file)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(
                                        systemName: isViewed
                                            ? "checkmark.circle.fill"
                                            : OrbitFileTreeModel.sfSymbolName(forFilename: OrbitPathLogic.basename(file.path))
                                    )
                                    .font(.system(size: 11))
                                    .foregroundStyle(isViewed ? palette.direct : palette.fgMuted)
                                    .frame(width: 14)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(OrbitPathLogic.basename(file.path))
                                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        let dir = (file.path as NSString).deletingLastPathComponent
                                        if !dir.isEmpty && dir != "." {
                                            Text(dir)
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.fgFaint)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer(minLength: 4)

                                    if isUntracked {
                                        Text("U")
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(palette.warning)
                                    }

                                    Text("+\(file.additions)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.added)

                                    Text("-\(file.deletions)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.removed)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected
                                        ? palette.activeRowFill
                                        : (hoveredPath == file.path ? palette.subtleFill : Color.clear),
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onHover { hovering in
                                if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                                    return
                                }
                                hoveredPath = hovering ? file.path : (hoveredPath == file.path ? nil : hoveredPath)
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(10)
        .frame(width: 320)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
    }
}

// MARK: - Native Git Branch Switcher Popover (<= 280pt, Strictly Scoped to `(hostId, cwd)`)

struct OrbitMacGitBranchSwitcherPopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String
    let currentBranch: String?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var query: String = ""
    @State private var newBranchName: String = ""
    @State private var showCreateForm: Bool = false
    @State private var isLoading: Bool = false
    @State private var isSwitching: Bool = false
    @State private var hoveredBranchKey: String? = nil
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isCreateFocused: Bool

    private var wsKey: String {
        OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let allBranches = store.workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
        let ordered = OrbitBranchPickerLogic.filterAndOrderBranches(allBranches, query: query)
        let eligibility = OrbitBranchPickerLogic.canOfferCreateBranch(query: query, branches: allBranches)

        let localNames = Set(allBranches.map(\.name))
        let remoteTrackingRefs: [String] = {
            var seen: Set<String> = []
            var refs: [String] = []
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            for branch in allBranches {
                if let upstream = branch.upstream?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !upstream.isEmpty,
                   seen.insert(upstream).inserted
                {
                    if needle.isEmpty || upstream.lowercased().contains(needle) {
                        refs.append(upstream)
                    }
                }
            }
            return refs
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                Text(OrbitL10n.tr("Switch Branch"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isLoading || isSwitching {
                    OrbitMacActivitySpinner(.inline)
                }
            }

            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Search or new branch…"),
                text: $query,
                palette: palette,
                isFocused: $isSearchFocused,
                onSubmit: {
                    if let first = ordered.first(where: { !$0.isCurrent && $0.worktreePath == nil }) {
                        switchToBranch(first.name, create: false)
                    } else if eligibility.canCreate {
                        switchToBranch(eligibility.normalizedName, create: true)
                    }
                }
            )

            if eligibility.canCreate {
                Button {
                    switchToBranch(eligibility.normalizedName, create: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgPrimary)
                        Text(OrbitL10n.fmt("Create \"%@\"", eligibility.normalizedName))
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(palette.activeRowFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isSwitching)
            } else if let reason = eligibility.invalidReason {
                Text(
                    reason == .whitespace
                        ? OrbitL10n.tr("Branch names cannot contain spaces.")
                        : OrbitL10n.tr("Invalid Git branch name.")
                )
                .font(.system(size: 11))
                .foregroundStyle(palette.warning)
            }

            OrbitMacHairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if ordered.isEmpty && remoteTrackingRefs.isEmpty {
                        Text(isLoading ? OrbitL10n.tr("Loading branches…") : OrbitL10n.tr("No matching branches"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        if !ordered.isEmpty {
                            Text(OrbitL10n.tr("Local"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 2)

                            ForEach(ordered, id: \.name) { branch in
                                let isCurrent = branch.isCurrent || branch.name == currentBranch
                                let blockedByWorktree = !isCurrent && (branch.worktreePath?.isEmpty == false)

                                Button {
                                    guard !isCurrent && !blockedByWorktree else { return }
                                    switchToBranch(branch.name, create: false)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: isCurrent ? "checkmark" : "arrow.triangle.branch")
                                            .font(.system(size: 11, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? palette.direct : palette.fgMuted)
                                            .frame(width: 14)

                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(branch.name)
                                                .font(.system(size: 11, weight: isCurrent ? .semibold : .regular, design: .monospaced))
                                                .foregroundStyle(blockedByWorktree ? palette.fgMuted : palette.fgPrimary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)

                                            if let wt = branch.worktreePath, !wt.isEmpty {
                                                Text("\(OrbitL10n.tr("Worktree:")) \(OrbitBranchPickerLogic.formatWorktreeShortPath(wt))")
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.warning)
                                                    .lineLimit(1)
                                            } else if let upstream = branch.upstream, !upstream.isEmpty {
                                                Text(upstream)
                                                    .font(.system(size: 11, design: .monospaced))
                                                    .foregroundStyle(palette.fgFaint)
                                                    .lineLimit(1)
                                            }
                                        }

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(
                                        isCurrent
                                            ? palette.activeRowFill
                                            : (hoveredBranchKey == "local::\(branch.name)" && !blockedByWorktree ? palette.subtleFill : Color.clear),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching || blockedByWorktree)
                                .onHover { hovering in
                                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                                        return
                                    }
                                    let key = "local::\(branch.name)"
                                    hoveredBranchKey = hovering ? key : (hoveredBranchKey == key ? nil : hoveredBranchKey)
                                }
                            }
                        }

                        if !remoteTrackingRefs.isEmpty {
                            Text(OrbitL10n.tr("Remote"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                                .padding(.horizontal, 4)
                                .padding(.top, 6)

                            ForEach(remoteTrackingRefs, id: \.self) { remoteRef in
                                let leafName = remoteRef.split(separator: "/", maxSplits: 1).last.map(String.init) ?? remoteRef
                                let hasLocal = localNames.contains(leafName)

                                Button {
                                    if hasLocal {
                                        switchToBranch(leafName, create: false)
                                    } else {
                                        switchToBranch(leafName, create: true, startPoint: remoteRef)
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "cloud")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.fgMuted)
                                            .frame(width: 14)

                                        Text(remoteRef)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 5)
                                    .background(
                                        hoveredBranchKey == "remote::\(remoteRef)" ? palette.subtleFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isSwitching)
                                .onHover { hovering in
                                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                                        return
                                    }
                                    let key = "remote::\(remoteRef)"
                                    hoveredBranchKey = hovering ? key : (hoveredBranchKey == key ? nil : hoveredBranchKey)
                                }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 220)

            OrbitMacHairline()

            if showCreateForm {
                let validation = OrbitBranchPickerLogic.canOfferCreateBranch(query: newBranchName, branches: allBranches)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("feat/new-branch"), text: $newBranchName)
                            .font(.system(size: 11, design: .monospaced))
                            .focused($isCreateFocused)
                            .orbitQuietFieldChrome(
                                palette: palette,
                                height: 26,
                                cornerRadius: 6,
                                horizontalPadding: 7,
                                isFocused: isCreateFocused
                            )
                            .onAppear {
                                isCreateFocused = true
                            }
                            .onSubmit {
                                guard validation.canCreate else { return }
                                switchToBranch(validation.normalizedName, create: true)
                            }

                        Button(OrbitL10n.tr("Create")) {
                            guard validation.canCreate else { return }
                            switchToBranch(validation.normalizedName, create: true)
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        .disabled(isSwitching || !validation.canCreate)
                    }

                    if validation.exactMatchExists {
                        Text(OrbitL10n.tr("A branch with this name already exists."))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.warning)
                    } else if let reason = validation.invalidReason {
                        Text(
                            reason == .whitespace
                                ? OrbitL10n.tr("Branch names cannot contain spaces.")
                                : OrbitL10n.tr("Invalid Git branch name.")
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    }
                }
            } else {
                Button {
                    showCreateForm = true
                    if !query.isEmpty && newBranchName.isEmpty {
                        newBranchName = query.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    isCreateFocused = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(OrbitL10n.tr("Create New Branch…"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Spacer()
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onAppear {
            isSearchFocused = true
            refreshBranches()
        }
    }

    private func refreshBranches() {
        isLoading = true
        Task { @MainActor in
            defer { isLoading = false }
            _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
        }
    }

    private func switchToBranch(_ branch: String, create: Bool, startPoint: String? = nil) {
        isSwitching = true
        Task { @MainActor in
            defer { isSwitching = false }
            if await OrbitScopedGitCoordinator.checkoutBranch(
                store: store,
                hostId: hostId,
                cwd: cwd,
                branch: branch,
                create: create,
                startPoint: startPoint
            ) {
                onDismiss()
            }
        }
    }
}

// MARK: - Stash Popover + Collapsible Rebase Onto Picker (<= 280pt, Strictly Scoped to `(hostId, cwd)`)

struct OrbitMacGitStashAndRebasePopover: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let hostId: String
    let cwd: String
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var stashMessage: String = ""
    @State private var includeUntracked: Bool = true
    @State private var pendingDropRef: String?
    @State private var showRebaseSection: Bool = false
    @State private var rebaseTargetRef: String = ""
    @State private var isBusy: Bool = false

    private var wsKey: String {
        OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: cwd)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let branches = store.workbench.gitBranchesByWorkspaceKey[wsKey] ?? []
        let stashes = store.workbench.gitStashesByWorkspaceKey[wsKey] ?? []

        VStack(alignment: .leading, spacing: 8) {
            Text(OrbitL10n.tr("Git Stashes"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField(OrbitL10n.tr("Optional message…"), text: $stashMessage)
                        .font(.system(size: 13))
                        .orbitQuietFieldChrome(palette: palette, height: 26, cornerRadius: 6, horizontalPadding: 7)
                    Button(OrbitL10n.tr("Stash")) {
                        pushStash()
                    }
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .disabled(isBusy)
                }
                Toggle(OrbitL10n.tr("Include untracked files"), isOn: $includeUntracked)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.system(size: 11))
            }

            OrbitMacHairline()

            if stashes.isEmpty {
                Text(OrbitL10n.tr("No stashes saved"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(stashes, id: \.stashRef) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 5) {
                                    Text(entry.stashRef)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    if let branch = entry.branch, !branch.isEmpty {
                                        Text(branch)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                Text(entry.message)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(2)

                                HStack(spacing: 6) {
                                    Button(OrbitL10n.tr("Apply")) {
                                        popOrApplyStash(entry: entry, drop: false)
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Button(OrbitL10n.tr("Pop")) {
                                        popOrApplyStash(entry: entry, drop: true)
                                    }
                                    .controlSize(.mini)
                                    .disabled(isBusy)

                                    Spacer()

                                    if pendingDropRef == entry.stashRef {
                                        Button(OrbitL10n.tr("Confirm"), role: .destructive) {
                                            pendingDropRef = nil
                                            dropStash(entry: entry)
                                        }
                                        .controlSize(.mini)
                                        Button(OrbitL10n.tr("Cancel")) {
                                            pendingDropRef = nil
                                        }
                                        .controlSize(.mini)
                                    } else {
                                        Button(OrbitL10n.tr("Drop"), role: .destructive) {
                                            pendingDropRef = entry.stashRef
                                        }
                                        .controlSize(.mini)
                                        .disabled(isBusy)
                                    }
                                }
                            }
                            .padding(8)
                            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 180)
            }

            OrbitMacHairline()

            DisclosureGroup(OrbitL10n.tr("Rebase Onto…"), isExpanded: $showRebaseSection) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField(OrbitL10n.tr("origin/main"), text: $rebaseTargetRef)
                            .font(.system(size: 11, design: .monospaced))
                            .orbitQuietFieldChrome(palette: palette, height: 26, cornerRadius: 6, horizontalPadding: 7)
                        Button(OrbitL10n.tr("Rebase")) {
                            startRebase()
                        }
                        .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                        .disabled(isBusy || rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if !branches.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 4) {
                                ForEach(branches.filter { !$0.isCurrent }.prefix(8), id: \.name) { branch in
                                    Button(branch.name) {
                                        rebaseTargetRef = branch.name
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(.top, 6)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.fgSecondary)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.drawer)
        .environment(\.orbitPalette, palette)
        .onAppear {
            Task { @MainActor in
                _ = await OrbitScopedGitCoordinator.refreshStashesAndConflicts(store: store, hostId: hostId, cwd: cwd)
                _ = await OrbitScopedGitCoordinator.fetchBranches(store: store, hostId: hostId, cwd: cwd)
            }
        }
    }

    private func pushStash() {
        guard !hostId.isEmpty, !cwd.isEmpty else { return }
        let cleanMsg = stashMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let untracked = includeUntracked
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            await store.gitStashPush(
                message: cleanMsg.isEmpty ? nil : cleanMsg,
                includeUntracked: untracked,
                hostId: hostId,
                cwd: cwd
            )
            stashMessage = ""
            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
        }
    }

    private func popOrApplyStash(entry: GitStashEntry, drop: Bool) {
        guard !hostId.isEmpty, !cwd.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            await store.gitStashPopOrApply(
                stashRef: entry.stashRef,
                drop: drop,
                expectedOid: entry.oid,
                hostId: hostId,
                cwd: cwd
            )
            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
        }
    }

    private func dropStash(entry: GitStashEntry) {
        guard !hostId.isEmpty, !cwd.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            await store.gitStashDrop(
                stashRef: entry.stashRef,
                expectedOid: entry.oid,
                hostId: hostId,
                cwd: cwd
            )
        }
    }

    private func startRebase() {
        guard !hostId.isEmpty, !cwd.isEmpty else { return }
        let target = rebaseTargetRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        isBusy = true
        Task { @MainActor in
            defer { isBusy = false }
            await store.gitRebaseOnto(baseRef: target, hostId: hostId, cwd: cwd)
            OrbitScopedGitCoordinator.refreshBothModes(store: store, hostId: hostId, cwd: cwd)
            onDismiss()
        }
    }
}
