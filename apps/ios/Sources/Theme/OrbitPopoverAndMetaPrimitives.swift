import SwiftUI

/// Shared Line-2 metadata strip for strict 2-line agent rows (`[OrbitProviderIcon 11pt][Model][Effort] · [Status] · [secondaryMeta]`, H-01).
public struct OrbitAgentMetaLineView: View {
    public let provider: FfiProviderKind
    public let modelLabel: String
    public let effortLabel: String?
    public let fallbackLabel: String
    public let statusText: String?
    public let statusColor: Color?
    public let statusEmphasis: Bool
    public let secondaryMeta: String?

    @Environment(\.orbitPalette) private var palette

    public init(
        provider: FfiProviderKind,
        modelLabel: String,
        effortLabel: String? = nil,
        fallbackLabel: String? = nil,
        statusText: String? = nil,
        statusColor: Color? = nil,
        statusEmphasis: Bool = false,
        secondaryMeta: String? = nil
    ) {
        self.provider = provider
        self.modelLabel = modelLabel
        self.effortLabel = effortLabel
        self.fallbackLabel = fallbackLabel ?? OrbitFormatters.providerShortLabel(provider)
        self.statusText = statusText
        self.statusColor = statusColor
        self.statusEmphasis = statusEmphasis
        self.secondaryMeta = secondaryMeta
    }

    public var body: some View {
        let trimmedModel = modelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let showModel = !trimmedModel.isEmpty && trimmedModel.lowercased() != "default"
        let trimmedEffort = effortLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStatus = statusText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecondary = secondaryMeta?.trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: 4) {
            OrbitProviderIcon(provider: provider, size: 11)
                .frame(width: 11, height: 11)

            if showModel {
                Text(trimmedModel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let effort = trimmedEffort, !effort.isEmpty {
                    Text(effort)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
            } else {
                Text(fallbackLabel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }

            if let status = trimmedStatus, !status.isEmpty {
                Text("·")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)

                Text(status)
                    .font(OrbitTypography.meta(statusEmphasis ? .medium : .regular))
                    .foregroundStyle(statusColor ?? palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }

            if let secondary = trimmedSecondary, !secondary.isEmpty {
                Text("·")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)

                Text(secondary)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Compact Liquid Glass Popover Primitives

private struct OrbitPopoverRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                ZStack {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.activeRowFill.opacity(0.85))
                    }
                    if configuration.isPressed {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.subtleFill)
                    }
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

public struct OrbitPopoverSectionHeader: View {
    public let title: String
    public let trailing: String?

    @Environment(\.orbitPalette) private var palette

    public init(title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        let trimmedTrailing = trailing?.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 8) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let trimmedTrailing, !trimmedTrailing.isEmpty {
                Text(trimmedTrailing)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

public struct OrbitPopoverLeadingIcon: View {
    public let systemName: String?
    public let color: Color?

    @Environment(\.orbitPalette) private var palette

    public init(systemName: String?, color: Color? = nil) {
        self.systemName = systemName
        self.color = color
    }

    @ViewBuilder
    public var body: some View {
        if let systemName {
            Image(systemName: systemName)
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(color ?? palette.fgSecondary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)
        }
    }
}

public struct OrbitPopoverOptionRow<Leading: View, TrailingBadge: View>: View {
    public let title: String
    public let subtitle: String?
    public let isSelected: Bool
    public let action: () -> Void
    private let hasLeading: Bool
    private let leading: Leading
    private let trailingBadge: TrailingBadge

    @Environment(\.orbitPalette) private var palette
    @ScaledMetric(relativeTo: .subheadline) private var firstLineBoxHeight: CGFloat = 18

    public init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailingBadge: () -> TrailingBadge
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isSelected: isSelected,
            hasLeading: Leading.self != EmptyView.self,
            action: action,
            leading: leading,
            trailingBadge: trailingBadge
        )
    }

    fileprivate init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        hasLeading: Bool,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailingBadge: () -> TrailingBadge
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.hasLeading = hasLeading
        self.action = action
        self.leading = leading()
        self.trailingBadge = trailingBadge()
    }

    public var body: some View {
        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSubtitle = !(trimmedSubtitle?.isEmpty ?? true)

        Button(action: action) {
            HStack(alignment: hasSubtitle ? .top : .center, spacing: 8) {
                if hasLeading {
                    leading
                        .frame(minHeight: hasSubtitle ? firstLineBoxHeight : nil, alignment: .center)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgPrimary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let trimmedSubtitle, !trimmedSubtitle.isEmpty {
                        Text(trimmedSubtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                trailingBadge

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(height: hasSubtitle ? firstLineBoxHeight : nil, alignment: .center)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, hasSubtitle ? 8 : 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitPopoverRowButtonStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension OrbitPopoverOptionRow where Leading == OrbitPopoverLeadingIcon, TrailingBadge == EmptyView {
    public init(
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        iconColor: Color? = nil,
        isSelected: Bool,
        action: @escaping () -> Void
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isSelected: isSelected,
            hasLeading: systemImage != nil,
            action: action,
            leading: {
                OrbitPopoverLeadingIcon(systemName: systemImage, color: iconColor)
            },
            trailingBadge: { EmptyView() }
        )
    }
}

public struct OrbitPopoverActionRow: View {
    public let title: String
    public let systemImage: String
    public let action: () -> Void

    @Environment(\.orbitPalette) private var palette

    public init(title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitPopoverRowButtonStyle(isSelected: false))
    }
}

private struct OrbitCompactPopoverBackgroundModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
        } else {
            content.presentationBackground(.ultraThinMaterial)
        }
        #else
        content.presentationBackground(.ultraThinMaterial)
        #endif
    }
}

public extension View {
    func orbitCompactPopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .top,
        palette: OrbitPalette,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        self.popover(
            isPresented: isPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: arrowEdge
        ) {
            content()
                .environment(\.orbitPalette, palette)
                .presentationCompactAdaptation(.popover)
                .modifier(OrbitCompactPopoverBackgroundModifier())
        }
    }
}

/// Flow-wrapping layout for compact Launchpad pills & tags that automatically wraps onto new rows
/// within tight phone viewports instead of clipping past the trailing screen edge.
public struct OrbitFlowLayout: Layout {
    public var spacing: CGFloat
    public var rowSpacing: CGFloat
    public var alignment: HorizontalAlignment

    public struct Cache {
        var lastMaxWidth: CGFloat?
        var sizes: [CGSize] = []
    }

    public init(spacing: CGFloat = 8, rowSpacing: CGFloat = 8, alignment: HorizontalAlignment = .center) {
        self.spacing = spacing
        self.rowSpacing = rowSpacing
        self.alignment = alignment
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.lastMaxWidth = nil
        cache.sizes.removeAll(keepingCapacity: true)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth: CGFloat = {
            if let w = proposal.width, w.isFinite, w > 1 {
                return w
            }
            return .infinity
        }()
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        let height = rows.enumerated().reduce(CGFloat(0)) { total, item in
            let rowHeight = item.element.map(\.size.height).max() ?? 0
            return total + rowHeight + (item.offset > 0 ? rowSpacing : 0)
        }
        let maxRowWidth = rows.map { row in
            row.enumerated().reduce(CGFloat(0)) { w, elem in
                w + elem.element.size.width + (elem.offset > 0 ? spacing : 0)
            }
        }.max() ?? 0
        let resolvedWidth = maxWidth.isFinite ? maxWidth : maxRowWidth
        return CGSize(width: resolvedWidth, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let rows = computeRows(maxWidth: max(1, bounds.width), subviews: subviews, cache: &cache)
        var y = bounds.minY
        for row in rows {
            let rowWidth = row.enumerated().reduce(CGFloat(0)) { w, elem in
                w + elem.element.size.width + (elem.offset > 0 ? spacing : 0)
            }
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x: CGFloat = {
                switch alignment {
                case .leading: return bounds.minX
                case .trailing: return bounds.maxX - rowWidth
                default: return bounds.minX + max(0, (bounds.width - rowWidth) / 2)
                }
            }()
            for item in row {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += rowHeight + rowSpacing
        }
    }

    private func computeRows(
        maxWidth: CGFloat,
        subviews: Subviews,
        cache: inout Cache
    ) -> [[(subview: LayoutSubview, size: CGSize)]] {
        let widthKey = maxWidth.isFinite ? (maxWidth * 2).rounded() / 2 : CGFloat.infinity
        let sizes: [CGSize]
        if cache.lastMaxWidth == widthKey && cache.sizes.count == subviews.count {
            sizes = cache.sizes
        } else {
            let itemProposal = maxWidth.isFinite ? ProposedViewSize(width: maxWidth, height: nil) : .unspecified
            var measured: [CGSize] = []
            measured.reserveCapacity(subviews.count)
            for subview in subviews {
                var size = subview.sizeThatFits(itemProposal)
                if maxWidth.isFinite, size.width > maxWidth {
                    size.width = maxWidth
                }
                measured.append(size)
            }
            cache.lastMaxWidth = widthKey
            cache.sizes = measured
            sizes = measured
        }

        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var currentWidth: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            let needed = currentRow.isEmpty ? size.width : currentWidth + spacing + size.width
            if !currentRow.isEmpty && needed > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentWidth = size.width
            } else {
                currentRow.append((subview, size))
                currentWidth = needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        return rows
    }
}
