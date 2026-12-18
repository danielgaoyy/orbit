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

// MARK: - Native AppKit NSMenu Cascading Model + Thinking Effort Controller (3-Level Antigravity, ACP/Hermes, Profiles)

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
/// optional draft Profiles, and installed ACP/Hermes submenus).
@MainActor
final class OrbitMacModelEffortMenuController: NSObject {
    static let shared = OrbitMacModelEffortMenuController()

    private weak var activeStore: OrbitMacAppStore?
    private var activeProfileSelectionHandler: ((OrbitMacAgentProfileOption) -> Void)?
    private var activeOpenAcpPopoverHandler: (() -> Void)?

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
        let activeProvider = activeAgent?.provider ?? store.draftProvider
        let hostAcpAgents = Self.hostAcpAgents(for: store)
        let installedAcpAgents = OrbitMacComposerLogic.installedAcpAgents(from: hostAcpAgents)
        let activeCatalog = store.activeProviderCatalogs.first(where: { $0.provider == activeProvider })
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
            rootMenu.addItem(.sectionHeader(title: OrbitL10n.tr("composer.profiles", defaultValue: "Profiles")))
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

        // 1. Active provider section: single-line Level-1 model items -> Level-2/Level-3 submenus
        rootMenu.addItem(.sectionHeader(title: OrbitMacComposerLogic.providerDisplayName(activeProvider)))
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

        // 2. Draft new sessions with multiple providers (including installed ACP/Hermes!): native cascading provider submenus
        if activeAgent == nil {
            let otherProviders = OrbitMacComposerLogic.selectableProviders(
                from: store.activeProviderCatalogs,
                currentProvider: activeProvider,
                acpAgents: hostAcpAgents
            ).filter { $0 != activeProvider }

            if !otherProviders.isEmpty {
                rootMenu.addItem(.separator())
                rootMenu.addItem(.sectionHeader(title: OrbitL10n.tr("Provider")))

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

    func present(
        from anchorView: NSView,
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        profiles: [OrbitMacAgentProfileOption] = [],
        selectedProfileId: String? = nil,
        onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)? = nil,
        onOpenAcpHermesPopover: (() -> Void)? = nil
    ) {
        if store.activeProviderCatalogs.isEmpty {
            store.refreshComposerModels(forceRefresh: false)
        }

        let displayScale = anchorView.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        let rootMenu = buildMenu(
            store: store,
            preferences: preferences,
            displayScale: displayScale,
            profiles: profiles,
            selectedProfileId: selectedProfileId,
            onSelectProfile: onSelectProfile,
            onOpenAcpHermesPopover: onOpenAcpHermesPopover
        )

        let menuHeight = rootMenu.size.height
        let popupOrigin = NSPoint(x: 0, y: anchorView.bounds.maxY + menuHeight + 6)
        rootMenu.popUp(positioning: nil, at: popupOrigin, in: anchorView)
    }

    // MARK: - Private Native Menu Builders

    private static func hostAcpAgents(for store: OrbitMacAppStore) -> [FfiAcpAgentAvailability] {
        guard let hostId = store.activeComposerHostId else { return [] }
        return store.fleet.hostDetailsById[hostId]?.acpAgents ?? []
    }

    private func appendModelItems(
        for provider: FfiProviderKind,
        into menu: NSMenu,
        store: OrbitMacAppStore,
        activeProvider: FfiProviderKind,
        activeModelId: String?,
        activeEffort: FfiReasoningEffort?,
        isFastActive: Bool
    ) {
        let catalog = store.activeProviderCatalogs.first(where: { $0.provider == provider })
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
                title: OrbitL10n.tr("No installed ACP agents"),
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
            let browseItem = NSMenuItem(
                title: OrbitL10n.tr("Search ACP & Hermes Models…"),
                action: #selector(handleMenuItemAction(_:)),
                keyEquivalent: ""
            )
            browseItem.target = self
            browseItem.image = NSImage(
                systemSymbolName: "magnifyingglass",
                accessibilityDescription: OrbitL10n.tr("Search ACP & Hermes Models…")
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
            submenu.addItem(.sectionHeader(title: OrbitL10n.tr("composer.thinkingHeader")))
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
            if store.activeAgent == nil && provider != .acp {
                store.draftAcpAgentId = nil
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
                if store.activeAgent == nil && provider != .acp {
                    store.draftAcpAgentId = nil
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
            store.onOpenSettingsRequested?(.quotas)
        }
    }

    static func commitAcpSelection(
        store: OrbitMacAppStore,
        acpAgentId: String,
        modelId: String?
    ) {
        let cleanModel = modelId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedModel = (cleanModel?.isEmpty == false) ? cleanModel : nil
        if store.activeAgent == nil {
            let providerChanged = store.draftProvider != .acp || store.draftAcpAgentId != acpAgentId
            store.draftProvider = .acp
            store.draftAcpAgentId = acpAgentId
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
            store.syncDraftConfigToPeersAndPreferences(
                providerChanged: providerChanged,
                modelChanged: true,
                fastModeChanged: true
            )
        } else if let normalizedModel {
            store.selectComposerModelAndEffort(
                provider: .acp,
                modelId: normalizedModel,
                effort: nil,
                fastMode: false
            )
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

// MARK: - Rich Native macOS 26 Liquid Glass Model / Orchestrator / ACP / Hermes / Profiles Popover

struct OrbitMacModelEffortPopoverView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let profiles: [OrbitMacAgentProfileOption]
    let selectedProfileId: String?
    let onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var browsedProvider: FfiProviderKind = .claudeCode
    @State private var browsedAcpAgentId: String? = nil
    @State private var expandedModelId: String? = nil
    @State private var isOrchestratorExpanded: Bool = false
    @State private var isRefreshingModels: Bool = false
    @State private var hermesSourceFilter: String = ""
    @State private var acpModelQuery: String = ""

    private var activeAgent: FfiAgentCard? { store.activeAgent }
    private var canSwitchProvider: Bool { activeAgent == nil }
    private var activeProvider: FfiProviderKind { activeAgent?.provider ?? store.draftProvider }

    private var hostAcpAgents: [FfiAcpAgentAvailability] {
        guard let hostId = store.activeComposerHostId else { return [] }
        return store.fleet.hostDetailsById[hostId]?.acpAgents ?? []
    }

    private var installedAcpAgents: [FfiAcpAgentAvailability] {
        OrbitMacComposerLogic.installedAcpAgents(from: hostAcpAgents)
    }

    private var selectableProviders: [FfiProviderKind] {
        OrbitMacComposerLogic.selectableProviders(
            from: store.activeProviderCatalogs,
            currentProvider: activeProvider,
            acpAgents: hostAcpAgents
        )
    }

    private var activeCatalog: FfiProviderModelCatalog? {
        store.activeProviderCatalogs.first(where: { $0.provider == activeProvider })
    }

    private var activePresentation: OrbitMacComposerLogic.ComposerModelPresentation {
        OrbitMacComposerLogic.resolveModelPresentation(
            provider: activeProvider,
            rawModel: activeAgent?.model ?? store.draftModel,
            providerLabel: activeAgent?.providerLabel,
            activeEffort: activeAgent?.effort ?? store.draftEffort,
            activeFastMode: activeAgent?.fastMode ?? store.draftFastMode,
            catalog: activeCatalog,
            acpAgentId: activeAgent?.acpAgentId ?? store.draftAcpAgentId,
            acpAgents: hostAcpAgents
        )
    }

    private var effectiveBrowsedProvider: FfiProviderKind {
        canSwitchProvider ? browsedProvider : activeProvider
    }

    private var effectiveBrowsedAcpId: String? {
        if !canSwitchProvider {
            return activeAgent?.acpAgentId ?? activePresentation.acpAgentId
        }
        if let browsedAcpAgentId,
           installedAcpAgents.contains(where: { $0.spec.id == browsedAcpAgentId }) {
            return browsedAcpAgentId
        }
        if let draftId = store.draftAcpAgentId,
           installedAcpAgents.contains(where: { $0.spec.id == draftId }) {
            return draftId
        }
        return installedAcpAgents.first?.spec.id
    }

    private var browsedAcpAvailability: FfiAcpAgentAvailability? {
        guard let targetId = effectiveBrowsedAcpId else { return nil }
        return hostAcpAgents.first(where: { $0.spec.id == targetId })
    }

    private var isHermesBusy: Bool {
        guard let agent = activeAgent else { return false }
        return agent.acpAgentId == "hermes" && (agent.isForegroundRunning || agent.isAwaitingPermission)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        VStack(alignment: .leading, spacing: 0) {
            popoverHeader

            if canSwitchProvider && selectableProviders.count > 1 {
                providerSelectorStrip
                Divider().opacity(0.45)
            }

            if canSwitchProvider && !profiles.isEmpty && effectiveBrowsedProvider != .acp {
                profilesSection
                Divider().opacity(0.45)
            }

            if effectiveBrowsedProvider == .acp {
                acpAndHermesSection
            } else {
                standardModelsSection
            }
        }
        .frame(width: effectiveBrowsedProvider == .acp ? 340 : 308)
        .padding(.vertical, 6)
        .environment(\.orbitPalette, palette)
        .onAppear {
            browsedProvider = activeProvider
            browsedAcpAgentId = activeAgent?.acpAgentId ?? store.draftAcpAgentId ?? installedAcpAgents.first?.spec.id
            expandedModelId = activePresentation.modelId
            if store.activeProviderCatalogs.isEmpty {
                triggerManualRefresh(forceRefresh: false)
            }
        }
    }

    // MARK: - Header with Manual Refresh Models (`arrow.clockwise`) Button

    private var popoverHeader: some View {
        let headerTitle: String = {
            if effectiveBrowsedProvider == .acp {
                if effectiveBrowsedAcpId == "hermes" { return "Hermes" }
                return browsedAcpAvailability?.spec.name
                    ?? OrbitL10n.tr("composer.acpAgents", defaultValue: "ACP Agents")
            }
            return OrbitMacComposerLogic.providerDisplayName(effectiveBrowsedProvider)
        }()
        let contextHint = OrbitMacComposerLogic.estimateContextWindowLabel(
            provider: effectiveBrowsedProvider,
            modelId: effectiveBrowsedProvider == activeProvider ? activePresentation.modelId : nil
        )

        return HStack(spacing: 7) {
            OrbitProviderIcon(provider: effectiveBrowsedProvider, size: 14)

            Text(headerTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)

            if let contextHint {
                Text(contextHint)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }

            Spacer(minLength: 6)

            Button {
                triggerManualRefresh(forceRefresh: true)
            } label: {
                Group {
                    if isRefreshingModels {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.68)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                .frame(width: 22, height: 22)
                .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isRefreshingModels)
            .help(OrbitL10n.tr("composer.refreshModels", defaultValue: "Refresh Models"))
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    // MARK: - Provider Strip (Draft Sessions)

    private var providerSelectorStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(selectableProviders, id: \.self) { provider in
                    let isSelected = effectiveBrowsedProvider == provider
                    let chipLabel: String = {
                        if provider == .acp && installedAcpAgents.count == 1 && installedAcpAgents[0].spec.id == "hermes" {
                            return "Hermes"
                        }
                        return OrbitMacComposerLogic.providerShortAlias(provider)
                    }()

                    Button {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                            browsedProvider = provider
                            acpModelQuery = ""
                            hermesSourceFilter = ""
                        }
                    } label: {
                        HStack(spacing: 4) {
                            OrbitProviderIcon(provider: provider, size: 12)
                            Text(chipLabel)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(
                                    isSelected ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                                )
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            Capsule().fill(isSelected ? Color(nsColor: .systemFill) : Color.clear)
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                isSelected ? Color(nsColor: .separatorColor).opacity(0.6) : Color.clear,
                                lineWidth: 0.5
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
    }

    // MARK: - Agent Profiles Sub-Row (Draft Sessions)

    private var profilesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(OrbitL10n.tr("composer.profiles", defaultValue: "Profiles").uppercased())
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.5)
            }
            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 2)

            ForEach(profiles) { profile in
                let isSelected = selectedProfileId == profile.id
                let metaParts = [
                    profile.model.map { OrbitMacComposerLogic.prettifyModelSlug($0, provider: profile.provider) },
                    OrbitMacComposerLogic.permissionModeLabel(profile.mode),
                ].compactMap { $0 }.filter { !$0.isEmpty }
                let meta = metaParts.joined(separator: " · ")

                Button {
                    OrbitMacModelEffortMenuController.commitProfileSelection(
                        store: store,
                        profile: profile,
                        callback: onSelectProfile
                    )
                    onDismiss()
                } label: {
                    HStack(spacing: 8) {
                        OrbitProviderIcon(provider: profile.provider, size: 13)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.name)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .lineLimit(1)
                            if !meta.isEmpty {
                                Text(meta)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 6)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .controlAccentColor))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color(nsColor: .systemFill) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
            }
        }
        .padding(.bottom, 6)
    }

    // MARK: - Standard Provider Models + Antigravity 3-Level Orchestrator + Thinking Effort / Fast Mode

    private var standardModelsSection: some View {
        let provider = effectiveBrowsedProvider
        let catalog = store.activeProviderCatalogs.first(where: { $0.provider == provider })
        let entries = OrbitMacComposerLogic.buildGroupedModelPickerEntries(
            for: provider,
            catalog: catalog,
            activeProvider: activeProvider,
            activeModelId: activePresentation.modelId
        )

        return ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(entries) { entry in
                    switch entry {
                    case let .model(row):
                        standardModelRowView(provider: provider, row: row, catalog: catalog, indentLevel: 0)

                    case let .orchestratorGroup(_, label, children):
                        let anyChildActive = provider == activeProvider && children.contains(where: {
                            activePresentation.modelId?.caseInsensitiveCompare($0.id) == .orderedSame
                        })
                        let expanded = isOrchestratorExpanded || anyChildActive

                        VStack(alignment: .leading, spacing: 2) {
                            Button {
                                withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                                    isOrchestratorExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: "square.3.layers.3d")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(
                                            anyChildActive ? Color(nsColor: .controlAccentColor) : Color(nsColor: .secondaryLabelColor)
                                        )
                                        .frame(width: 15)
                                    Text(label)
                                        .font(.system(size: 12.5, weight: anyChildActive ? .semibold : .medium))
                                        .foregroundStyle(Color(nsColor: .labelColor))
                                    Spacer(minLength: 6)
                                    Text("\(children.count)")
                                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(anyChildActive ? Color(nsColor: .systemFill).opacity(0.65) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if expanded {
                                ForEach(children) { child in
                                    standardModelRowView(provider: provider, row: child, catalog: catalog, indentLevel: 1)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 340)
    }

    @ViewBuilder
    private func standardModelRowView(
        provider: FfiProviderKind,
        row: OrbitMacComposerLogic.ModelPickerRow,
        catalog: FfiProviderModelCatalog?,
        indentLevel: Int
    ) -> some View {
        let isModelActive = provider == activeProvider
            && activePresentation.modelId?.caseInsensitiveCompare(row.id) == .orderedSame
        let targetEffort = OrbitMacComposerLogic.resolveRowTargetEffort(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activePresentation.effort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let secondaryLabel = OrbitMacComposerLogic.rowSecondaryLabel(
            row: row,
            isModelActive: isModelActive,
            activeEffort: activePresentation.effort,
            isFastActive: activePresentation.isFastActive,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let isExpanded = expandedModelId?.caseInsensitiveCompare(row.id) == .orderedSame

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                // Direct-click commits `(provider, model, defaultEffort)` immediately (1:1 Tauri parity)
                Button {
                    if store.activeAgent == nil && provider != .acp {
                        store.draftAcpAgentId = nil
                    }
                    store.selectComposerModelAndEffort(
                        provider: provider,
                        modelId: row.id,
                        effort: targetEffort,
                        fastMode: row.supportsFastMode ? nil : false
                    )
                    onDismiss()
                } label: {
                    HStack(spacing: 6) {
                        if isModelActive {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .controlAccentColor))
                                .frame(width: 14)
                        } else {
                            Color.clear.frame(width: 14, height: 14)
                        }

                        Text(row.label)
                            .font(.system(size: 12.5, weight: isModelActive ? .semibold : .regular))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if row.hasFlyout {
                    Button {
                        withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                            expandedModelId = isExpanded ? nil : row.id
                        }
                    } label: {
                        HStack(spacing: 3) {
                            if let secondaryLabel {
                                Text(secondaryLabel)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(
                                        isModelActive
                                            ? Color(nsColor: .controlAccentColor)
                                            : Color(nsColor: .secondaryLabelColor)
                                    )
                            }
                            Image(systemName: isExpanded ? "chevron.up" : "slider.horizontal.3")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                isExpanded
                                    ? Color(nsColor: .controlAccentColor).opacity(0.14)
                                    : Color(nsColor: .quaternarySystemFill)
                            )
                        )
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("composer.thinkingHeader", defaultValue: "Thinking"))
                }
            }
            .padding(.leading, indentLevel > 0 ? 18 : 6)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isModelActive ? Color(nsColor: .systemFill) : Color.clear)
            )
            .help(row.description.isEmpty ? row.label : row.description)

            if row.hasFlyout && isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    if !row.thinkingOptions.isEmpty {
                        HStack(spacing: 4) {
                            ForEach(row.thinkingOptions, id: \.effort) { option in
                                let isEffortSelected = isModelActive && activePresentation.effort == option.effort
                                Button {
                                    if store.activeAgent == nil && provider != .acp {
                                        store.draftAcpAgentId = nil
                                    }
                                    store.selectComposerModelAndEffort(
                                        provider: provider,
                                        modelId: row.id,
                                        effort: option.effort,
                                        fastMode: row.supportsFastMode ? nil : false
                                    )
                                    onDismiss()
                                } label: {
                                    Text(OrbitMacComposerLogic.effortLabel(option.effort, compact: true))
                                        .font(.system(size: 11, weight: isEffortSelected ? .semibold : .medium))
                                        .foregroundStyle(
                                            isEffortSelected
                                                ? Color(nsColor: .controlAccentColor)
                                                : Color(nsColor: .secondaryLabelColor)
                                        )
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(
                                                    isEffortSelected
                                                        ? Color(nsColor: .controlAccentColor).opacity(0.16)
                                                        : Color(nsColor: .quaternarySystemFill)
                                                )
                                        )
                                }
                                .buttonStyle(.plain)
                                .help(
                                    (option.description?.isEmpty == false)
                                        ? (option.description ?? "")
                                        : OrbitMacComposerLogic.effortDescription(option.effort)
                                )
                            }
                        }
                    }

                    if row.supportsFastMode {
                        let fastChecked = isModelActive && activePresentation.isFastActive
                        Button {
                            if isModelActive {
                                store.setComposerFastMode(!fastChecked)
                            } else {
                                if store.activeAgent == nil && provider != .acp {
                                    store.draftAcpAgentId = nil
                                }
                                store.selectComposerModelAndEffort(
                                    provider: provider,
                                    modelId: row.id,
                                    effort: targetEffort,
                                    fastMode: !fastChecked
                                )
                            }
                            onDismiss()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(
                                        fastChecked
                                            ? Color(nsColor: .controlAccentColor)
                                            : Color(nsColor: .secondaryLabelColor)
                                    )
                                Text(OrbitL10n.tr("Fast Mode"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color(nsColor: .labelColor))
                                Spacer(minLength: 4)
                                Text(
                                    fastChecked
                                        ? OrbitL10n.tr("composer.slashStateOn", defaultValue: "On")
                                        : OrbitL10n.tr("composer.effortOff", defaultValue: "Off")
                                )
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(
                                    fastChecked
                                        ? Color(nsColor: .controlAccentColor)
                                        : Color(nsColor: .tertiaryLabelColor)
                                )
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(
                                        fastChecked
                                            ? Color(nsColor: .controlAccentColor).opacity(0.12)
                                            : Color(nsColor: .quaternarySystemFill).opacity(0.7)
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("composer.fastModeDesc", defaultValue: "Faster output, higher quota usage"))
                    }
                }
                .padding(.leading, indentLevel > 0 ? 34 : 24)
                .padding(.trailing, 8)
                .padding(.bottom, 4)
            }
        }
    }

    // MARK: - ACP & Hermes Popover Section (Source/Pool Filter, Live Search, Custom Model ID, Credentials Shortcut)

    private var acpAndHermesSection: some View {
        let acpId = effectiveBrowsedAcpId
        let isHermes = acpId == "hermes"
        let models = browsedAcpAvailability?.availableModels ?? []
        let sources = isHermes ? uniqueHermesSources(from: models) : []
        let filtered = filteredAcpModels(models: models, isHermes: isHermes)
        let trimmedQuery = acpModelQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let showCustomModelRow = !trimmedQuery.isEmpty
            && !models.contains(where: { $0.id.caseInsensitiveCompare(trimmedQuery) == .orderedSame })

        return VStack(alignment: .leading, spacing: 6) {
            // 1. Multi-ACP Agent Switcher Pills
            if canSwitchProvider && installedAcpAgents.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(installedAcpAgents, id: \.spec.id) { item in
                            let selected = acpId == item.spec.id
                            Button {
                                browsedAcpAgentId = item.spec.id
                                hermesSourceFilter = ""
                                acpModelQuery = ""
                                OrbitMacModelEffortMenuController.commitAcpSelection(
                                    store: store,
                                    acpAgentId: item.spec.id,
                                    modelId: nil
                                )
                            } label: {
                                Text(item.spec.id == "hermes" ? "Hermes" : item.spec.name)
                                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(
                                        selected ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                                    )
                                    .padding(.horizontal, 8)
                                    .frame(height: 22)
                                    .background(
                                        Capsule().fill(selected ? Color(nsColor: .systemFill) : Color.clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            // 2. Hermes Source / Pool Filter Chips
            if isHermes && (sources.count > 1 || !hermesSourceFilter.isEmpty) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        Button {
                            hermesSourceFilter = ""
                            acpModelQuery = ""
                        } label: {
                            Text(OrbitL10n.tr("composer.hermesAllProviders", defaultValue: "All"))
                                .font(.system(size: 10.5, weight: hermesSourceFilter.isEmpty ? .semibold : .medium))
                                .foregroundStyle(
                                    hermesSourceFilter.isEmpty
                                        ? Color(nsColor: .controlAccentColor)
                                        : Color(nsColor: .secondaryLabelColor)
                                )
                                .padding(.horizontal, 8)
                                .frame(height: 21)
                                .background(
                                    Capsule().fill(
                                        hermesSourceFilter.isEmpty
                                            ? Color(nsColor: .controlAccentColor).opacity(0.14)
                                            : Color(nsColor: .quaternarySystemFill)
                                    )
                                )
                        }
                        .buttonStyle(.plain)

                        ForEach(sources, id: \.value) { source in
                            let isActive = hermesSourceFilter == source.value
                            Button {
                                hermesSourceFilter = source.value
                                acpModelQuery = ""
                            } label: {
                                Text(source.shortLabel)
                                    .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                                    .foregroundStyle(
                                        isActive
                                            ? Color(nsColor: .controlAccentColor)
                                            : Color(nsColor: .secondaryLabelColor)
                                    )
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .frame(height: 21)
                                    .background(
                                        Capsule().fill(
                                            isActive
                                                ? Color(nsColor: .controlAccentColor).opacity(0.14)
                                                : Color(nsColor: .quaternarySystemFill)
                                        )
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(source.fullLabel)
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }

            if isHermesBusy {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10))
                    Text(OrbitL10n.tr("settings.hermesBusy", defaultValue: "Wait for the current turn to finish before switching Hermes model."))
                        .font(.system(size: 10.5))
                }
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .padding(.horizontal, 12)
            }

            // 3. Search / Custom Model ID Input
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                TextField(
                    models.isEmpty
                        ? OrbitL10n.tr("composer.customModelPlaceholder", defaultValue: "Custom model ID (e.g. provider:model)")
                        : OrbitL10n.tr("composer.searchModels", defaultValue: "Filter models or enter custom ID…"),
                    text: $acpModelQuery
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .disabled(isHermesBusy)
                .onSubmit {
                    guard !trimmedQuery.isEmpty, let targetAcpId = acpId else { return }
                    OrbitMacModelEffortMenuController.commitAcpSelection(
                        store: store,
                        acpAgentId: targetAcpId,
                        modelId: trimmedQuery
                    )
                    acpModelQuery = ""
                    onDismiss()
                }
                if !acpModelQuery.isEmpty {
                    Button {
                        acpModelQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color(nsColor: .quaternarySystemFill))
            )
            .padding(.horizontal, 10)

            // 4. Filtered ACP/Hermes Models + Custom Model ID Action
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if models.isEmpty && !showCustomModelRow {
                        Text(
                            OrbitL10n.tr(
                                "composer.acpModelsPending",
                                defaultValue: "Models load on first connect, or enter a custom model ID above."
                            )
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                    } else if filtered.isEmpty && !showCustomModelRow {
                        Text(OrbitL10n.tr("composer.noMatchingModels", defaultValue: "No matching models"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(filtered, id: \.id) { spec in
                            let display = isHermes
                                ? OrbitHermesAccountModels.formatModelDisplay(id: spec.id, label: spec.label)
                                : OrbitHermesModelDisplay(
                                    name: spec.label.isEmpty ? spec.id : spec.label,
                                    source: "",
                                    sourceLabel: "",
                                    shortSource: ""
                                )
                            let isSelectedModel = activeProvider == .acp
                                && activePresentation.acpAgentId == acpId
                                && activePresentation.modelId?.caseInsensitiveCompare(spec.id) == .orderedSame

                            Button {
                                guard let targetAcpId = acpId else { return }
                                OrbitMacModelEffortMenuController.commitAcpSelection(
                                    store: store,
                                    acpAgentId: targetAcpId,
                                    modelId: spec.id
                                )
                                acpModelQuery = ""
                                onDismiss()
                            } label: {
                                HStack(spacing: 6) {
                                    Text(display.name)
                                        .font(.system(size: 12, weight: isSelectedModel ? .semibold : .regular))
                                        .foregroundStyle(Color(nsColor: .labelColor))
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    if isHermes && hermesSourceFilter.isEmpty && !display.shortSource.isEmpty {
                                        Text(display.shortSource)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                                    }
                                    if isSelectedModel {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(Color(nsColor: .controlAccentColor))
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(isSelectedModel ? Color(nsColor: .systemFill) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isHermesBusy)
                            .help("\(display.name) (\(spec.id))")
                        }
                    }

                    if showCustomModelRow, let targetAcpId = acpId {
                        Button {
                            OrbitMacModelEffortMenuController.commitAcpSelection(
                                store: store,
                                acpAgentId: targetAcpId,
                                modelId: trimmedQuery
                            )
                            acpModelQuery = ""
                            onDismiss()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(nsColor: .controlAccentColor))
                                Text(
                                    OrbitL10n.fmtKey(
                                        "composer.hermesUseCustomModelFmt",
                                        defaultValue: "Use custom model \"%@\"",
                                        trimmedQuery
                                    )
                                )
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color(nsColor: .quaternarySystemFill).opacity(0.75))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isHermesBusy)
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 230)

            Divider().opacity(0.45)

            // 5. Credentials / ACP Settings Shortcut
            if isHermes {
                Button {
                    onDismiss()
                    store.onOpenSettingsRequested?(.quotas)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "key.horizontal")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        Text(OrbitL10n.tr("Configure Hermes Credentials…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    onDismiss()
                    store.onOpenSettingsRequested?(.providers)
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        Text(OrbitL10n.tr("composer.manageAcpAgents", defaultValue: "Manage ACP Agents…"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 4)
    }

    private func uniqueHermesSources(
        from models: [FfiProviderModelSpec]
    ) -> [(value: String, shortLabel: String, fullLabel: String)] {
        var seen: Set<String> = []
        var out: [(value: String, shortLabel: String, fullLabel: String)] = []
        for spec in models {
            let source = OrbitHermesAccountModels.hermesSource(forModelId: spec.id)
            guard !source.isEmpty, seen.insert(source).inserted else { continue }
            out.append((
                value: source,
                shortLabel: OrbitHermesAccountModels.formatSourceLabel(source, compact: true),
                fullLabel: OrbitHermesAccountModels.formatSourceLabel(source, compact: false)
            ))
        }
        return out
    }

    private func filteredAcpModels(
        models: [FfiProviderModelSpec],
        isHermes: Bool
    ) -> [FfiProviderModelSpec] {
        let scoped: [FfiProviderModelSpec] = {
            guard isHermes, !hermesSourceFilter.isEmpty else { return models }
            return models.filter { OrbitHermesAccountModels.hermesSource(forModelId: $0.id) == hermesSourceFilter }
        }()
        let q = acpModelQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return scoped }
        return scoped.filter { spec in
            let display = isHermes
                ? OrbitHermesAccountModels.formatModelDisplay(id: spec.id, label: spec.label)
                : OrbitHermesModelDisplay(name: spec.label, source: "", sourceLabel: "", shortSource: "")
            return spec.id.lowercased().contains(q)
                || spec.label.lowercased().contains(q)
                || display.name.lowercased().contains(q)
                || display.sourceLabel.lowercased().contains(q)
                || spec.description.lowercased().contains(q)
        }
    }

    private func triggerManualRefresh(forceRefresh: Bool) {
        guard !isRefreshingModels else { return }
        isRefreshingModels = true
        store.refreshComposerModels(forceRefresh: forceRefresh)
        let hostId = store.activeComposerHostId
        let core = store.session?.core
        Task { @MainActor in
            defer { isRefreshingModels = false }
            if let hostId, let core {
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.refreshAcpAgents(hostId: hostId)
                }
                await store.fleet.refreshHostDetail(hostId: hostId, core: core)
            }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
        }
    }
}

// MARK: - Pure Native macOS Borderless Trigger in Composer (STRICTLY NO Trailing Chevron Icon!)

struct OrbitMacUnifiedModelEffortButton: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var profiles: [OrbitMacAgentProfileOption] = []
    var selectedProfileId: String? = nil
    var onSelectProfile: ((OrbitMacAgentProfileOption) -> Void)? = nil

    @State private var isPopoverPresented: Bool = false

    var body: some View {
        let activeAgent = store.activeAgent
        let provider = activeAgent?.provider ?? store.draftProvider
        let hostAcpAgents = store.activeComposerHostId.flatMap { store.fleet.hostDetailsById[$0]?.acpAgents } ?? []
        let catalog = store.activeProviderCatalogs.first(where: { $0.provider == provider })
        let presentation = OrbitMacComposerLogic.resolveModelPresentation(
            provider: provider,
            rawModel: activeAgent?.model ?? store.draftModel,
            providerLabel: activeAgent?.providerLabel,
            activeEffort: activeAgent?.effort ?? store.draftEffort,
            activeFastMode: activeAgent?.fastMode ?? store.draftFastMode,
            catalog: catalog,
            acpAgentId: activeAgent?.acpAgentId ?? store.draftAcpAgentId,
            acpAgents: hostAcpAgents
        )

        Button {
            isPopoverPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                OrbitProviderIcon(provider: presentation.provider, size: 14)

                Text(presentation.modelLabel)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)

                if let activeEffort = presentation.effort {
                    Text(OrbitMacComposerLogic.effortLabel(activeEffort, compact: true))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }

                if presentation.isFastActive {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .controlAccentColor))
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(presentation.tooltip)
        .popover(isPresented: $isPopoverPresented, arrowEdge: .top) {
            OrbitMacModelEffortPopoverView(
                store: store,
                preferences: preferences,
                profiles: profiles,
                selectedProfileId: selectedProfileId,
                onSelectProfile: onSelectProfile,
                onDismiss: { isPopoverPresented = false }
            )
        }
    }
}

// MARK: - Upgraded Native AppKit Permission Mode Picker (macOS 14.4+ Subtitles, `⇧Tab` Badge, Pi Hint)

private final class OrbitMacPermissionModeActionPayload: NSObject {
    let mode: FfiSessionMode

    init(mode: FfiSessionMode) {
        self.mode = mode
    }
}

/// Pure native AppKit `NSMenu` controller for Access Permissions featuring macOS 14.4+ `NSMenuItem.subtitle`
/// safety descriptions, `⇧Tab` `NSMenuItemBadge`, leading SF Symbols, checkmarks, and Pi limited-mode hint.
@MainActor
final class OrbitMacPermissionModeMenuController: NSObject {
    static let shared = OrbitMacPermissionModeMenuController()

    private var onSelectMode: ((FfiSessionMode) -> Void)?

    func buildMenu(
        activeMode: FfiSessionMode,
        provider: FfiProviderKind? = nil,
        cycleShortcutLabel: String = "⇧Tab",
        onSelectMode: @escaping (FfiSessionMode) -> Void
    ) -> NSMenu {
        self.onSelectMode = onSelectMode

        let normalizedActive = OrbitMacComposerLogic.normalizePermissionMode(activeMode)
        let menu = NSMenu(title: OrbitL10n.tr("Access Permissions"))
        menu.autoenablesItems = false

        menu.addItem(.sectionHeader(title: OrbitL10n.tr("Access Permissions")))

        if case let .custom(customName) = normalizedActive {
            let customItem = NSMenuItem(
                title: customName,
                action: #selector(handleModeAction(_:)),
                keyEquivalent: ""
            )
            customItem.target = self
            customItem.state = .on
            customItem.image = NSImage(
                systemSymbolName: OrbitMacComposerLogic.permissionModeSymbol(normalizedActive),
                accessibilityDescription: customName
            )
            let desc = OrbitMacComposerLogic.permissionModeDescription(normalizedActive)
            if #available(macOS 14.4, *) {
                customItem.subtitle = desc
            }
            customItem.toolTip = desc
            if !cycleShortcutLabel.isEmpty {
                customItem.badge = NSMenuItemBadge(string: cycleShortcutLabel)
            }
            customItem.representedObject = OrbitMacPermissionModeActionPayload(mode: .custom(name: customName))
            menu.addItem(customItem)
        }

        for mode in OrbitMacComposerLogic.standardPermissionModes {
            let isSelected = normalizedActive == mode
            let label = OrbitMacComposerLogic.permissionModeLabel(mode)
            let desc = OrbitMacComposerLogic.permissionModeDescription(mode)
            let item = NSMenuItem(
                title: label,
                action: #selector(handleModeAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.state = isSelected ? .on : .off
            item.image = NSImage(
                systemSymbolName: OrbitMacComposerLogic.permissionModeSymbol(mode),
                accessibilityDescription: label
            )
            if #available(macOS 14.4, *) {
                item.subtitle = desc
            }
            item.toolTip = desc
            if isSelected && !cycleShortcutLabel.isEmpty {
                item.badge = NSMenuItemBadge(string: cycleShortcutLabel)
            }
            item.representedObject = OrbitMacPermissionModeActionPayload(mode: mode)
            menu.addItem(item)
        }

        if provider == .pi {
            menu.addItem(.separator())
            let hintItem = NSMenuItem(
                title: OrbitMacComposerLogic.piModeLimitedHint,
                action: nil,
                keyEquivalent: ""
            )
            hintItem.isEnabled = false
            menu.addItem(hintItem)
        }

        return menu
    }

    func present(
        from anchorView: NSView,
        activeMode: FfiSessionMode,
        provider: FfiProviderKind? = nil,
        cycleShortcutLabel: String = "⇧Tab",
        onSelectMode: @escaping (FfiSessionMode) -> Void
    ) {
        let menu = buildMenu(
            activeMode: activeMode,
            provider: provider,
            cycleShortcutLabel: cycleShortcutLabel,
            onSelectMode: onSelectMode
        )
        let menuHeight = menu.size.height
        let popupOrigin = NSPoint(x: 0, y: anchorView.bounds.maxY + menuHeight + 6)
        menu.popUp(positioning: nil, at: popupOrigin, in: anchorView)
    }

    @objc private func handleModeAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? OrbitMacPermissionModeActionPayload else { return }
        onSelectMode?(payload.mode)
    }
}

/// Native macOS Permission Mode trigger pill backed by `OrbitMacPermissionModeMenuController`
/// (with macOS 14.4+ mode descriptions, `⇧Tab` keyboard badge, compact `<440pt` icon-only mode, and Pi hint).
struct OrbitMacPermissionModeButton: View {
    let activeMode: FfiSessionMode
    var provider: FfiProviderKind? = nil
    var iconOnly: Bool = false
    var disabled: Bool = false
    var cycleShortcutLabel: String = "⇧Tab"
    let onSelectMode: (FfiSessionMode) -> Void

    @State private var anchorView: NSView?

    var body: some View {
        let normalized = OrbitMacComposerLogic.normalizePermissionMode(activeMode)
        let label = OrbitMacComposerLogic.permissionModeLabel(normalized)
        let tooltip = cycleShortcutLabel.isEmpty
            ? OrbitL10n.fmt("Access Permissions: %@", label)
            : "\(OrbitL10n.fmt("Access Permissions: %@", label)) (\(cycleShortcutLabel))"

        Button {
            guard !disabled, let anchorView else { return }
            OrbitMacPermissionModeMenuController.shared.present(
                from: anchorView,
                activeMode: normalized,
                provider: provider,
                cycleShortcutLabel: cycleShortcutLabel,
                onSelectMode: onSelectMode
            )
        } label: {
            HStack(spacing: iconOnly ? 3 : 5) {
                Image(systemName: OrbitMacComposerLogic.permissionModeSymbol(normalized))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                if !iconOnly {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .opacity(disabled ? 0.55 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .background(OrbitMacMenuAnchorCapture(capturedView: $anchorView))
        .help(tooltip)
    }
}

private struct OrbitMacMenuAnchorCapture: NSViewRepresentable {
    @Binding var capturedView: NSView?

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            capturedView = view
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if capturedView !== nsView {
            DispatchQueue.main.async {
                capturedView = nsView
            }
        }
    }
}
