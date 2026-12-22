import AppKit
import OrbitAppleCore
import OrbitAppleDesign
import OrbitCoreFFI
import SwiftUI

// MARK: - Draft Agent Profile Descriptor

/// Lightweight host Agent Profile option surfaced in draft sessions when saved profiles exist.
public struct OrbitMacAgentProfileOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let provider: FfiProviderKind
    public let acpAgentId: String?
    public let model: String?
    public let effort: FfiReasoningEffort?
    public let fastMode: Bool
    public let mode: FfiSessionMode

    public init(
        id: String,
        name: String,
        provider: FfiProviderKind,
        acpAgentId: String? = nil,
        model: String? = nil,
        effort: FfiReasoningEffort? = nil,
        fastMode: Bool = false,
        mode: FfiSessionMode = .default
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.acpAgentId = acpAgentId
        self.model = model
        self.effort = effort
        self.fastMode = fastMode
        self.mode = mode
    }
}

// MARK: - Native AppKit NSMenu Cascading Model + Thinking Effort Controller (3-Level Antigravity, Custom Agents/Hermes, Profiles)

/// Action payload attached to leaf `NSMenuItem` rows inside the native model/effort menu tree.
final class OrbitMacModelEffortMenuActionPayload: NSObject {
    enum Kind {
        case selectModelAndEffort(
            provider: FfiProviderKind,
            modelId: String,
            effort: FfiReasoningEffort?,
            fastMode: Bool?
        )
        case toggleFastMode(
            provider: FfiProviderKind,
            modelId: String,
            effort: FfiReasoningEffort?,
            isModelActive: Bool,
            nextEnabled: Bool
        )
        case selectAcpAgentAndModel(
            acpAgentId: String,
            modelId: String?
        )
        case selectProfile(OrbitMacAgentProfileOption)
        case openAcpHermesPopover
        case openHermesCredentialsSettings
    }

    let kind: Kind

    init(kind: Kind) {
        self.kind = kind
    }
}

/// Builds and presents a stock AppKit `NSMenu` (automatic macOS 26 Liquid Glass / macOS 14–15
/// vibrancy, native `NSMenuItem.sectionHeader`, single-line Level-1 model items, native leading
/// checkmarks, Level-2 thinking/Fast submenus, Level-3 Antigravity Orchestrator grouping,
/// optional draft Profiles, and installed Custom Agents / Hermes submenus).
@MainActor
final class OrbitMacModelEffortMenuController: NSObject {
    private weak var activeStore: OrbitMacAppStore?
    private var activeProfileSelectionHandler: ((OrbitMacAgentProfileOption) -> Void)?
    private var activeOpenAcpPopoverHandler: (() -> Void)?

    /// Resolves host Custom Agent / Hermes availability by reading the target host's ACP agents and
    /// merging live `composerParity.acpAgentsByHost[hostId]` entries so refreshed model lists are never dropped.
    static func resolvedHostAcpAgents(
        for store: OrbitMacAppStore,
        hostId explicitHostId: String? = nil
    ) -> [FfiAcpAgentAvailability] {
        let resolvedHostId = explicitHostId ?? store.activeComposerHostId
        let base: [FfiAcpAgentAvailability] = {
            if let explicitHostId {
                return store.fleet.hostDetailsById[explicitHostId]?.acpAgents ?? []
            }
            return store.activeHostAcpAgents
        }()
        guard let hostId = resolvedHostId,
              let parity = store.composerParity.acpAgentsByHost[hostId],
              !parity.isEmpty else {
            return base
        }
        if base.isEmpty {
            return parity
        }
        var parityById: [String: FfiAcpAgentAvailability] = [:]
        parityById.reserveCapacity(parity.count)
        for item in parity {
            parityById[item.spec.id] = item
        }
        var merged: [FfiAcpAgentAvailability] = []
        merged.reserveCapacity(max(base.count, parity.count))
        var seen: Set<String> = []
        for entry in base {
            seen.insert(entry.spec.id)
            if let fresh = parityById[entry.spec.id],
               fresh.availableModels.count >= entry.availableModels.count {
                merged.append(fresh)
            } else {
                merged.append(entry)
            }
        }
        for item in parity where seen.insert(item.spec.id).inserted {
            merged.append(item)
        }
        return merged
    }

    /// Builds a pure native AppKit `NSMenu` tree for the active Composer context.
    func buildMenu(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        displayScale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2.0,
        profiles: [OrbitMacAgentProfileOption] = [],
        selectedProfileId: String? = nil,
        onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)? = nil,
        onOpenAcpHermesPopover: (() -> Void)? = nil
    ) -> NSMenu {
        activeStore = store
        activeProfileSelectionHandler = onSelectProfile
        activeOpenAcpPopoverHandler = onOpenAcpHermesPopover

        let rootMenu = NSMenu(title: OrbitL10n.tr("Model"))
        rootMenu.autoenablesItems = false

        let activeAgent = store.activeAgent
        let catalogs = store.providerCatalogs(forHostId: store.activeComposerHostId)
        let activeProvider = activeAgent?.provider ?? store.draftProvider
        let hostAcpAgents = Self.resolvedHostAcpAgents(for: store)
        let installedAcpAgents = OrbitMacComposerLogic.installedAcpAgents(from: hostAcpAgents)
        let activeCatalog = catalogs.first(where: { $0.provider == activeProvider })
        let presentation = OrbitMacComposerLogic.resolveModelPresentation(
            provider: activeProvider,
            rawModel: activeAgent?.model ?? store.draftModel,
            providerLabel: activeAgent?.providerLabel,
            activeEffort: activeAgent?.effort ?? store.draftEffort,
            activeFastMode: activeAgent?.fastMode ?? store.draftFastMode,
            catalog: activeCatalog,
            acpAgentId: activeAgent?.acpAgentId ?? store.draftAcpAgentId,
            acpAgents: hostAcpAgents
        )
        let activeModelId = presentation.modelId
        let activeEffort = presentation.effort
        let isFastActive = presentation.isFastActive
        let isDark = preferences.effectiveIsDark

        // 0. Optional Draft Agent Profiles section (only on draft sessions when profiles exist)
        if activeAgent == nil && !profiles.isEmpty {
            for profile in profiles {
                let profileItem = NSMenuItem(
                    title: profile.name,
                    action: #selector(handleMenuItemAction(_:)),
                    keyEquivalent: ""
                )
                profileItem.target = self
                profileItem.state = (selectedProfileId == profile.id) ? .on : .off
                profileItem.image = providerMenuImage(
                    provider: profile.provider,
                    displayScale: displayScale,
                    isDark: isDark
                )
                let metaParts = [
                    profile.model.map { OrbitMacComposerLogic.prettifyModelSlug($0, provider: profile.provider) },
                    OrbitMacComposerLogic.permissionModeLabel(profile.mode),
                ].compactMap { $0 }.filter { !$0.isEmpty }
                let meta = metaParts.joined(separator: " · ")
                if !meta.isEmpty {
                    if #available(macOS 14.4, *) {
                        profileItem.subtitle = meta
                    }
                    profileItem.toolTip = "\(profile.name) — \(meta)"
                }
                profileItem.representedObject = OrbitMacModelEffortMenuActionPayload(kind: .selectProfile(profile))
                rootMenu.addItem(profileItem)
            }
            rootMenu.addItem(.separator())
        }

        // 1. Active provider section: pure single-line Level-1 model items -> Level-2/Level-3 submenus
        if activeProvider == .acp {
            appendAcpItems(
                installedAcpAgents: installedAcpAgents,
                into: rootMenu,
                activeAcpAgentId: presentation.acpAgentId,
                activeModelId: activeModelId,
                isActiveSession: activeAgent != nil
            )
        } else {
            appendModelItems(
                for: activeProvider,
                into: rootMenu,
                store: store,
                activeProvider: activeProvider,
                activeModelId: activeModelId,
                activeEffort: activeEffort,
                isFastActive: isFastActive
            )
        }

        // 2. Draft new sessions with multiple providers (including installed Custom Agents / Hermes): native cascading provider submenus
        if activeAgent == nil {
            let hostInstalled = store.availableProviders(forHostId: store.activeComposerHostId)
            let otherProviders = OrbitMacComposerLogic.selectableProviders(
                from: catalogs,
                availableProviders: hostInstalled.isEmpty && installedAcpAgents.isEmpty ? nil : hostInstalled,
                currentProvider: activeProvider,
                acpAgents: hostAcpAgents
            ).filter { $0 != activeProvider }

            if !otherProviders.isEmpty {
                rootMenu.addItem(.separator())

                for provider in otherProviders {
                    let providerTitle: String = {
                        if provider == .acp && installedAcpAgents.count == 1 && installedAcpAgents[0].spec.id == "hermes" {
                            return "Hermes"
                        }
                        return OrbitMacComposerLogic.providerDisplayName(provider)
                    }()
                    let providerItem = NSMenuItem(title: providerTitle, action: nil, keyEquivalent: "")
                    providerItem.image = providerMenuImage(
                        provider: provider,
                        displayScale: displayScale,
                        isDark: isDark
                    )

                    let providerSubmenu = NSMenu(title: providerTitle)
                    providerSubmenu.autoenablesItems = false
                    if provider == .acp {
                        appendAcpItems(
                            installedAcpAgents: installedAcpAgents,
                            into: providerSubmenu,
                            activeAcpAgentId: presentation.acpAgentId,
                            activeModelId: activeModelId,
                            isActiveSession: false
                        )
                    } else {
                        appendModelItems(
                            for: provider,
                            into: providerSubmenu,
                            store: store,
                            activeProvider: activeProvider,
                            activeModelId: activeModelId,
                            activeEffort: activeEffort,
                            isFastActive: isFastActive
                        )
                    }
                    providerItem.submenu = providerSubmenu
                    rootMenu.addItem(providerItem)
                }
            }
        }

        return rootMenu
    }

    // MARK: - Private Native Menu Builders

    private func appendModelItems(
        for provider: FfiProviderKind,
        into menu: NSMenu,
        store: OrbitMacAppStore,
        activeProvider: FfiProviderKind,
        activeModelId: String?,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool
    ) {
        let catalog = store.providerCatalogs(forHostId: store.activeComposerHostId)
            .first(where: { $0.provider == provider })
        let entries = OrbitMacComposerLogic.buildGroupedModelPickerEntries(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activeModelId
        )

        for entry in entries {
            switch entry {
            case let .model(row):
                let item = buildModelRowMenuItem(
                    provider: provider,
                    row: row,
                    catalog: catalog,
                    activeProvider: activeProvider,
                    activeModelId: activeModelId,
                    activeEffort: activeEffort,
                    isFastActive: isFastActive
                )
                menu.addItem(item)

            case let .orchestratorGroup(_, label, children):
                // Antigravity 3-level Orchestrator cascading group:
                // Level-1 ("Orchestrator") -> Level-2 (resolved sibling models) -> Level-3 (thinking effort).
                let groupItem = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                let anyChildActive = provider == activeProvider && children.contains(where: { child in
                    activeModelId?.caseInsensitiveCompare(child.id) == .orderedSame
                })
                groupItem.state = anyChildActive ? .on : .off
                let groupSubmenu = NSMenu(title: label)
                groupSubmenu.autoenablesItems = false
                for child in children {
                    let childItem = buildModelRowMenuItem(
                        provider: provider,
                        row: child,
                        catalog: catalog,
                        activeProvider: activeProvider,
                        activeModelId: activeModelId,
                        activeEffort: activeEffort,
                        isFastActive: isFastActive
                    )
                    groupSubmenu.addItem(childItem)
                }
                groupItem.submenu = groupSubmenu
                menu.addItem(groupItem)
            }
        }
    }

    private func buildModelRowMenuItem(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        activeProvider: FfiProviderKind,
        activeModelId: String?,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool
    ) -> NSMenuItem {
        let isModelActive = provider == activeProvider
            && activeModelId?.caseInsensitiveCompare(row.id) == .orderedSame
        let fallbackEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activeEffort,
            catalogDefault: catalog?.configuredDefaultEffort
        )

        let item: NSMenuItem
        if row.hasFlyout {
            // Pure macOS HIG cascading parent: single-line model name only; hover opens Level-2 submenu.
            item = NSMenuItem(title: row.label, action: nil, keyEquivalent: "")
            item.submenu = buildThinkingSubmenu(
                provider: provider,
                row: row,
                isModelActive: isModelActive,
                activeEffort: activeEffort,
                isFastActive: isFastActive,
                fallbackEffort: fallbackEffort
            )
        } else {
            // Leaf model with no thinking options or Fast Mode: directly selectable.
            item = NSMenuItem(
                title: row.label,
                action: #selector(handleMenuItemAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = OrbitMacModelEffortMenuActionPayload(
                kind: .selectModelAndEffort(
                    provider: provider,
                    modelId: row.id,
                    effort: nil,
                    fastMode: false
                )
            )
        }

        item.state = isModelActive ? .on : .off
        if !row.description.isEmpty {
            item.toolTip = row.description
        }
        return item
    }

    private func appendAcpItems(
        installedAcpAgents: [FfiAcpAgentAvailability],
        into menu: NSMenu,
        activeAcpAgentId: String?,
        activeModelId: String?,
        isActiveSession: Bool
    ) {
        if installedAcpAgents.isEmpty {
            let emptyItem = NSMenuItem(
                title: OrbitL10n.tr("No installed custom agents"),
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        for availability in installedAcpAgents {
            let agentId = availability.spec.id
            let isHermes = agentId == "hermes"
            let displayName = isHermes ? "Hermes" : availability.spec.name
            let isSelectedAgent = activeAcpAgentId == agentId

            if isActiveSession && !isSelectedAgent {
                continue
            }

            if availability.availableModels.isEmpty {
                let agentItem = NSMenuItem(
                    title: displayName,
                    action: #selector(handleMenuItemAction(_:)),
                    keyEquivalent: ""
                )
                agentItem.target = self
                agentItem.state = isSelectedAgent ? .on : .off
                agentItem.representedObject = OrbitMacModelEffortMenuActionPayload(
                    kind: .selectAcpAgentAndModel(acpAgentId: agentId, modelId: nil)
                )
                menu.addItem(agentItem)
            } else {
                let agentItem = NSMenuItem(title: displayName, action: nil, keyEquivalent: "")
                agentItem.state = isSelectedAgent ? .on : .off
                let modelsMenu = NSMenu(title: displayName)
                modelsMenu.autoenablesItems = false
                for spec in availability.availableModels.prefix(24) {
                    let formattedName: String = isHermes
                        ? OrbitHermesAccountModels.formatModelDisplay(id: spec.id, label: spec.label).name
                        : (spec.label.isEmpty ? spec.id : spec.label)
                    let modelItem = NSMenuItem(
                        title: formattedName,
                        action: #selector(handleMenuItemAction(_:)),
                        keyEquivalent: ""
                    )
                    modelItem.target = self
                    modelItem.state = (isSelectedAgent && activeModelId?.caseInsensitiveCompare(spec.id) == .orderedSame) ? .on : .off
                    modelItem.toolTip = spec.id
                    modelItem.representedObject = OrbitMacModelEffortMenuActionPayload(
                        kind: .selectAcpAgentAndModel(acpAgentId: agentId, modelId: spec.id)
                    )
                    modelsMenu.addItem(modelItem)
                }
                if isHermes {
                    modelsMenu.addItem(.separator())
                    let credsItem = NSMenuItem(
                        title: OrbitL10n.tr("Configure Hermes Credentials…"),
                        action: #selector(handleMenuItemAction(_:)),
                        keyEquivalent: ""
                    )
                    credsItem.target = self
                    credsItem.image = NSImage(
                        systemSymbolName: "key.horizontal",
                        accessibilityDescription: OrbitL10n.tr("Configure Hermes Credentials…")
                    )
                    credsItem.representedObject = OrbitMacModelEffortMenuActionPayload(kind: .openHermesCredentialsSettings)
                    modelsMenu.addItem(credsItem)
                }
                agentItem.submenu = modelsMenu
                menu.addItem(agentItem)
            }
        }

        if activeOpenAcpPopoverHandler != nil {
            menu.addItem(.separator())
            let browseLabel = OrbitL10n.tr("Search Custom Agent & Hermes Models…")
            let browseItem = NSMenuItem(
                title: browseLabel,
                action: #selector(handleMenuItemAction(_:)),
                keyEquivalent: ""
            )
            browseItem.target = self
            browseItem.image = NSImage(
                systemSymbolName: "magnifyingglass",
                accessibilityDescription: browseLabel
            )
            browseItem.representedObject = OrbitMacModelEffortMenuActionPayload(kind: .openAcpHermesPopover)
            menu.addItem(browseItem)
        }
    }

    private func buildThinkingSubmenu(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        isModelActive: Bool,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool,
        fallbackEffort: FfiReasoningEffort?
    ) -> NSMenu {
        let submenu = NSMenu(title: OrbitL10n.tr("composer.thinkingHeader"))
        submenu.autoenablesItems = false

        if !row.thinkingOptions.isEmpty {
            for option in row.thinkingOptions {
                let isSelected = isModelActive && activeEffort == option.effort
                let optItem = NSMenuItem(
                    title: OrbitMacComposerLogic.effortLabel(option.effort),
                    action: #selector(handleMenuItemAction(_:)),
                    keyEquivalent: ""
                )
                optItem.target = self
                optItem.state = isSelected ? .on : .off
                optItem.representedObject = OrbitMacModelEffortMenuActionPayload(
                    kind: .selectModelAndEffort(
                        provider: provider,
                        modelId: row.id,
                        effort: option.effort,
                        fastMode: row.supportsFastMode ? nil : false
                    )
                )
                let desc = (option.description?.isEmpty == false)
                    ? (option.description ?? "")
                    : OrbitMacComposerLogic.effortDescription(option.effort)
                if !desc.isEmpty {
                    optItem.toolTip = desc
                }
                submenu.addItem(optItem)
            }
        }

        if row.supportsFastMode {
            if !row.thinkingOptions.isEmpty {
                submenu.addItem(.separator())
            }
            let fastChecked = isModelActive && isFastActive
            let fastItem = NSMenuItem(
                title: OrbitL10n.tr("Fast Mode"),
                action: #selector(handleMenuItemAction(_:)),
                keyEquivalent: ""
            )
            fastItem.target = self
            fastItem.state = fastChecked ? .on : .off
            fastItem.image = NSImage(
                systemSymbolName: "bolt.fill",
                accessibilityDescription: OrbitL10n.tr("Fast Mode")
            )
            fastItem.representedObject = OrbitMacModelEffortMenuActionPayload(
                kind: .toggleFastMode(
                    provider: provider,
                    modelId: row.id,
                    effort: fallbackEffort,
                    isModelActive: isModelActive,
                    nextEnabled: !fastChecked
                )
            )
            submenu.addItem(fastItem)
        }

        return submenu
    }

    @objc private func handleMenuItemAction(_ sender: NSMenuItem) {
        guard let store = activeStore,
              let payload = sender.representedObject as? OrbitMacModelEffortMenuActionPayload else { return }
        switch payload.kind {
        case let .selectModelAndEffort(provider, modelId, effort, fastMode):
            if store.activeAgent == nil {
                if provider != .acp {
                    store.draftAcpAgentId = nil
                }
                store.composerParity.draftProfileId = nil
            }
            store.selectComposerModelAndEffort(
                provider: provider,
                modelId: modelId,
                effort: effort,
                fastMode: fastMode
            )
        case let .toggleFastMode(provider, modelId, effort, isModelActive, nextEnabled):
            if isModelActive {
                store.setComposerFastMode(nextEnabled)
            } else {
                if store.activeAgent == nil {
                    if provider != .acp {
                        store.draftAcpAgentId = nil
                    }
                    store.composerParity.draftProfileId = nil
                }
                store.selectComposerModelAndEffort(
                    provider: provider,
                    modelId: modelId,
                    effort: effort,
                    fastMode: nextEnabled
                )
            }
        case let .selectAcpAgentAndModel(acpAgentId, modelId):
            Self.commitAcpSelection(store: store, acpAgentId: acpAgentId, modelId: modelId)
        case let .selectProfile(profile):
            Self.commitProfileSelection(store: store, profile: profile, callback: activeProfileSelectionHandler)
        case .openAcpHermesPopover:
            activeOpenAcpPopoverHandler?()
        case .openHermesCredentialsSettings:
            store.ui.settingsHostId = store.activeComposerHostId
            store.onOpenSettingsRequested?(.quotas)
        }
    }

    static func commitAcpSelection(
        store: OrbitMacAppStore,
        acpAgentId: String,
        modelId: String?,
        explicitScope: OrbitSessionScopeKey? = nil
    ) {
        let cleanModel = modelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedModel = (cleanModel?.isEmpty == false) ? cleanModel : nil
        if let explicitScope {
            if let normalizedModel {
                store.selectComposerModelAndEffort(
                    provider: .acp,
                    modelId: normalizedModel,
                    effort: nil,
                    fastMode: false,
                    targetScope: explicitScope
                )
            }
            return
        }
        if store.activeAgent == nil {
            let providerChanged = store.draftProvider != .acp || store.draftAcpAgentId != acpAgentId
            store.draftProvider = .acp
            store.draftAcpAgentId = acpAgentId
            store.composerParity.draftProfileId = nil
            store.draftModel = normalizedModel
            if let normalizedModel {
                store.draftModelsByProvider[.acp] = normalizedModel
            } else {
                store.draftModelsByProvider.removeValue(forKey: .acp)
            }
            store.draftEffort = nil
            store.draftEffortsByProvider.removeValue(forKey: .acp)
            store.draftFastMode = false
            store.draftFastModeByProvider[.acp] = false
            store.hasHydratedLiveDraftConfig = true
            store.syncDraftConfigToPeersAndPreferences(
                providerChanged: providerChanged,
                modelChanged: true,
                fastModeChanged: true
            )
        } else {
            if store.activeAgent?.provider != .acp || store.activeAgent?.acpAgentId != acpAgentId {
                store.selectComposerAcpAgent(acpAgentId)
            }
            if let normalizedModel {
                store.selectComposerModelAndEffort(
                    provider: .acp,
                    modelId: normalizedModel,
                    effort: nil,
                    fastMode: false
                )
            }
        }
    }

    static func commitProfileSelection(
        store: OrbitMacAppStore,
        profile: OrbitMacAgentProfileOption,
        callback: ((OrbitMacAgentProfileOption) -> Void)?
    ) {
        if let callback {
            callback(profile)
            return
        }
        guard store.activeAgent == nil else { return }
        if store.composerParity.draftProfileId == profile.id {
            store.selectComposerProfile(nil)
            return
        }
        if profile.provider == .acp, let acpId = profile.acpAgentId, !acpId.isEmpty {
            commitAcpSelection(store: store, acpAgentId: acpId, modelId: profile.model)
        } else {
            store.draftAcpAgentId = nil
            store.selectComposerModelAndEffort(
                provider: profile.provider,
                modelId: profile.model ?? "default",
                effort: profile.effort,
                fastMode: profile.fastMode
            )
        }
        store.composerParity.draftProfileId = profile.id
        store.selectComposerMode(profile.mode)
    }

    private func providerMenuImage(
        provider: FfiProviderKind,
        displayScale: CGFloat,
        isDark: Bool
    ) -> NSImage? {
        let brand = OrbitProviderBrand(ffi: provider)
        guard let cg = OrbitProviderIconRenderer.cgImage(
            for: brand,
            size: 15,
            displayScale: max(displayScale, 1.0),
            isDark: isDark
        ) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: 15, height: 15))
    }
}
