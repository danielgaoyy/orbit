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

}
