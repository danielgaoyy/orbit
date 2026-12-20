import AppKit
import Foundation
import SwiftUI

enum OrbitInstructionsSubMode: String, CaseIterable, Identifiable {
    case instructions
    case pathRules

    var id: String { rawValue }
    var title: String {
        switch self {
        case .instructions: return OrbitL10n.tr("AGENTS.md & Instructions")
        case .pathRules: return OrbitL10n.tr("Path-Scoped Rules")
        }
    }
}

// MARK: - 8. OrbitMacSettingsContextSkillsHooksView (Skills | AGENTS.md & Rules | Memory | Lifecycle Hooks)

public struct OrbitMacSettingsContextSkillsHooksView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    var highlightedSettingId: String? = nil
    var jumpNonce: UInt64 = 0
    var requestedSubTab: OrbitSettingsSubTabTarget? = nil

    private enum SubTab: String, CaseIterable, Identifiable {
        case skills
        case instructionsAndRules
        case memory
        case hooks

        var id: String { rawValue }
        var title: String {
            switch self {
            case .skills: return OrbitL10n.tr("Skills")
            case .instructionsAndRules: return OrbitL10n.tr("AGENTS.md & Rules")
            case .memory: return OrbitL10n.tr("Memory")
            case .hooks: return OrbitL10n.tr("Lifecycle Hooks")
            }
        }
    }

    @Environment(\.orbitPalette) private var palette
    private let l10n = OrbitLocalizationState.shared

    @State private var activeTab: SubTab = .skills
    @State private var instructionsMode: OrbitInstructionsSubMode = .instructions
    @State private var selectedWorkspaceCwd: String = ""

    public init(
        store: OrbitMacAppStore,
        hostId: String?,
        highlightedSettingId: String? = nil,
        jumpNonce: UInt64 = 0,
        requestedSubTab: OrbitSettingsSubTabTarget? = nil
    ) {
        self.store = store
        self.hostId = hostId
        self.highlightedSettingId = highlightedSettingId
        self.jumpNonce = jumpNonce
        self.requestedSubTab = requestedSubTab
    }

    private var resolvedHostId: String? {
        OrbitSettingsHostScope.resolveHostId(explicit: hostId, store: store)
    }

    public var body: some View {
        let _ = l10n.revision

        Group {
            if let hid = resolvedHostId {
                let workspaces = OrbitSettingsHostScope.workspaceOptions(for: hid, store: store)
                let isLocal = store.isHostLocal(hid)

                OrbitSettingsScrollContainer(
                    highlightedSettingId: highlightedSettingId == "context.workspace" ? highlightedSettingId : nil,
                    jumpNonce: jumpNonce
                ) {
                    VStack(spacing: 0) {
                        VStack(spacing: 8) {
                            HStack(spacing: 12) {
                                Picker("", selection: $activeTab) {
                                    ForEach(SubTab.allCases) { tab in
                                        Text(tab.title).tag(tab)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .frame(maxWidth: 520)
                                Spacer()
                            }

                            HStack(spacing: 8) {
                                Image(systemName: "folder")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgMuted)
                                Text(OrbitL10n.tr("Workspace"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.fgSecondary)
                                if !workspaces.isEmpty {
                                    Picker("", selection: $selectedWorkspaceCwd) {
                                        ForEach(workspaces, id: \.self) { path in
                                            Text(OrbitPathLogic.compactPath(path)).tag(path)
                                        }
                                        if !selectedWorkspaceCwd.isEmpty && !workspaces.contains(selectedWorkspaceCwd) {
                                            Text(OrbitPathLogic.compactPath(selectedWorkspaceCwd)).tag(selectedWorkspaceCwd)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 340)
                                } else {
                                    TextField(OrbitL10n.tr("/path/to/workspace"), text: $selectedWorkspaceCwd)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(maxWidth: 340)
                                }
                                if isLocal {
                                    Button(OrbitL10n.tr("Browse…")) {
                                        let capturedHostId = hid
                                        Task { @MainActor in
                                            if let chosen = await OrbitSettingsFilePanel.chooseOpenPath(
                                                canChooseDirectories: true,
                                                canChooseFiles: false
                                            ), OrbitSettingsHostScope.isActiveHost(capturedHostId, resolvedHostId: resolvedHostId, store: store) {
                                                selectedWorkspaceCwd = chosen
                                            }
                                        }
                                    }
                                    .controlSize(.small)
                                }
                                Spacer()
                            }
                            .orbitSettingsScrollAnchor("context.workspace", highlightedId: highlightedSettingId)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 10)
                        .background(.bar)

                        OrbitMacHairline()

                        switch activeTab {
                        case .skills:
                            OrbitSkillsManagementTab(
                                store: store,
                                hostId: hid,
                                cwd: selectedWorkspaceCwd,
                                highlightedSettingId: highlightedSettingId,
                                jumpNonce: jumpNonce
                            )
                        case .instructionsAndRules:
                            OrbitInstructionsAndPathRulesTab(
                                store: store,
                                hostId: hid,
                                cwd: selectedWorkspaceCwd,
                                mode: $instructionsMode,
                                highlightedSettingId: highlightedSettingId,
                                jumpNonce: jumpNonce
                            )
                        case .memory:
                            OrbitProjectMemoryTab(
                                store: store,
                                hostId: hid,
                                cwd: selectedWorkspaceCwd,
                                highlightedSettingId: highlightedSettingId,
                                jumpNonce: jumpNonce
                            )
                        case .hooks:
                            OrbitLifecycleHooksTab(
                                store: store,
                                hostId: hid,
                                cwd: selectedWorkspaceCwd,
                                highlightedSettingId: highlightedSettingId,
                                jumpNonce: jumpNonce
                            )
                        }
                    }
                }
                .onAppear {
                    applyRequestedSubTabIfNeeded()
                    resolveWorkspaceForCurrentHost(workspaces: workspaces)
                }
                .onChange(of: requestedSubTab) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: jumpNonce) { _, _ in
                    applyRequestedSubTabIfNeeded()
                }
                .onChange(of: hid) { _, nextHid in
                    let nextWorkspaces = OrbitSettingsHostScope.workspaceOptions(for: nextHid, store: store)
                    resolveWorkspaceForCurrentHost(workspaces: nextWorkspaces)
                }
                .onChange(of: workspaces) { _, nextWorkspaces in
                    resolveWorkspaceForCurrentHost(workspaces: nextWorkspaces)
                }
            } else {
                OrbitSettingsEmptyHostPlaceholder(
                    title: OrbitL10n.tr("No Host Selected"),
                    subtitle: OrbitL10n.tr("Connect a host to edit skills, AGENTS.md, path-scoped rules, project memory, and lifecycle hooks.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resolveWorkspaceForCurrentHost(workspaces: [String]) {
        if selectedWorkspaceCwd.isEmpty
            || selectedWorkspaceCwd == "~"
            || (!workspaces.isEmpty && !workspaces.contains(selectedWorkspaceCwd)) {
            selectedWorkspaceCwd = workspaces.first ?? "~"
        }
    }

    private func applyRequestedSubTabIfNeeded() {
        guard let requestedSubTab else { return }
        switch requestedSubTab {
        case .managedSkills:
            activeTab = .skills
        case .instructions:
            activeTab = .instructionsAndRules
            instructionsMode = .instructions
        case .pathRules:
            activeTab = .instructionsAndRules
            instructionsMode = .pathRules
        case .projectMemory:
            activeTab = .memory
        case .lifecycleHooks:
            activeTab = .hooks
        default:
            break
        }
    }
}
