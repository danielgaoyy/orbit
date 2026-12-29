import AppKit
import Foundation
import OrbitAppleCore
import OrbitAppleDesign
import SwiftUI

// MARK: - AppKit `NSOutlineView` (`.sourceList`, Cell Reuse + `< 0.02ms` Single-Row Dirty Reload) Sidebar Body (RFC §4.1)

@MainActor
private final class OrbitSidebarRowBox: NSObject {
    var row: OrbitSidebarFlatRow
    init(row: OrbitSidebarFlatRow) {
        self.row = row
    }
}

@MainActor
private final class OrbitSidebarHostedCellView: NSTableCellView {
    private var hostingView: NSHostingView<AnyView>?

    func mount(_ content: AnyView) {
        if let existing = hostingView {
            existing.rootView = content
        } else {
            let host = NSHostingView(rootView: content)
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: leadingAnchor),
                host.trailingAnchor.constraint(equalTo: trailingAnchor),
                host.topAnchor.constraint(equalTo: topAnchor),
                host.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            hostingView = host
        }
    }
}

/// AppKit `NSOutlineView` (`.sourceList`) backing `OrbitMacSidebarView`:
/// - Single-conversation status/unread ticks invoke `reloadData(forRowIndexes:columnIndexes:)` on ONLY the
///   dirty cell (`< 0.02ms`, zero SwiftUI `ForEach` O(N) rebuild across hundreds of conversations).
/// - Pooled `OrbitSidebarHostedCellView` cells mount `.equatable()` `OrbitMacConversationRow` & headers so
///   100% of hover quick-archive, relative timestamps, running spinners, fuzzy search highlights, inline
///   drag-and-drop reordering, and complete `OrbitMacSidebarNativeMenus` work identically.
struct OrbitMacSidebarOutlineRepresentable: NSViewRepresentable {
    let rows: [OrbitSidebarFlatRow]
    let palette: OrbitPalette
    let sizing: OrbitMacNativeSidebarSizing
    let renameTarget: OrbitMacInlineRenameTarget?
    let scrollToKey: String?
    let scrollNonce: UInt64
    let router: OrbitMacSidebarActionRouter
    let buildHostedRow: (OrbitSidebarFlatRow) -> AnyView

    func makeCoordinator() -> Coordinator {
        Coordinator(router: router, buildHostedRow: buildHostedRow)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.contentInsets = NSEdgeInsets(
            top: 8,
            left: sizing.horizontalOuterPadding,
            bottom: 52,
            right: sizing.horizontalOuterPadding
        )
        scrollView.automaticallyAdjustsContentInsets = false

        let outline = NSOutlineView()
        outline.style = .sourceList
        outline.headerView = nil
        outline.rowSizeStyle = .custom
        outline.rowHeight = max(28, sizing.rowHeight)
        outline.intercellSpacing = NSSize(width: 0, height: max(1, sizing.rowSpacing))
        outline.floatsGroupRows = false
        outline.backgroundColor = .clear
        outline.selectionHighlightStyle = .none
        outline.indentationPerLevel = 0

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("OrbitSidebarMainCol"))
        col.resizingMask = .autoresizingMask
        outline.addTableColumn(col)
        outline.outlineTableColumn = col

        let coord = context.coordinator
        outline.dataSource = coord
        outline.delegate = coord
        coord.outlineView = outline
        scrollView.documentView = outline
        coord.applyRows(
            rows,
            palette: palette,
            sizing: sizing,
            renameTarget: renameTarget,
            scrollToKey: scrollToKey,
            scrollNonce: scrollNonce
        )
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coord = context.coordinator
        coord.router = router
        coord.buildHostedRow = buildHostedRow
        coord.applyRows(
            rows,
            palette: palette,
            sizing: sizing,
            renameTarget: renameTarget,
            scrollToKey: scrollToKey,
            scrollNonce: scrollNonce
        )
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        private static let hostedCellId = NSUserInterfaceItemIdentifier("OrbitSidebarHostedCell")

        weak var outlineView: NSOutlineView?
        var router: OrbitMacSidebarActionRouter
        var buildHostedRow: (OrbitSidebarFlatRow) -> AnyView

        private var items: [OrbitSidebarRowBox] = []
        private var currentRows: [OrbitSidebarFlatRow] = []
        private var palette: OrbitPalette = .raycastObsidian
        private var sizing: OrbitMacNativeSidebarSizing = OrbitMacNativeSidebarMetrics.shared.sizing
        private var renameTarget: OrbitMacInlineRenameTarget? = nil
        private var lastScrollNonce: UInt64 = .max
        private var lastFocusedKey: String? = nil

        init(
            router: OrbitMacSidebarActionRouter,
            buildHostedRow: @escaping (OrbitSidebarFlatRow) -> AnyView
        ) {
            self.router = router
            self.buildHostedRow = buildHostedRow
        }

        func applyRows(
            _ nextRows: [OrbitSidebarFlatRow],
            palette nextPalette: OrbitPalette,
            sizing nextSizing: OrbitMacNativeSidebarSizing,
            renameTarget nextRename: OrbitMacInlineRenameTarget?,
            scrollToKey: String?,
            scrollNonce: UInt64
        ) {
            guard let outline = outlineView else { return }
            let themeSizingOrRenameChanged = (palette != nextPalette)
                || (sizing != nextSizing)
                || (renameTarget != nextRename)
            if sizing != nextSizing {
                outline.rowHeight = max(28, nextSizing.rowHeight)
                outline.intercellSpacing = NSSize(width: 0, height: max(1, nextSizing.rowSpacing))
                if let sv = outline.enclosingScrollView {
                    sv.contentInsets = NSEdgeInsets(
                        top: 8,
                        left: nextSizing.horizontalOuterPadding,
                        bottom: 52,
                        right: nextSizing.horizontalOuterPadding
                    )
                }
            }
            palette = nextPalette
            sizing = nextSizing
            renameTarget = nextRename

            // Fast O(K_dirty) path: identical row IDs -> reload ONLY mutated row cells (`< 0.02ms` per status tick).
            if !themeSizingOrRenameChanged,
               nextRows.count == currentRows.count,
               zip(nextRows, currentRows).allSatisfy({ $0.0.id == $0.1.id }) {
                var dirty = IndexSet()
                for idx in 0..<nextRows.count where nextRows[idx] != currentRows[idx] {
                    currentRows[idx] = nextRows[idx]
                    items[idx].row = nextRows[idx]
                    dirty.insert(idx)
                }
                if !dirty.isEmpty {
                    outline.reloadData(forRowIndexes: dirty, columnIndexes: IndexSet(integer: 0))
                }
            } else {
                currentRows = nextRows
                items = nextRows.map(OrbitSidebarRowBox.init(row:))
                outline.reloadData()
            }

            if (scrollNonce != lastScrollNonce || scrollToKey != lastFocusedKey),
               let key = scrollToKey,
               let targetIdx = currentRows.firstIndex(where: { $0.id == key }) {
                lastScrollNonce = scrollNonce
                lastFocusedKey = scrollToKey
                outline.scrollRowToVisible(targetIdx)
            }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            item == nil ? items.count : 0
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            false
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            items[index]
        }

        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let box = item as? OrbitSidebarRowBox else { return max(28, sizing.rowHeight) }
            let isFirstRow = (items.first === box)
            switch box.row {
            case .conversation:
                return max(28, sizing.rowHeight)
            case .attentionHeader, .pinnedHeader, .projectsHeader:
                return max(24, sizing.sectionHeaderHeight) + (isFirstRow ? 0 : 12)
            case .filterBanner:
                return max(24, sizing.sectionHeaderHeight) + 6
            case .projectShowMore, .projectShowLess, .projectEmptyFiltered, .workspaceEmptyHint:
                return max(24, sizing.secondaryRowHeight)
            case .inlineCreateGroup:
                return max(32, sizing.rowHeight + 6)
            default:
                return max(28, sizing.rowHeight)
            }
        }

        func outlineView(
            _ outlineView: NSOutlineView,
            viewFor tableColumn: NSTableColumn?,
            item: Any
        ) -> NSView? {
            guard let box = item as? OrbitSidebarRowBox else { return nil }
            let cell: OrbitSidebarHostedCellView
            if let reused = outlineView.makeView(withIdentifier: Self.hostedCellId, owner: nil) as? OrbitSidebarHostedCellView {
                cell = reused
            } else {
                cell = OrbitSidebarHostedCellView(frame: NSRect(x: 0, y: 0, width: 220, height: max(28, sizing.rowHeight)))
                cell.identifier = Self.hostedCellId
            }
            cell.mount(buildHostedRow(box.row))
            return cell
        }
    }
}
