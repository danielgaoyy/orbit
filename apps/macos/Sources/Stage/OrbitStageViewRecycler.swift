import AppKit
import Foundation

// MARK: - AppKit Stage Interactive Subview Recycler & Virtual VoiceOver Tree (RFC §4.1)

/// Adopted by interactive Stage accessory views (approvals, questions, expanded step groups, inline
/// media controls) so `OrbitStageViewRecycler` pins active/expanded views and never recycles them
/// mid-interaction.
@MainActor
public protocol OrbitStageFocusPinnableView: AnyObject {
    var isOrbitInteractionPinned: Bool { get }
}

/// Reusable AppKit subview pool for `OrbitStageDocumentView` interactive cards with strict
/// **First-Responder & Expanded-State Focus Protection** (RFC §4.1).
@MainActor
public final class OrbitStageViewRecycler {
    public struct ActiveEntry {
        public let reuseIdentifier: String
        public let view: NSView
    }

    private let maxPooledPerIdentifier: Int
    private var activeViewsByBlockKey: [String: ActiveEntry] = [:]
    private var reusePoolByIdentifier: [String: [NSView]] = [:]

    public init(maxPooledPerIdentifier: Int = 24) {
        self.maxPooledPerIdentifier = max(4, maxPooledPerIdentifier)
    }

    public var activeCount: Int {
        activeViewsByBlockKey.count
    }

    public var pooledCount: Int {
        reusePoolByIdentifier.values.reduce(0) { $0 + $1.count }
    }

    /// Returns an existing mounted subview for `blockKey`, pops a recycled subview matching
    /// `reuseIdentifier`, or creates a fresh view via `make`.
    public func acquire<V: NSView>(
        blockKey: String,
        reuseIdentifier: String,
        in parent: NSView,
        make: () -> V
    ) -> V {
        if let existing = activeViewsByBlockKey[blockKey],
           existing.reuseIdentifier == reuseIdentifier,
           let typed = existing.view as? V {
            if typed.superview !== parent {
                parent.addSubview(typed)
            }
            typed.isHidden = false
            return typed
        }

        // If `blockKey` previously mounted a different view kind, recycle the old one if unpinned.
        if let mismatched = activeViewsByBlockKey.removeValue(forKey: blockKey) {
            parkOrDetach(mismatched)
        }

        if var bucket = reusePoolByIdentifier[reuseIdentifier], !bucket.isEmpty {
            while let candidate = bucket.popLast() {
                if let typed = candidate as? V {
                    reusePoolByIdentifier[reuseIdentifier] = bucket
                    if typed.superview !== parent {
                        parent.addSubview(typed)
                    }
                    typed.isHidden = false
                    activeViewsByBlockKey[blockKey] = ActiveEntry(reuseIdentifier: reuseIdentifier, view: typed)
                    return typed
                }
            }
            reusePoolByIdentifier[reuseIdentifier] = bucket
        }

        let created = make()
        parent.addSubview(created)
        created.isHidden = false
        activeViewsByBlockKey[blockKey] = ActiveEntry(reuseIdentifier: reuseIdentifier, view: created)
        return created
    }

    /// Recycles off-screen interactive subviews NOT in `visibleBlockKeys`, EXCEPT views currently
    /// holding keyboard First Responder or reporting `isOrbitInteractionPinned == true`.
    public func recycleOffscreen(keepingVisibleKeys visibleBlockKeys: Set<String>) {
        guard !activeViewsByBlockKey.isEmpty else { return }
        var keysToRecycle: [String] = []
        for (key, entry) in activeViewsByBlockKey where !visibleBlockKeys.contains(key) {
            if Self.isViewFocusPinned(entry.view) {
                continue
            }
            keysToRecycle.append(key)
        }
        for key in keysToRecycle {
            if let removed = activeViewsByBlockKey.removeValue(forKey: key) {
                parkOrDetach(removed)
            }
        }
    }

    /// Returns all currently mounted visible interactive subviews sorted top-to-bottom (`minY`)
    /// so `OrbitStageDocumentView` can wire a deterministic Tab `nextKeyView` chain.
    public func orderedMountedViews() -> [NSView] {
        activeViewsByBlockKey.values
            .map(\.view)
            .filter { !$0.isHidden && $0.superview != nil }
            .sorted { a, b in
                if abs(a.frame.minY - b.frame.minY) > 0.5 {
                    return a.frame.minY < b.frame.minY
                }
                return a.frame.minX < b.frame.minX
            }
    }

    public func purgePool() {
        for views in reusePoolByIdentifier.values {
            for view in views {
                view.removeFromSuperview()
            }
        }
        reusePoolByIdentifier.removeAll()
    }

    public func removeAll() {
        for entry in activeViewsByBlockKey.values {
            entry.view.removeFromSuperview()
        }
        activeViewsByBlockKey.removeAll()
        purgePool()
    }

    public static func isViewFocusPinned(_ view: NSView) -> Bool {
        if let pinnable = view as? OrbitStageFocusPinnableView, pinnable.isOrbitInteractionPinned {
            return true
        }
        if let responderView = view.window?.firstResponder as? NSView,
           (responderView === view || responderView.isDescendant(of: view)) {
            return true
        }
        return false
    }

    private func parkOrDetach(_ entry: ActiveEntry) {
        entry.view.isHidden = true
        var bucket = reusePoolByIdentifier[entry.reuseIdentifier] ?? []
        if bucket.count < maxPooledPerIdentifier {
            bucket.append(entry.view)
            reusePoolByIdentifier[entry.reuseIdentifier] = bucket
        } else {
            entry.view.removeFromSuperview()
        }
    }
}

/// Lightweight virtual VoiceOver element representing a CoreText block inside `OrbitStageDocumentView`.
@MainActor
public final class OrbitStageBlockAccessibilityElement: NSAccessibilityElement {
    public let blockKey: String
    private weak var ownerView: OrbitStageDocumentView?

    public init(
        blockKey: String,
        role: NSAccessibility.Role,
        roleDescription: String,
        valueText: String,
        frameInParent: NSRect,
        owner: OrbitStageDocumentView
    ) {
        self.blockKey = blockKey
        self.ownerView = owner
        super.init()
        setAccessibilityParent(owner)
        setAccessibilityRole(role)
        setAccessibilityRoleDescription(roleDescription)
        setAccessibilityValue(valueText)
        setAccessibilityLabel(valueText)
        setAccessibilityFrameInParentSpace(frameInParent)
    }

    public override func accessibilityFrame() -> NSRect {
        guard let owner = ownerView, let win = owner.window else {
            return super.accessibilityFrame()
        }
        let inParent = accessibilityFrameInParentSpace()
        let inWindow = owner.convert(inParent, to: nil)
        return win.convertToScreen(inWindow)
    }

    public override func accessibilityPerformShowMenu() -> Bool {
        ownerView != nil
    }
}
