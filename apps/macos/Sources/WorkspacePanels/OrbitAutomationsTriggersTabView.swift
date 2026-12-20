import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Automations Tab 2: Event Triggers & Webhook Deliveries

extension OrbitMacAutomationsView {
    @ViewBuilder
    func triggersTabContent(palette: OrbitPalette, multiHost: Bool) -> some View {
        let activeErrors: [(hostName: String, hostId: String, message: String)] = filteredHostEntries.compactMap { entry in
            guard let msg = triggerErrorByHost[entry.id], !msg.isEmpty else { return nil }
            return (entry.hostName, entry.id, msg)
        }
        let isLoadingAny = filteredHostEntries.contains { triggerLoadingHosts.contains($0.id) }

        if !activeErrors.isEmpty {
            VStack(spacing: 6) {
                ForEach(activeErrors, id: \.hostId) { err in
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                        Text("\(err.hostName): \(err.message)")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                        Spacer()
                        OrbitMacPillButton(title: OrbitL10n.tr("Retry")) {
                            Task { @MainActor in
                                await loadTriggers(forHostId: err.hostId)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(palette.danger.opacity(0.09), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
            }
        }

        sectionBlock(title: OrbitL10n.tr("Event Triggers"), count: allTriggers.count, palette: palette) {
            if isLoadingAny && allTriggers.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(OrbitL10n.tr("Loading event triggers…"))
                            .font(.system(size: 13))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                }
            } else if allTriggers.isEmpty {
                OrbitMacSurfaceCard(cornerRadius: 11, fill: palette.subtleFill) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(OrbitL10n.tr("No event triggers configured"))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text(OrbitL10n.tr("React to GitHub webhooks & PR polling, Slack mentions, Linear issues, or custom HTTP webhooks."))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer()
                        OrbitMacPillButton(title: OrbitL10n.tr("New Trigger"), systemImage: "plus", isProminent: true) {
                            triggerSheetContext = TriggerSheetContext(hostId: defaultCreationHostId, editingTrigger: nil)
                        }
                    }
                    .padding(16)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(allTriggers, id: \.key) { entry in
                        triggerCard(entry: entry, multiHost: multiHost, palette: palette)
                    }
                }
            }
        }

        // Fleet Delivery Logs Disclosure
        if !allTriggerDeliveries.isEmpty {
            OrbitMacSurfaceCard(cornerRadius: 11) {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showAllDeliveriesDisclosure.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showAllDeliveriesDisclosure ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgFaint)
                            Text(OrbitL10n.tr("RECENT DELIVERY LOGS"))
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(0.55)
                                .foregroundStyle(palette.fgMuted)
                            Text("\(allTriggerDeliveries.count)")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgFaint)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAllDeliveriesDisclosure {
                        VStack(spacing: 6) {
                            ForEach(Array(allTriggerDeliveries.prefix(25)), id: \.key) { item in
                                deliveryRow(
                                    hostId: item.hostId,
                                    hostName: item.hostName,
                                    delivery: item.delivery,
                                    multiHost: multiHost,
                                    palette: palette
                                )
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    @ViewBuilder
    private func triggerCard(
        entry: (key: String, hostId: String, hostName: String, baseUrl: String, trigger: OrbitEventTriggerRecord),
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let key = entry.key
        let fullWebhookUrl = entry.baseUrl.isEmpty
            ? entry.trigger.webhookPath
            : "\(entry.baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")))\(entry.trigger.webhookPath)"
        let triggerDeliveries = (triggerSnapshotsByHost[entry.hostId]?.recentDeliveries ?? [])
            .filter { $0.triggerId == entry.trigger.triggerId }
        let isExpanded = expandedTriggerDeliveryKeys.contains(key)
        let isTesting = testingTriggerKeys.contains(key)

        OrbitMacSurfaceCard(cornerRadius: 11) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 7) {
                            Label(entry.trigger.source.displayName, systemImage: entry.trigger.source.systemImage)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(palette.subtleFill, in: Capsule())

                            Text(entry.trigger.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)

                            statusPill(
                                entry.trigger.enabled ? OrbitL10n.tr("Enabled") : OrbitL10n.tr("Disabled"),
                                color: entry.trigger.enabled ? palette.direct : palette.fgMuted
                            )

                            if multiHost {
                                metaChip(entry.hostName, palette: palette)
                            }
                        }

                        // Webhook URL Copy Bar
                        HStack(spacing: 6) {
                            Text(fullWebhookUrl)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(fullWebhookUrl, forType: .string)
                                copiedWebhookKey = key
                                copiedWebhookResetTask?.cancel()
                                copiedWebhookResetTask = Task { @MainActor in
                                    do {
                                        try await Task.sleep(nanoseconds: 1_500_000_000)
                                    } catch {
                                        return
                                    }
                                    if !Task.isCancelled && copiedWebhookKey == key {
                                        copiedWebhookKey = nil
                                    }
                                }
                                store.showToast(OrbitL10n.tr("Copied webhook URL"), style: .info)
                            } label: {
                                Image(systemName: copiedWebhookKey == key ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(copiedWebhookKey == key ? palette.direct : palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy Webhook URL"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                        // Metadata Pills (Filters, Target, Secret, Poll, Count)
                        HStack(spacing: 6) {
                            if !entry.trigger.eventFilters.isEmpty {
                                metaChip(entry.trigger.eventFilters.prefix(3).joined(separator: ", "), palette: palette)
                            }
                            if entry.trigger.target.type == "existing_agent", let aid = entry.trigger.target.agentId {
                                metaChip("\(OrbitL10n.tr("Agent")): \(aid.prefix(8))", palette: palette)
                            } else if let cwd = entry.trigger.target.cwd {
                                metaChip("\(OrbitL10n.tr("Spawn")): \(OrbitPathLogic.basename(cwd))", palette: palette)
                            }
                            if entry.trigger.hasSecret {
                                metaChip(OrbitL10n.tr("Signed"), palette: palette)
                            }
                            if let poll = entry.trigger.githubPoll {
                                metaChip("Poll \(poll.repo) · \(poll.pollIntervalSecs)s", palette: palette)
                            }
                            if entry.trigger.triggerCount > 0 {
                                Text("\(entry.trigger.triggerCount) \(OrbitL10n.tr("events"))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            let rel = OrbitAutomationsTimeHelpers.formatRelativeMs(entry.trigger.lastTriggeredAtMs)
                            if !rel.isEmpty {
                                Text("· \(rel)")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 6) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { entry.trigger.enabled },
                                set: { next in
                                    Task { @MainActor in
                                        await toggleTriggerEnabled(hostId: entry.hostId, trigger: entry.trigger, enabled: next)
                                    }
                                }
                            )
                        )
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)

                        OrbitMacPillButton(
                            title: isTesting ? OrbitL10n.tr("Testing…") : OrbitL10n.tr("Test"),
                            systemImage: "paperplane"
                        ) {
                            Task { @MainActor in
                                await testEventTrigger(hostId: entry.hostId, trigger: entry.trigger)
                            }
                        }
                        .disabled(isTesting)

                        OrbitMacPillButton(title: OrbitL10n.tr("Edit"), systemImage: "pencil") {
                            triggerSheetContext = TriggerSheetContext(
                                hostId: entry.hostId,
                                editingTrigger: entry.trigger
                            )
                        }

                        Button {
                            pendingDeleteTrigger = (entry.hostId, entry.trigger)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.danger)
                                .frame(width: 26, height: 26)
                                .background(palette.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Delete Trigger"))
                    }
                }

                // Per-Trigger Delivery Logs Disclosure
                OrbitMacHairline()

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        if isExpanded {
                            expandedTriggerDeliveryKeys.remove(key)
                        } else {
                            expandedTriggerDeliveryKeys.insert(key)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                        Text(OrbitL10n.tr("Delivery Logs"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text("\(triggerDeliveries.count)")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgFaint)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isExpanded {
                    if triggerDeliveries.isEmpty {
                        Text(OrbitL10n.tr("No deliveries received yet. Click Test to simulate a sample event."))
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.vertical, 3)
                    } else {
                        VStack(spacing: 5) {
                            ForEach(Array(triggerDeliveries.prefix(10)), id: \.deliveryId) { delivery in
                                deliveryRow(
                                    hostId: entry.hostId,
                                    hostName: entry.hostName,
                                    delivery: delivery,
                                    multiHost: false,
                                    palette: palette
                                )
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    @ViewBuilder
    private func deliveryRow(
        hostId: String,
        hostName: String,
        delivery: OrbitEventTriggerDelivery,
        multiHost: Bool,
        palette: OrbitPalette
    ) -> some View {
        let color: Color = {
            if delivery.status == "dispatched" { return palette.direct }
            if delivery.status == "error" || delivery.status == "rejected_signature" || delivery.status == "rate_limited" {
                return palette.danger
            }
            return palette.fgMuted
        }()
        let rel = OrbitAutomationsTimeHelpers.formatRelativeMs(delivery.receivedAtMs)

        HStack(alignment: .center, spacing: 8) {
            statusPill(delivery.status.replacingOccurrences(of: "_", with: " ").capitalized, color: color)
            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 6) {
                    Text(delivery.eventType)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                    if !rel.isEmpty {
                        Text("· \(rel)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                    if multiHost {
                        Text("· \(hostName)")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                if !delivery.summary.isEmpty {
                    Text(delivery.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let aid = delivery.dispatchedAgentId, !aid.isEmpty {
                OrbitMacPillButton(title: OrbitL10n.tr("Open")) {
                    store.selectSession(hostId: hostId, agentId: aid)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.recessed, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - Trigger RPC Operations

    func loadTriggersForVisibleHosts() async {
        let targets = filteredHostEntries.filter(\.isOnline).map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for hostId in targets {
                group.addTask { @MainActor in
                    await loadTriggers(forHostId: hostId)
                }
            }
        }
    }

    func loadTriggers(forHostId hostId: String) async {
        guard let desktop = store.session?.desktop, !hostId.isEmpty else { return }
        triggerLoadingHosts.insert(hostId)
        triggerErrorByHost.removeValue(forKey: hostId)
        defer { triggerLoadingHosts.remove(hostId) }

        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.listEventTriggersJson(hostId: hostId)
            }
            guard let data = rawJson.data(using: .utf8) else {
                triggerErrorByHost[hostId] = OrbitL10n.tr("Invalid UTF-8 response from event triggers RPC")
                return
            }
            let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
            triggerSnapshotsByHost[hostId] = decoded
        } catch is CancellationError {
            return
        } catch {
            triggerErrorByHost[hostId] = error.localizedDescription
        }
    }

    func toggleTriggerEnabled(hostId: String, trigger: OrbitEventTriggerRecord, enabled: Bool) async {
        guard let desktop = store.session?.desktop else { return }
        let payload = OrbitUpsertEventTriggerRequestPayload(
            hostId: hostId,
            triggerId: trigger.triggerId,
            name: trigger.name,
            source: trigger.source,
            eventFilters: trigger.eventFilters,
            promptTemplate: trigger.promptTemplate,
            target: trigger.target,
            secret: nil,
            keepExistingSecret: trigger.hasSecret,
            githubPoll: trigger.githubPoll,
            githubToken: nil,
            keepExistingToken: trigger.githubPoll?.hasToken ?? false,
            enabled: enabled
        )
        do {
            let encoded = try JSONEncoder().encode(payload)
            guard let reqJson = String(data: encoded, encoding: .utf8) else { return }
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.upsertEventTriggerJson(reqJson: reqJson)
            }
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
                triggerSnapshotsByHost[hostId] = decoded
            }
            store.showToast(
                enabled ? OrbitL10n.tr("Enabled event trigger") : OrbitL10n.tr("Disabled event trigger"),
                style: .info
            )
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func testEventTrigger(hostId: String, trigger: OrbitEventTriggerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        let key = "\(hostId)::\(trigger.triggerId)"
        testingTriggerKeys.insert(key)
        defer { testingTriggerKeys.remove(key) }

        let (eventType, payloadDict) = buildSampleEvent(for: trigger)
        do {
            let payloadData = try JSONSerialization.data(withJSONObject: payloadDict, options: [])
            guard let payloadJson = String(data: payloadData, encoding: .utf8) else { return }
            let rawDelivery = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.testEventTriggerJson(
                    hostId: hostId,
                    triggerId: trigger.triggerId,
                    sampleEventType: eventType,
                    samplePayloadJson: payloadJson
                )
            }
            if let data = rawDelivery.data(using: .utf8) {
                let delivery = try JSONDecoder().decode(OrbitEventTriggerDelivery.self, from: data)
                store.showToast(
                    "\(OrbitL10n.tr("Test delivery")): \(delivery.status) — \(delivery.summary)",
                    style: delivery.status == "dispatched" ? .success : .info
                )
            } else {
                store.showToast(OrbitL10n.tr("Sent sample test event"), style: .success)
            }
            expandedTriggerDeliveryKeys.insert(key)
            showAllDeliveriesDisclosure = true
            await loadTriggers(forHostId: hostId)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    func deleteEventTrigger(hostId: String, trigger: OrbitEventTriggerRecord) async {
        guard let desktop = store.session?.desktop else { return }
        let key = "\(hostId)::\(trigger.triggerId)"
        do {
            let rawJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.deleteEventTriggerJson(hostId: hostId, triggerId: trigger.triggerId)
            }
            if let data = rawJson.data(using: .utf8) {
                let decoded = try JSONDecoder().decode(OrbitEventTriggersSnapshot.self, from: data)
                triggerSnapshotsByHost[hostId] = decoded
            }
            expandedTriggerDeliveryKeys.remove(key)
            if copiedWebhookKey == key {
                copiedWebhookKey = nil
            }
            store.showToast(OrbitL10n.fmt("Deleted trigger %@", trigger.name), style: .info)
        } catch {
            store.showToast(error.localizedDescription, style: .error)
        }
    }

    private func buildSampleEvent(for trigger: OrbitEventTriggerRecord) -> (eventType: String, payload: [String: Any]) {
        let firstFilter = trigger.eventFilters
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0 != "*" }
        let cleanFilter = firstFilter?.replacingOccurrences(of: ".*", with: ".opened")

        switch trigger.source {
        case .github:
            let repo = trigger.githubPoll?.repo ?? "owner/repo"
            return (
                cleanFilter ?? "pull_request.opened",
                [
                    "action": "opened",
                    "repository": ["full_name": repo],
                    "sender": ["login": "orbit-test"],
                    "pull_request": [
                        "number": 42,
                        "title": "Sample PR health check",
                        "html_url": "https://github.com/\(repo)/pull/42",
                        "body": "Synthetic test payload triggered from Orbit macOS."
                    ]
                ]
            )
        case .slack:
            return (
                cleanFilter ?? "app_mention",
                [
                    "type": "event_callback",
                    "event": [
                        "type": "app_mention",
                        "user": "U_ORBIT_TEST",
                        "channel": "C_ENGINEERING",
                        "text": "<@ORBIT> Please run a quick status check."
                    ]
                ]
            )
        case .linear:
            return (
                cleanFilter ?? "Issue.create",
                [
                    "action": "create",
                    "type": "Issue",
                    "data": [
                        "identifier": "ORB-101",
                        "title": "Sample Linear triage issue",
                        "url": "https://linear.app/orbit/issue/ORB-101",
                        "description": "Synthetic Linear event payload triggered from Orbit macOS."
                    ]
                ]
            )
        case .genericWebhook:
            return (
                cleanFilter ?? "webhook.test",
                [
                    "event": cleanFilter ?? "webhook.test",
                    "title": "Orbit Webhook Test",
                    "body": "Synthetic webhook test payload triggered from Orbit macOS."
                ]
            )
        }
    }
}
