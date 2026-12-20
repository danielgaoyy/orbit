import Foundation

// MARK: - Git Write, Stash, Rebase, Conflicts & Pull Request Store Extensions

extension OrbitIosStore {
    private func isCurrentActiveGitWriteTarget(
        core: OrbitMobileCore,
        hostId: String,
        hostEpoch: UInt64,
        cwd: String
    ) -> Bool {
        self.core === core
            && self.selectedHostId == hostId
            && self.hostSelectionEpoch == hostEpoch
            && OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd)
    }

    public func refreshGitWriteMetadata() {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteMetadataGeneration &+= 1
        let generation = gitWriteMetadataGeneration
        Task { @MainActor [weak self] in
            let fetched: (GitPrStatus?, [GitStashEntry], [GitConflictFile], GitRebaseStatus?) =
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    let pr = try? core.gitPrStatus(hostId: hid, cwd: cwd)
                    let stashes = (try? core.gitStashList(hostId: hid, cwd: cwd))?.entries ?? []
                    let conflicts = (try? core.gitConflicts(hostId: hid, cwd: cwd))?.files ?? []
                    let rebase = try? core.gitRebaseStatus(hostId: hid, cwd: cwd)
                    return (pr, stashes, conflicts, rebase)
                }
            guard let self,
                  self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd),
                  self.gitWriteMetadataGeneration == generation else { return }
            self.gitPrStatus = fetched.0
            self.gitStashes = fetched.1
            self.gitConflicts = fetched.2
            self.gitRebaseStatus = fetched.3
        }
    }

    public func gitStage(paths: [String], all: Bool = false) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStagePaths(hostId: hid, cwd: cwd, paths: paths, all: all)
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticLight()
                self.refreshGitReview()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func gitUnstage(paths: [String], all: Bool = false) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitUnstagePaths(hostId: hid, cwd: cwd, paths: paths, all: all)
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticLight()
                self.refreshGitReview()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func generateGitCommitMessage() async -> String? {
        guard let core, let hid = selectedHostId else { return nil }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        do {
            let generated: GitGeneratedCommitMessage = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.gitGenerateCommitMessage(hostId: hid, cwd: cwd)
            }
            guard isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else {
                return nil
            }
            gitWriteBusy = false
            hapticLight()
            return generated.message
        } catch {
            guard isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else {
                return nil
            }
            gitWriteBusy = false
            gitWriteError = OrbitErrorFormatter.humanize(error)
            return nil
        }
    }

    public func commitGitChanges(message: String, amend: Bool = false, onSuccess: (() -> Void)? = nil) {
        guard let core, let hid = selectedHostId else { return }
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                let res: GitCommitResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitCommit(hostId: hid, cwd: cwd, message: trimmed, amend: amend)
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticSuccess()
                self.showToast("Committed \(res.shortSha)")
                self.refreshGitReview()
                self.refreshGitWriteMetadata()
                onSuccess?()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func saveGitStash(message: String?, includeUntracked: Bool) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        let cleanMsg = message?.trimmingCharacters(in: .whitespacesAndNewlines)
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStashSave(
                        hostId: hid,
                        cwd: cwd,
                        message: (cleanMsg?.isEmpty == false) ? cleanMsg : nil,
                        includeUntracked: includeUntracked
                    )
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticSuccess()
                self.showToast("Saved stash")
                self.refreshGitReview()
                self.refreshGitWriteMetadata()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func applyGitStash(_ entry: GitStashEntry, pop: Bool) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    if pop {
                        return try core.gitStashPop(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                    } else {
                        return try core.gitStashApply(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                    }
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticSuccess()
                self.showToast(pop ? "Popped stash" : "Applied stash")
                self.refreshGitReview()
                self.refreshGitWriteMetadata()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func dropGitStash(_ entry: GitStashEntry) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitStashDrop(hostId: hid, cwd: cwd, stashRef: entry.stashRef, expectedOid: entry.oid)
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticMedium()
                self.refreshGitWriteMetadata()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func createGitPullRequest(
        title: String,
        body: String,
        base: String?,
        draft: Bool,
        onCreated: ((GitCreatePrResult) -> Void)? = nil
    ) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanBase = base?.trimmingCharacters(in: .whitespacesAndNewlines)
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                let res: GitCreatePrResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitCreatePr(
                        hostId: hid,
                        cwd: cwd,
                        title: cleanTitle,
                        body: body,
                        base: (cleanBase?.isEmpty == false) ? cleanBase : nil,
                        draft: draft
                    )
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticSuccess()
                self.showToast("PR created")
                self.refreshGitWriteMetadata()
                onCreated?(res)
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func resolveGitConflict(
        file: GitConflictFile,
        blockIndex: UInt32? = nil,
        resolution: GitConflictResolution
    ) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.gitResolveConflict(
                        hostId: hid,
                        cwd: cwd,
                        path: file.path,
                        blockIndex: blockIndex,
                        resolution: resolution,
                        autoStage: true,
                        expectedSha256: file.contentSha256
                    )
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticSuccess()
                self.refreshGitReview()
                self.refreshGitWriteMetadata()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    public func performGitRebaseAction(_ action: String, ontoRef: String? = nil) {
        guard let core, let hid = selectedHostId else { return }
        let cwd = activeCwd
        let hostEpoch = hostSelectionEpoch
        let expectedStep = gitRebaseStatus?.currentStep
        gitWriteBusy = true
        gitWriteError = nil
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    switch action {
                    case "start":
                        if let ref = ontoRef?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
                            _ = try core.gitRebaseStart(hostId: hid, cwd: cwd, ontoRef: ref)
                        }
                    case "continue":
                        _ = try core.gitRebaseContinue(hostId: hid, cwd: cwd)
                    case "skip":
                        _ = try core.gitRebaseSkip(hostId: hid, cwd: cwd, expectedStep: expectedStep)
                    case "abort":
                        _ = try core.gitRebaseAbort(hostId: hid, cwd: cwd)
                    default:
                        break
                    }
                }
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.hapticMedium()
                self.refreshGitReview()
                self.refreshGitWriteMetadata()
            } catch {
                guard let self,
                      self.isCurrentActiveGitWriteTarget(core: core, hostId: hid, hostEpoch: hostEpoch, cwd: cwd) else { return }
                self.gitWriteBusy = false
                self.gitWriteError = OrbitErrorFormatter.humanize(error)
            }
        }
    }

    /// Runs a quick git command (like `git push` or `git checkout -b <branch>`) in the active host PTY terminal.
    public func runGitCommandInTerminal(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let hid = selectedHostId else { return }
        let epoch = hostSelectionEpoch
        openTerminal()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self,
                  self.selectedHostId == hid,
                  self.hostSelectionEpoch == epoch,
                  self.activeSheet?.isPty == true else { return }
            self.sendTerminalKeys(trimmed + "\r")
        }
    }
}
