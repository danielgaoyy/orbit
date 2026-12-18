import Foundation

// MARK: - 2D + iPhone Duo Adaptive Layout Classification

/// Platform-agnostic vertical/horizontal size class mirror usable in pure Swift logic tests
/// without importing SwiftUI or UIKit.
public enum OrbitSizeClass: String, Equatable, Hashable, Sendable {
    case compact
    case regular
    case unspecified
}

/// Platform-agnostic mirror of iOS 27.1+ `ReservedRegion` (foldable hinge/crease divisions
/// and inner camera occlusions), normalized in window/scene point coordinates.
public struct OrbitReservedRegion: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        /// A physical hinge or fold crease dividing the viewport into two interactive panes.
        case division
        /// A camera cutout, Dynamic Island, or hardware bezel occluding screen content.
        case occlusion
    }

    public let kind: Kind
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(kind: Kind, x: Double, y: Double, width: Double, height: Double) {
        self.kind = kind
        self.x = x
        self.y = y
        self.width = max(0, width)
        self.height = max(0, height)
    }

    public var minX: Double { x }
    public var maxX: Double { x + width }
    public var midX: Double { x + width * 0.5 }
    public var minY: Double { y }
    public var maxY: Double { y + height }
    public var midY: Double { y + height * 0.5 }
}

/// Complete 2D viewport snapshot passed into `OrbitViewportLayoutClassifier`.
/// Never depends on `UIDevice.userInterfaceIdiom` so iPhone Duo (`userInterfaceIdiom == .phone`)
/// receives first-class book, tabletop, and split-pane ergonomics.
public struct OrbitViewportGeometry: Equatable, Hashable, Sendable {
    public let width: Double
    public let height: Double
    public let horizontalSizeClass: OrbitSizeClass
    public let verticalSizeClass: OrbitSizeClass
    public let reservedRegions: [OrbitReservedRegion]
    public let isSoftwareKeyboardVisible: Bool
    public let keyboardHeight: Double

    public init(
        width: Double,
        height: Double,
        horizontalSizeClass: OrbitSizeClass = .unspecified,
        verticalSizeClass: OrbitSizeClass = .unspecified,
        reservedRegions: [OrbitReservedRegion] = [],
        isSoftwareKeyboardVisible: Bool = false,
        keyboardHeight: Double = 0
    ) {
        self.width = width.isFinite ? max(0, width) : 0
        self.height = height.isFinite ? max(0, height) : 0
        self.horizontalSizeClass = horizontalSizeClass
        self.verticalSizeClass = verticalSizeClass
        self.reservedRegions = reservedRegions
        self.isSoftwareKeyboardVisible = isSoftwareKeyboardVisible
        self.keyboardHeight = keyboardHeight.isFinite ? max(0, keyboardHeight) : 0
    }

    /// Detects a horizontal crease/hinge dividing the viewport into upper and lower halves
    /// (iPhone Duo tabletop / half-folded posture).
    public var horizontalDivisionRegion: OrbitReservedRegion? {
        guard width > 0, height > 0 else { return nil }
        return reservedRegions.first { region in
            guard region.kind == .division else { return false }
            let spansWidth = region.width >= width * 0.5
            let isHorizontalBand = region.width >= region.height
            let inMiddleBand = region.midY >= height * 0.25 && region.midY <= height * 0.75
            return spansWidth && isHorizontalBand && inMiddleBand
        }
    }

    /// Detects a vertical crease/hinge dividing the viewport into leading and trailing halves
    /// (iPhone Duo unfolded book posture).
    public var verticalDivisionRegion: OrbitReservedRegion? {
        guard width > 0, height > 0 else { return nil }
        return reservedRegions.first { region in
            guard region.kind == .division else { return false }
            let spansHeight = region.height >= height * 0.5
            let isVerticalBand = region.height >= region.width
            let inMiddleBand = region.midX >= width * 0.25 && region.midX <= width * 0.75
            return spansHeight && isVerticalBand && inMiddleBand
        }
    }
}

/// Canonical two-dimensional layout class shared across iOS, iPadOS, iPhone Duo, and macOS.
public enum OrbitViewportLayoutClass: String, Equatable, Hashable, Sendable {
    /// Narrow single-column phone (e.g., iPhone portrait `393×852`, iPhone Duo outer `466×678`).
    case compactPortrait
    /// Short-height phone in landscape (e.g., iPhone `844×390`, iPhone Duo outer landscape `678×466`).
    /// Never misclassified as split/book!
    case compactLandscape
    /// Unfolded iPhone Duo in book orientation (e.g., `626×890` portrait or `890×626` landscape),
    /// supporting overlay sidebar + inline side-by-side inspector/subagent pane with hinge avoidance.
    case duoBook
    /// Half-folded iPhone Duo in tabletop posture (horizontal `.division` crease):
    /// upper pane renders Stage reading, lower pane docks Composer + Decision Dock.
    case duoTabletop
    /// Wide iPad / Stage Manager / macOS viewport (`width >= 960 && height >= 540`):
    /// persistent sidebar + Stage + optional inline right inspector.
    case expanded
}

/// How the right Inspector / Subagent / Diff / File preview surface presents for a layout class.
public enum OrbitInspectorPresentationMode: String, Equatable, Hashable, Sendable {
    /// Presented as a modal sheet on compact screens (outer 5.4" Duo / standard iPhone).
    case sheet
    /// Promoted seamlessly into an inline side-by-side pane on unfolded Duo Book (`626×890` / `890×626`).
    case inlineBookPane
    /// Promoted into the docked right inspector pane on wide iPad / macOS viewports.
    case inlineSplitInspector
}

/// Composer placement rule in `.duoTabletop` posture so the software keyboard never crushes
/// the lower half or traps the input cursor under the crease.
public enum OrbitTabletopComposerPlacement: String, Equatable, Hashable, Sendable {
    /// Standard bottom-docked composer (non-tabletop layouts).
    case standardBottom
    /// Docked cleanly inside the lower half below the horizontal crease (hardware keyboard / idle).
    case lowerHalfDocked
    /// Lifted above the crease onto the upper pane while the software keyboard is active.
    case liftedAboveCrease
}

/// Transition outcome returned when moving between two resolved viewport layouts during
/// outer ↔ inner fold resize or split-view resizing.
public struct OrbitInspectorTransition: Equatable, Hashable, Sendable {
    public let presentation: OrbitInspectorPresentationMode
    public let didChangePresentation: Bool

    public init(presentation: OrbitInspectorPresentationMode, didChangePresentation: Bool) {
        self.presentation = presentation
        self.didChangePresentation = didChangePresentation
    }
}

/// Resolved layout metrics computed deterministically from `OrbitViewportGeometry`.
public struct OrbitResolvedViewportLayout: Equatable, Hashable, Sendable {
    public let layoutClass: OrbitViewportLayoutClass
    public let supportsPersistentSidebar: Bool
    public let supportsInlineInspector: Bool
    public let inspectorPresentation: OrbitInspectorPresentationMode
    public let tabletopComposerPlacement: OrbitTabletopComposerPlacement
    /// Safe horizontal gap to keep clear across a vertical hinge (in points).
    public let verticalHingeClearance: Double
    /// Top half height available above a horizontal crease in `.duoTabletop` (in points).
    public let tabletopUpperPaneHeight: Double?
    /// Effective upper pane height remaining after accounting for `keyboardHeight` when the
    /// software keyboard lifts the composer above the crease in `.duoTabletop`.
    public let tabletopEffectiveUpperPaneHeight: Double?
    /// Bottom half height available below a horizontal crease in `.duoTabletop` (in points).
    public let tabletopLowerPaneHeight: Double?
    /// Horizontal crease height (in points) when in `.duoTabletop`.
    public let horizontalHingeHeight: Double
    /// Extra leading/trailing inset inside the top `64pt` header bar to clear any `.occlusion`
    /// camera cutout (e.g., iPhone Duo inner front camera).
    public let headerLeadingOcclusionInset: Double
    public let headerTrailingOcclusionInset: Double
    /// Ideal sidebar column width when persistent sidebar is shown.
    public let preferredSidebarWidth: Double
    /// Ideal inline inspector width when inline inspector is shown.
    public let preferredInlineInspectorWidth: Double

    public var isCompact: Bool {
        layoutClass == .compactPortrait || layoutClass == .compactLandscape
    }

    public var isDuoFoldable: Bool {
        layoutClass == .duoBook || layoutClass == .duoTabletop
    }

    public var isSplitCapable: Bool {
        supportsPersistentSidebar || supportsInlineInspector
    }
}

public enum OrbitViewportLayoutClassifier {
    /// Threshold constants calibrated for standard iPhone, iPhone Duo (466×678 outer,
    /// 626×890 / 890×626 inner), iPad Split View, and macOS desktop windows.
    public static let minMultiPaneHeight: Double = 540
    public static let minDuoBookWidth: Double = 580
    public static let minExpandedWidth: Double = 960
    public static let headerChromeScanHeight: Double = 64
    public static let hingeMarginPerSide: Double = 8

    public static func classify(_ geometry: OrbitViewportGeometry) -> OrbitResolvedViewportLayout {
        let w = geometry.width
        let h = geometry.height

        let (leadOcclusion, trailOcclusion) = computeHeaderOcclusionInsets(geometry)

        // 1. Short-height guard (`height < minMultiPaneHeight`, i.e. < 540pt):
        // Catches wide-but-short iPhone landscape (e.g. 844×390) and Duo outer landscape (678×466)
        // WITHOUT trapping tall unfolded iPhone Duo landscape (890×626), where UIKit on `.phone`
        // idiom can report `verticalSizeClass == .compact` despite `height == 626 >= 540`!
        if h < minMultiPaneHeight {
            let layoutClass: OrbitViewportLayoutClass =
                (w > h || geometry.verticalSizeClass == .compact) ? .compactLandscape : .compactPortrait
            return OrbitResolvedViewportLayout(
                layoutClass: layoutClass,
                supportsPersistentSidebar: false,
                supportsInlineInspector: false,
                inspectorPresentation: .sheet,
                tabletopComposerPlacement: .standardBottom,
                verticalHingeClearance: 0,
                tabletopUpperPaneHeight: nil,
                tabletopEffectiveUpperPaneHeight: nil,
                tabletopLowerPaneHeight: nil,
                horizontalHingeHeight: 0,
                headerLeadingOcclusionInset: leadOcclusion,
                headerTrailingOcclusionInset: trailOcclusion,
                preferredSidebarWidth: min(max(w * 0.84, 272), 340),
                preferredInlineInspectorWidth: 0
            )
        }

        // 2. Horizontal crease division -> iPhone Duo Tabletop posture.
        if let hDiv = geometry.horizontalDivisionRegion {
            let upperHeight = max(120, hDiv.minY)
            let lowerHeight = max(120, h - hDiv.maxY)
            let composerPlacement: OrbitTabletopComposerPlacement =
                geometry.isSoftwareKeyboardVisible ? .liftedAboveCrease : .lowerHalfDocked
            let effectiveUpperHeight: Double
            if geometry.isSoftwareKeyboardVisible, geometry.keyboardHeight > 0 {
                effectiveUpperHeight = max(120, min(upperHeight, h - geometry.keyboardHeight))
            } else {
                effectiveUpperHeight = upperHeight
            }
            return OrbitResolvedViewportLayout(
                layoutClass: .duoTabletop,
                supportsPersistentSidebar: false,
                supportsInlineInspector: false,
                inspectorPresentation: .sheet,
                tabletopComposerPlacement: composerPlacement,
                verticalHingeClearance: 0,
                tabletopUpperPaneHeight: upperHeight,
                tabletopEffectiveUpperPaneHeight: effectiveUpperHeight,
                tabletopLowerPaneHeight: lowerHeight,
                horizontalHingeHeight: hDiv.height + hingeMarginPerSide * 2,
                headerLeadingOcclusionInset: leadOcclusion,
                headerTrailingOcclusionInset: trailOcclusion,
                preferredSidebarWidth: min(max(w * 0.45, 280), 340),
                preferredInlineInspectorWidth: 0
            )
        }

        // 3. Expanded wide viewport (iPad landscape / large portrait / Stage Manager / macOS).
        if w >= minExpandedWidth {
            let vHinge = geometry.verticalDivisionRegion.map { $0.width + hingeMarginPerSide * 2 } ?? 0
            let sidebarW = min(max(w * 0.24, 256), 320)
            let inspectorW = min(max(w * 0.34, 340), 540)
            return OrbitResolvedViewportLayout(
                layoutClass: .expanded,
                supportsPersistentSidebar: true,
                supportsInlineInspector: true,
                inspectorPresentation: .inlineSplitInspector,
                tabletopComposerPlacement: .standardBottom,
                verticalHingeClearance: vHinge,
                tabletopUpperPaneHeight: nil,
                tabletopEffectiveUpperPaneHeight: nil,
                tabletopLowerPaneHeight: nil,
                horizontalHingeHeight: 0,
                headerLeadingOcclusionInset: leadOcclusion,
                headerTrailingOcclusionInset: trailOcclusion,
                preferredSidebarWidth: sidebarW,
                preferredInlineInspectorWidth: inspectorW
            )
        }

        // 4. Unfolded iPhone Duo Book (e.g., 626×890 portrait or 890×626 landscape, or vertical hinge).
        if w >= minDuoBookWidth {
            let vDiv = geometry.verticalDivisionRegion
            let vHinge = vDiv.map { $0.width + hingeMarginPerSide * 2 } ?? 0
            // When a physical vertical hinge exists, size the inline book pane to align cleanly
            // with the trailing half beyond the crease; otherwise use a balanced 44% book split.
            let inspectorWidth: Double
            if let vDiv {
                inspectorWidth = max(260, w - vDiv.maxX - hingeMarginPerSide)
            } else {
                inspectorWidth = min(max(w * 0.44, 276), 420)
            }
            return OrbitResolvedViewportLayout(
                layoutClass: .duoBook,
                supportsPersistentSidebar: false,
                supportsInlineInspector: true,
                inspectorPresentation: .inlineBookPane,
                tabletopComposerPlacement: .standardBottom,
                verticalHingeClearance: vHinge,
                tabletopUpperPaneHeight: nil,
                tabletopEffectiveUpperPaneHeight: nil,
                tabletopLowerPaneHeight: nil,
                horizontalHingeHeight: 0,
                headerLeadingOcclusionInset: leadOcclusion,
                headerTrailingOcclusionInset: trailOcclusion,
                preferredSidebarWidth: min(max(w * 0.44, 288), 340),
                preferredInlineInspectorWidth: inspectorWidth
            )
        }

        // 5. Compact portrait phone (standard iPhone / outer 5.4" iPhone Duo 466×678).
        return OrbitResolvedViewportLayout(
            layoutClass: .compactPortrait,
            supportsPersistentSidebar: false,
            supportsInlineInspector: false,
            inspectorPresentation: .sheet,
            tabletopComposerPlacement: .standardBottom,
            verticalHingeClearance: 0,
            tabletopUpperPaneHeight: nil,
            tabletopEffectiveUpperPaneHeight: nil,
            tabletopLowerPaneHeight: nil,
            horizontalHingeHeight: 0,
            headerLeadingOcclusionInset: leadOcclusion,
            headerTrailingOcclusionInset: trailOcclusion,
            preferredSidebarWidth: min(max(w * 0.84, 272), 340),
            preferredInlineInspectorWidth: 0
        )
    }

    /// Canonical drawer pan gesture gate: allow edge-opening pan whenever the sidebar is
    /// currently hidden (`!isSidebarVisible`), never solely gated on `!isSplitLayout`!
    public static func shouldAllowDrawerOpenPan(isSidebarVisible: Bool) -> Bool {
        !isSidebarVisible
    }

    /// Determines whether an open inspector should automatically promote between Sheet and Inline
    /// without losing its active tab or scroll state during an outer ↔ inner fold transition.
    public static func resolveInspectorTransition(
        from previous: OrbitResolvedViewportLayout,
        to current: OrbitResolvedViewportLayout,
        hasOpenInspector: Bool
    ) -> OrbitInspectorTransition? {
        guard hasOpenInspector else { return nil }
        return OrbitInspectorTransition(
            presentation: current.inspectorPresentation,
            didChangePresentation: previous.inspectorPresentation != current.inspectorPresentation
        )
    }

    /// Returns a crease-safe grid column count for avatar rosters, quota cards, and media galleries.
    /// When a vertical hinge is present (or on unfolded `.duoBook`), forces an even column count
    /// (`2` or `4`) so cards never straddle the physical fold line.
    public static func recommendedGridColumnCount(
        for layout: OrbitResolvedViewportLayout,
        preferredColumns: Int = 3
    ) -> Int {
        let clamped = max(1, preferredColumns)
        let needsEvenColumns = layout.verticalHingeClearance > 0 || layout.layoutClass == .duoBook
        guard needsEvenColumns else {
            return clamped
        }
        if clamped <= 2 {
            return 2
        }
        return clamped.isMultiple(of: 2) ? clamped : (clamped + 1)
    }

    private static func computeHeaderOcclusionInsets(_ geometry: OrbitViewportGeometry) -> (Double, Double) {
        guard geometry.width > 0 else { return (0, 0) }
        var leading: Double = 0
        var trailing: Double = 0
        for region in geometry.reservedRegions where region.kind == .occlusion {
            // Only occlusions overlapping the top chrome strip need header avoidance.
            guard region.minY < headerChromeScanHeight, region.height > 0, region.width > 0 else {
                continue
            }
            // Ignore centered cutouts (e.g. Dynamic Island in the middle third) — leading/trailing
            // buttons already sit beside them. Pad when the cutout sits near the leading or trailing third.
            if region.maxX <= geometry.width * 0.38 {
                leading = max(leading, region.maxX + 8)
            } else if region.minX >= geometry.width * 0.62 {
                trailing = max(trailing, (geometry.width - region.minX) + 8)
            }
        }
        return (leading, trailing)
    }
}
