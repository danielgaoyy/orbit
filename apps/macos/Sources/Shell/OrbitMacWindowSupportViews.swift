import AppKit
import Observation
import SwiftUI

// MARK: - Multi-Window Sheet Ownership & Non-Interactive Overlay Hosting Views

@MainActor
@Observable
final class OrbitMacWindowSheetHostState {
    @ObservationIgnored let hostToken = UUID()
    var isActiveHost: Bool = false

    @ObservationIgnored private static var slotOwners: [String: UUID] = [:]

    func claimSlotIfAvailable(_ slot: String) -> Bool {
        if let owner = Self.slotOwners[slot] {
            return owner == hostToken
        }
        guard isActiveHost else { return false }
        Self.slotOwners[slot] = hostToken
        return true
    }

    func ownsSlot(_ slot: String) -> Bool {
        Self.slotOwners[slot] == hostToken
    }

    func releaseSlot(_ slot: String) {
        if Self.slotOwners[slot] == hostToken {
            Self.slotOwners.removeValue(forKey: slot)
        }
    }

    func releaseAllSlots() {
        Self.slotOwners = Self.slotOwners.filter { $0.value != hostToken }
    }
}

final class OrbitNonInteractiveOverlayHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

final class OrbitAutoPassThroughHostingView<Content: View>: NSHostingView<Content> {
    var isInteractive: () -> Bool = { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive(), bounds.height > 1, bounds.width > 1 else {
            return nil
        }
        return super.hitTest(point)
    }
}
