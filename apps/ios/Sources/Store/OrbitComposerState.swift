import Foundation
import SwiftUI

/// Isolated high-frequency observable state for the active composer input & attachments.
/// Separating keystroke, cursor, focus/blur, and draft mutations from `OrbitIosStore`
/// prevents every keystroke or keyboard transition from invalidating the transcript stage,
/// fleet sidebar, and shell containers.
@MainActor
public final class OrbitComposerState: ObservableObject {
    @Published public var text: String = "" {
        didSet {
            if oldValue != text {
                onDraftMutated?()
            }
        }
    }
    @Published public var slashDirective: OrbitSlashDirective? = nil {
        didSet {
            if oldValue != slashDirective {
                onDraftMutated?()
            }
        }
    }
    @Published public var attachedContexts: [ComposerContextItem] = [] {
        didSet {
            if oldValue != attachedContexts {
                onDraftMutated?()
            }
        }
    }
    @Published public var registeredInlineMentions: [InlineMentionRegistration] = []
    @Published public var quotedDiffSnippets: [QuotedDiffSnippet] = [] {
        didSet {
            if oldValue != quotedDiffSnippets {
                onDraftMutated?()
            }
        }
    }
    @Published public var focusNonce: Int = 0
    @Published public var blurNonce: Int = 0
    @Published public var busySubmitMode: OrbitBusySubmitMode = .queue
    public var isFocused: Bool = false

    var onDraftMutated: (() -> Void)?

    public init() {}

    public func requestFocus() {
        focusNonce &+= 1
    }

    public func requestBlur() {
        blurNonce &+= 1
    }
}
