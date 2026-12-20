import SwiftUI

private struct QueueRowAccessibilityActionsModifier: ViewModifier {
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMergeNext: () -> Void

    func body(content: Content) -> some View {
        content
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveUp, label: OrbitL10n.tr("Move Up"), action: onMoveUp))
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveDown, label: OrbitL10n.tr("Move Down"), action: onMoveDown))
            .modifier(ConditionalAccessibilityAction(isEnabled: canMoveDown, label: OrbitL10n.tr("Merge with Next"), action: onMergeNext))
    }
}

private struct ConditionalAccessibilityAction: ViewModifier {
    let isEnabled: Bool
    let label: String
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: Text(label), action)
        } else {
            content
        }
    }
}

// MARK: - Queued Prompts Tray (Headerless Desktop / HarmonyOS Parity + Inline Drag Reorder)

extension OmniComposerView {
    struct QueuedRowBadge: Identifiable {
        let id: String
        let kind: String
        let label: String
        let sfSymbol: String?
    }

    func queuedPromptsTray(_ queuedList: [QueuedPromptItem]) -> some View {
        let awaitingDecision = store.isActiveAgentAwaitingDecision
        let host = store.selectedHostDetail?.host ?? store.activeHost
        let canSafelyFlush = composer.canSafelyFlushActiveQueuedPrompts(
            isAwaitingDecision: awaitingDecision,
            supportsServerQueue: host?.supportsServerQueue == true,
            supportsSafeQueueFlush: host?.supportsSafeQueueFlush ?? false
        )
        let isPersonalAgent = store.isActiveAgentPersonalAgent
        let maxListHeight: CGFloat = verticalSizeClass == .compact ? 96 : 156
        let fallbackHeight =
            CGFloat(queuedList.count) * Self.queueRowMinHeight
            + CGFloat(max(0, queuedList.count - 1)) * Self.queueRowSpacing
            + Self.queueTrayVerticalPadding * 2
        let measuredOrFallback = queueContentHeight > 1 ? queueContentHeight : fallbackHeight
        let resolvedHeight = min(maxListHeight, measuredOrFallback)
        let isDraggingQueue = draggedQueueItemId != nil
        let canScrollTray = measuredOrFallback > maxListHeight + 1
        let canReorder = queuedList.count > 1

        return ScrollViewReader { trayProxy in
            ScrollView(.vertical, showsIndicators: canScrollTray) {
                VStack(alignment: .leading, spacing: Self.queueRowSpacing) {
                    queuedPromptRows(
                        queuedList,
                        awaitingDecision: awaitingDecision,
                        canSafelyFlush: canSafelyFlush,
                        isPersonalAgent: isPersonalAgent,
                        isDraggingQueue: isDraggingQueue
                    )
                }
                .padding(.horizontal, Self.queueTrayHorizontalPadding)
                .padding(.vertical, Self.queueTrayVerticalPadding)
                .coordinateSpace(name: Self.queueReorderCoordSpace)
                .background {
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { queueContentHeight = geo.size.height }
                            .onChange(of: geo.size.height) { _, newHeight in
                                if abs(newHeight - queueContentHeight) > 0.5 {
                                    queueContentHeight = newHeight
                                }
                            }
                    }
                }
            }
            .onChange(of: draggedQueueTargetIndex) { _, targetIdx in
                guard canScrollTray, draggedQueueItemId != nil, queuedList.indices.contains(targetIdx) else { return }
                let targetId = queuedList[targetIdx].id
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    trayProxy.scrollTo(targetId)
                }
            }
        }
        .frame(height: resolvedHeight)
        .scrollDisabled(isDraggingQueue || !canScrollTray)
        .scrollDismissesKeyboard(.never)
        .orbitExcludeFromDrawerSwipe(canReorder)
        .background(palette.elevated)
        .clipShape(RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: OrbitDockMetrics.compactCardOuterRadius, style: .continuous)
                .strokeBorder(
                    palette.borderDefault,
                    lineWidth: OrbitDockMetrics.cardBorderWidth(isDark: palette.isDark)
                )
        )
        .shadow(
            color: OrbitDockMetrics.cardShadowColor(palette: palette),
            radius: OrbitDockMetrics.cardShadowRadius,
            y: OrbitDockMetrics.cardShadowY
        )
    }

    func queuedPromptRows(
        _ queuedList: [QueuedPromptItem],
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        let canReorder = queuedList.count > 1
        let draggedHeight: Double = {
            guard let activeId = draggedQueueItemId else { return Double(Self.queueRowMinHeight) }
            return Double(queueRowHeights[activeId] ?? Self.queueRowMinHeight)
        }()

        return ForEach(Array(queuedList.enumerated()), id: \.element.id) { idx, item in
            queuedPromptRow(
                item: item,
                idx: idx,
                totalCount: queuedList.count,
                canReorder: canReorder,
                draggedHeight: draggedHeight,
                awaitingDecision: awaitingDecision,
                canSafelyFlush: canSafelyFlush,
                isPersonalAgent: isPersonalAgent,
                isDraggingQueue: isDraggingQueue
            )
        }
    }

    func queuedPromptRow(
        item: QueuedPromptItem,
        idx: Int,
        totalCount: Int,
        canReorder: Bool,
        draggedHeight: Double,
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        let isDragged = draggedQueueItemId == item.id
        let isSettling = settlingQueueItemId == item.id
        let isExpanded = expandedQueuedPromptId == item.id
        let trimmedPrompt = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let totalImages = queuedImageTotalCount(for: item)
        let otherBadges = queuedOtherBadges(for: item)
        let rowOffsetY = resolvedQueueRowOffsetY(
            index: idx,
            isDragged: isDragged,
            isSettling: isSettling,
            isDraggingQueue: isDraggingQueue,
            draggedHeight: draggedHeight
        )
        let isElevated = isDragged || isSettling
        let liftedFill: Color = isElevated
            ? (palette.isDark ? palette.recessed : palette.elevated)
            : .clear
        let liftedShadow: Color = isElevated
            ? (palette.isDark ? Color.black.opacity(0.36) : palette.fgPrimary.opacity(0.12))
            : .clear

        return HStack(alignment: isExpanded ? .top : .center, spacing: 6) {
            queuedPromptLeadingHandle(item: item, canReorder: canReorder, isDragged: isElevated)
            queuedPromptContentArea(
                item: item,
                canReorder: canReorder,
                isExpanded: isExpanded,
                trimmedPrompt: trimmedPrompt,
                totalImages: totalImages,
                otherBadges: otherBadges
            )
            queuedPromptTrailingActions(
                item: item,
                awaitingDecision: awaitingDecision,
                canSafelyFlush: canSafelyFlush,
                isPersonalAgent: isPersonalAgent,
                isDraggingQueue: isDraggingQueue
            )
            .layoutPriority(2)
        }
        .id(item.id)
        .padding(.leading, canReorder ? 0 : 6)
        .padding(.trailing, 2)
        .frame(minHeight: Self.queueRowMinHeight)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { queueRowHeights[item.id] = geo.size.height }
                    .onChange(of: geo.size.height) { _, newHeight in
                        if abs((queueRowHeights[item.id] ?? 0) - newHeight) > 0.5 {
                            queueRowHeights[item.id] = newHeight
                        }
                    }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(liftedFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(isElevated ? palette.borderDefault : Color.clear, lineWidth: 1)
        )
        .shadow(color: liftedShadow, radius: isElevated ? 10 : 0, y: isElevated ? 4 : 0)
        .scaleEffect(isDragged && !reduceMotion ? 1.015 : 1.0)
        .offset(y: rowOffsetY)
        .zIndex(isDragged ? 10 : (isSettling ? 5 : 0))
        .modifier(
            QueueRowAccessibilityActionsModifier(
                canMoveUp: idx > 0,
                canMoveDown: idx + 1 < totalCount,
                onMoveUp: { store.moveQueuedPrompt(fromIndex: idx, toIndex: idx - 1) },
                onMoveDown: { store.moveQueuedPrompt(fromIndex: idx, toIndex: idx + 1) },
                onMergeNext: { store.mergeQueuedPromptWithNext(item) }
            )
        )
    }

    func resolvedQueueRowOffsetY(
        index: Int,
        isDragged: Bool,
        isSettling: Bool,
        isDraggingQueue: Bool,
        draggedHeight: Double
    ) -> CGFloat {
        if isDragged { return draggedQueueOffsetY }
        if isSettling { return settlingQueueOffsetY }
        guard isDraggingQueue else { return 0 }
        return CGFloat(
            OrbitQueueReorderLogic.neighborOffsetY(
                forIndex: index,
                fromIndex: draggedQueueStartIndex,
                targetIndex: draggedQueueTargetIndex,
                draggedRowHeight: draggedHeight,
                rowSpacing: Double(Self.queueRowSpacing)
            )
        )
    }

    @ViewBuilder
    func queuedPromptLeadingHandle(
        item: QueuedPromptItem,
        canReorder: Bool,
        isDragged: Bool
    ) -> some View {
        if canReorder {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isDragged ? palette.fgPrimary : palette.fgMuted)
                .frame(width: OrbitSpacing.hitTarget, height: Self.queueRowMinHeight)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.queueReorderCoordSpace))
                        .updating($isQueueGestureActive) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            updateQueueDrag(
                                itemId: item.id,
                                rawTranslationY: value.translation.height
                            )
                        }
                        .onEnded { _ in
                            finishQueueDrag()
                        }
                )
                .accessibilityHidden(true)
        } else {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .frame(width: 18, height: Self.queueRowMinHeight)
                .accessibilityHidden(true)
        }
    }

    func queuedPromptContentArea(
        item: QueuedPromptItem,
        canReorder: Bool,
        isExpanded: Bool,
        trimmedPrompt: String,
        totalImages: Int,
        otherBadges: [QueuedRowBadge]
    ) -> some View {
        let visibleOtherBadges = Array(otherBadges.prefix(2))
        let hiddenOtherCount = max(0, otherBadges.count - visibleOtherBadges.count)
        let hasPromptText = !trimmedPrompt.isEmpty

        return HStack(alignment: isExpanded ? .top : .center, spacing: 6) {
            if totalImages > 0 {
                queuedImageThumbsStrip(for: item)
                    .padding(.top, isExpanded ? 1 : 0)
            }

            ForEach(visibleOtherBadges) { badge in
                queuedPromptBadgePill(badge, hasPromptText: hasPromptText)
            }

            if hiddenOtherCount > 0 {
                Text("+\(hiddenOtherCount)")
                    .font(OrbitTypography.code(.medium))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .fixedSize()
            }

            if hasPromptText {
                Text(trimmedPrompt)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(isExpanded ? 20 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: isExpanded)
                    .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else if otherBadges.isEmpty && totalImages > 0 {
                Text(
                    totalImages == 1
                        ? OrbitL10n.tr("composer.imageCountOne")
                        : OrbitL10n.fmtKey("composer.imageCountMany", defaultValue: "%d images", totalImages)
                )
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else if otherBadges.isEmpty {
                Text(item.summaryPreview)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 36, maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, isExpanded ? 9 : 0)
        .frame(minHeight: Self.queueRowMinHeight, alignment: isExpanded ? .topLeading : .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            guard hasPromptText, draggedQueueItemId == nil else { return }
            if let endedAt = lastQueueDragEndedAt, Date().timeIntervalSince(endedAt) < 0.22 {
                return
            }
            withAnimation(reduceMotion ? nil : OrbitMotion.ui) {
                expandedQueuedPromptId = isExpanded ? nil : item.id
            }
            store.hapticSelection()
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: OrbitSpacing.longPressDuration)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.queueReorderCoordSpace)))
                .updating($isQueueGestureActive) { value, state, _ in
                    if case .second(true, _) = value {
                        state = true
                    }
                }
                .onChanged { value in
                    guard canReorder else { return }
                    if case let .second(true, drag) = value {
                        updateQueueDrag(
                            itemId: item.id,
                            rawTranslationY: drag?.translation.height ?? 0
                        )
                    }
                }
                .onEnded { value in
                    switch value {
                    case .second(true, _):
                        finishQueueDrag()
                    default:
                        if draggedQueueItemId == item.id {
                            resetQueueDragState()
                        }
                    }
                },
            including: canReorder ? .gesture : .none
        )
        .accessibilityHint(
            hasPromptText
                ? OrbitL10n.tr(isExpanded ? "Collapse queued prompts" : "Expand queued prompts")
                : ""
        )
    }

    @ViewBuilder
    func queuedPromptBadgePill(_ badge: QueuedRowBadge, hasPromptText: Bool) -> some View {
        if badge.kind == "slash" {
            HStack(spacing: 3) {
                if let symbol = badge.sfSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.primary)
                        .accessibilityHidden(true)
                }
                Text(badge.label)
                    .font(OrbitTypography.code(.medium))
                    .foregroundStyle(palette.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: 96, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                palette.primary.opacity(palette.isDark ? 0.18 : 0.10),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .layoutPriority(0.5)
        } else {
            HStack(spacing: 3) {
                if let symbol = badge.sfSymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                }
                Text(badge.label)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: hasPromptText ? 88 : 160, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(palette.recessed, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .layoutPriority(0.5)
        }
    }

    func queuedPromptTrailingActions(
        item: QueuedPromptItem,
        awaitingDecision: Bool,
        canSafelyFlush: Bool,
        isPersonalAgent: Bool,
        isDraggingQueue: Bool
    ) -> some View {
        let _ = isPersonalAgent
        return HStack(spacing: 0) {
            if awaitingDecision {
                Text(OrbitL10n.tr("Waiting"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .fixedSize()
            } else if !canSafelyFlush {
                Text(OrbitL10n.tr("Queued"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .fixedSize()
            } else {
                let isSteerAction = store.isActiveAgentTurnBusy
                Button {
                    let host = store.selectedHostDetail?.host ?? store.activeHost
                    guard composer.canSafelyFlushActiveQueuedPrompts(
                        isAwaitingDecision: store.isActiveAgentAwaitingDecision,
                        supportsServerQueue: host?.supportsServerQueue == true,
                        supportsSafeQueueFlush: host?.supportsSafeQueueFlush ?? false
                    ),
                    store.canSafelyFlushActiveQueuedPrompts,
                    store.checkComposerAttachments(item.attachedContexts) else {
                        store.hapticWarning()
                        return
                    }
                    if expandedQueuedPromptId == item.id {
                        expandedQueuedPromptId = nil
                    }
                    store.steerOrSendQueuedPrompt(item)
                } label: {
                    Text(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 6)
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: Self.queueRowMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel(isSteerAction ? OrbitL10n.tr("Steer") : OrbitL10n.tr("Send"))
            }

            Button {
                if expandedQueuedPromptId == item.id {
                    expandedQueuedPromptId = nil
                }
                store.editQueuedPrompt(item)
                composer.requestFocus()
            } label: {
                Text(OrbitL10n.tr("Edit"))
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: Self.queueRowMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(OrbitL10n.tr("Edit Queued Prompt"))

            Button {
                if expandedQueuedPromptId == item.id {
                    expandedQueuedPromptId = nil
                }
                store.removeQueuedPrompt(item)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: Self.queueRowMinHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Remove Queued Prompt"))
        }
        .opacity(isDraggingQueue ? 0.45 : 1.0)
        .allowsHitTesting(!isDraggingQueue)
        .animation(reduceMotion ? nil : OrbitMotion.ui, value: isDraggingQueue)
    }

    func updateQueueDrag(itemId: String, rawTranslationY: CGFloat) {
        let queuedList = store.activeQueuedPrompts
        guard queuedList.count > 1 else {
            resetQueueDragState()
            return
        }
        if draggedQueueItemId == nil {
            guard let liveIdx = queuedList.firstIndex(where: { $0.id == itemId }) else { return }
            settleQueueTask?.cancel()
            settleQueueTask = nil
            settleQueueGeneration &+= 1
            if expandedQueuedPromptId != nil {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    expandedQueuedPromptId = nil
                }
            }
            settlingQueueItemId = nil
            settlingQueueOffsetY = 0
            draggedQueueItemId = itemId
            draggedQueueStartIndex = liveIdx
            draggedQueueTargetIndex = liveIdx
            draggedQueueOffsetY = 0
            store.hapticMedium()
        }
        guard draggedQueueItemId == itemId else { return }

        let heights = queuedList.map { Double(queueRowHeights[$0.id] ?? Self.queueRowMinHeight) }
        let clamped = OrbitQueueReorderLogic.clampedTranslationY(
            fromIndex: draggedQueueStartIndex,
            rawTranslationY: Double(rawTranslationY),
            rowHeights: heights,
            rowSpacing: Double(Self.queueRowSpacing),
            fallbackRowHeight: Double(Self.queueRowMinHeight)
        )
        let nextTarget = OrbitQueueReorderLogic.targetIndex(
            fromIndex: draggedQueueStartIndex,
            translationY: clamped,
            rowHeights: heights,
            rowSpacing: Double(Self.queueRowSpacing),
            fallbackRowHeight: Double(Self.queueRowMinHeight)
        )
        draggedQueueOffsetY = CGFloat(clamped)
        if nextTarget != draggedQueueTargetIndex {
            if reduceMotion {
                draggedQueueTargetIndex = nextTarget
            } else {
                withAnimation(OrbitMotion.ui) {
                    draggedQueueTargetIndex = nextTarget
                }
            }
            store.hapticSelection()
        }
    }

    func finishQueueDrag() {
        guard let activeId = draggedQueueItemId else { return }
        let queuedList = store.activeQueuedPrompts
        let startIdx = draggedQueueStartIndex
        let finalIdx = draggedQueueTargetIndex
        let currentOffset = draggedQueueOffsetY
        let heights = queuedList.map { Double(queueRowHeights[$0.id] ?? Self.queueRowMinHeight) }
        lastQueueDragEndedAt = Date()

        let didMove =
            startIdx != finalIdx
            && queuedList.indices.contains(startIdx)
            && queuedList.indices.contains(finalIdx)
            && queuedList[startIdx].id == activeId

        let residual: CGFloat
        if didMove {
            let slotDelta = CGFloat(
                OrbitQueueReorderLogic.slotDeltaY(
                    fromIndex: startIdx,
                    targetIndex: finalIdx,
                    rowHeights: heights,
                    rowSpacing: Double(Self.queueRowSpacing),
                    fallbackRowHeight: Double(Self.queueRowMinHeight)
                )
            )
            residual = currentOffset - slotDelta
        } else {
            residual = currentOffset
        }

        let shouldAnimateSettle = !reduceMotion && abs(residual) > 0.5
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            if didMove {
                store.moveQueuedPrompt(fromIndex: startIdx, toIndex: finalIdx, playHaptic: false)
            }
            draggedQueueItemId = nil
            draggedQueueStartIndex = 0
            draggedQueueTargetIndex = 0
            draggedQueueOffsetY = 0
            settlingQueueItemId = shouldAnimateSettle ? activeId : nil
            settlingQueueOffsetY = shouldAnimateSettle ? residual : 0
        }

        settleQueueTask?.cancel()
        settleQueueTask = nil
        settleQueueGeneration &+= 1
        let mySettleGen = settleQueueGeneration

        if shouldAnimateSettle {
            settleQueueTask = Task { @MainActor in
                await Task.yield()
                guard !Task.isCancelled, settleQueueGeneration == mySettleGen,
                      settlingQueueItemId == activeId else { return }
                withAnimation(OrbitMotion.ui) {
                    settlingQueueOffsetY = 0
                }
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, settleQueueGeneration == mySettleGen,
                      settlingQueueItemId == activeId, abs(settlingQueueOffsetY) <= 0.5 else { return }
                settlingQueueItemId = nil
                settleQueueTask = nil
            }
        }
        if didMove {
            store.hapticLight()
        }
    }

    func resetQueueDragState() {
        settleQueueTask?.cancel()
        settleQueueTask = nil
        settleQueueGeneration &+= 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            draggedQueueItemId = nil
            draggedQueueStartIndex = 0
            draggedQueueTargetIndex = 0
            draggedQueueOffsetY = 0
            settlingQueueItemId = nil
            settlingQueueOffsetY = 0
        }
    }

    func queuedImageTotalCount(for item: QueuedPromptItem) -> Int {
        let localImages = item.attachedContexts.reduce(into: 0) { count, ctx in
            if case .stagedImage = ctx { count += 1 }
        }
        let serverImages = item.badges.reduce(into: 0) { count, badge in
            if badge.kind == "image" { count += 1 }
        }
        return max(localImages, serverImages)
    }

    func queuedOtherBadges(for item: QueuedPromptItem) -> [QueuedRowBadge] {
        var result: [QueuedRowBadge] = []
        let serverNonImages = item.badges.filter { $0.kind != "image" }
        if !serverNonImages.isEmpty {
            if let directive = item.slashDirective,
               !serverNonImages.contains(where: { $0.kind == "slash" }) {
                result.append(QueuedRowBadge(
                    id: "slash:\(directive.badgeLabel)",
                    kind: "slash",
                    label: directive.badgeLabel,
                    sfSymbol: nil
                ))
            }
            for (idx, badge) in serverNonImages.enumerated() {
                result.append(QueuedRowBadge(
                    id: "b:\(idx):\(badge.kind):\(badge.label)",
                    kind: badge.kind,
                    label: badge.label,
                    sfSymbol: queuedBadgeSymbol(for: badge.kind)
                ))
            }
            return result
        }

        if let directive = item.slashDirective {
            result.append(QueuedRowBadge(
                id: "slash:\(directive.badgeLabel)",
                kind: "slash",
                label: directive.badgeLabel,
                sfSymbol: nil
            ))
        }
        for ctx in item.attachedContexts {
            if case .stagedImage = ctx { continue }
            result.append(QueuedRowBadge(
                id: "ctx:\(ctx.id)",
                kind: "context",
                label: ctx.chipLabel,
                sfSymbol: ctx.icon
            ))
        }
        for quote in item.quotedDiffSnippets {
            result.append(QueuedRowBadge(
                id: "q:\(quote.id)",
                kind: "quote",
                label: quote.chipLabel,
                sfSymbol: "doc.text"
            ))
        }
        return result
    }

    func queuedBadgeSymbol(for kind: String) -> String? {
        switch kind {
        case "skill":
            return "sparkles"
        case "command":
            return "terminal"
        case "folder":
            return "folder"
        case "pr":
            return "arrow.triangle.branch"
        case "web":
            return "globe"
        case "file", "diff", "quote":
            return "doc.text"
        default:
            return nil
        }
    }

    @ViewBuilder
    func queuedImageThumbsStrip(for item: QueuedPromptItem) -> some View {
        let localImagePreviews: [(id: String, data: Data?)] = item.attachedContexts.compactMap { ctx in
            if case let .stagedImage(id, _, _, previewData, _, _) = ctx {
                return (id: id, data: previewData)
            }
            return nil
        }
        let serverImageBadges = item.badges.filter { $0.kind == "image" }
        let totalImages = max(localImagePreviews.count, serverImageBadges.count)
        if totalImages > 0 {
            let maxThumbs = 3
            let visibleCount = min(totalImages, maxThumbs)
            let overflowCount = max(0, totalImages - maxThumbs)
            HStack(spacing: 3) {
                ForEach(0..<visibleCount, id: \.self) { idx in
                    let localPreview: (id: String, data: Data?)? = idx < localImagePreviews.count ? localImagePreviews[idx] : nil
                    let isLastWithOverflow = idx == visibleCount - 1 && overflowCount > 0
                    ZStack {
                        if let localPreview, let previewData = localPreview.data {
                            ComposerDataImageThumbnailView(
                                cacheKey: "q::\(localPreview.id)::\(previewData.count)",
                                data: previewData,
                                placeholderIconSize: 10,
                                placeholderFill: palette.recessed
                            )
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        if isLastWithOverflow {
                            Color.black.opacity(0.55)
                            Text("+\(overflowCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Color.white)
                        }
                    }
                    .frame(width: 20, height: 20)
                    .background(palette.recessed)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
                }
            }
            .fixedSize()
        }
    }
}
