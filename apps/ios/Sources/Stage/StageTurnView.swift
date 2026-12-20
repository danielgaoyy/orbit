import SwiftUI
import UIKit

let liveStepAutoCollapseThreshold = 5
let liveStepVisibleTailCount = 3

func orbitDisclosureTransition(reduceMotion: Bool) -> AnyTransition {
    .orbitDisclosure(reduceMotion: reduceMotion)
}

final class StageTurnRenderCacheEvictor {
    static let shared = StageTurnRenderCacheEvictor()

    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Self.evictAll()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    static func install() {
        _ = shared
    }

    static func evictAll() {
        ThinkingRenderCache.attributedStrings.removeAllObjects()
        UserPromptRenderCache.presentations.removeAllObjects()
        UserPromptRenderCache.attributedStrings.removeAllObjects()
        AgentMessageMarkdownCache.blocks.removeAllObjects()
        TurnNoticeRenderCache.attributedStrings.removeAllObjects()
        PersonalAgentReportRenderCache.details.removeAllObjects()
    }
}

func evictStageTurnRenderCaches() {
    StageTurnRenderCacheEvictor.evictAll()
}

enum ThinkingRenderCache {
    static let attributedStrings: NSCache<NSString, NSAttributedString> = {
        StageTurnRenderCacheEvictor.install()
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func cacheKey(
        for cleanBody: String,
        isDark: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> String {
        "th:\(isDark ? 1 : 0):\(dynamicTypeSize):\(cleanBody.utf8.count):\(cleanBody.hashValue):\(cleanBody.prefix(16)):\(cleanBody.suffix(12))"
    }

    static func contentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
        switch dynamicTypeSize {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }

    static func attributedString(
        for cleanBody: String,
        isDark: Bool,
        dynamicTypeSize: DynamicTypeSize,
        foregroundColor: UIColor
    ) -> NSAttributedString {
        let key = cacheKey(for: cleanBody, isDark: isDark, dynamicTypeSize: dynamicTypeSize) as NSString
        if let cached = attributedStrings.object(forKey: key), cached.string == cleanBody {
            return cached
        }
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory(for: dynamicTypeSize))
        let scaledFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            maximumPointSize: 22,
            compatibleWith: traits
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.metaLineSpacing
        let built = NSAttributedString(
            string: cleanBody,
            attributes: [
                .font: scaledFont,
                .foregroundColor: foregroundColor,
                .paragraphStyle: paragraph
            ]
        )
        attributedStrings.setObject(built, forKey: key, cost: max(64, built.length * 2))
        return built
    }
}

func orbitCollapseWhitespace(_ text: String) -> String {
    var result = String()
    result.reserveCapacity(min(text.utf8.count, 180))
    var inWhitespace = false
    for scalar in text.unicodeScalars {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
            if !inWhitespace {
                result.append(" ")
                inWhitespace = true
            }
        } else {
            result.unicodeScalars.append(scalar)
            inWhitespace = false
        }
    }
    return result.trimmingCharacters(in: .whitespaces)
}

/// Scans only the first `limit` lines into allocated `String`s while counting the total lines
/// in a single pass, avoiding large discarded arrays for verbose shell outputs and unified diffs.
func orbitPrefixLines(_ text: String, limit: Int) -> (lines: [String], totalCount: Int) {
    guard !text.isEmpty else { return ([], 0) }
    var lines: [String] = []
    lines.reserveCapacity(min(max(limit, 0), 32))
    var totalCount = 0
    var lineStart = text.startIndex
    var idx = text.startIndex
    while idx < text.endIndex {
        let ch = text[idx]
        if ch == "\n" || ch == "\r\n" || ch == "\r" {
            if lines.count < limit {
                lines.append(String(text[lineStart..<idx]))
            }
            totalCount += 1
            idx = text.index(after: idx)
            lineStart = idx
        } else {
            idx = text.index(after: idx)
        }
    }
    if lines.count < limit {
        lines.append(String(text[lineStart..<text.endIndex]))
    }
    totalCount += 1
    return (lines, totalCount)
}

func orbitExceedsLineLimit(_ text: String, maxLines: Int) -> Bool {
    guard maxLines >= 0 else { return true }
    var lines = 1
    for ch in text {
        if ch == "\n" || ch == "\r\n" || ch == "\r" {
            lines += 1
            if lines > maxLines {
                return true
            }
        }
    }
    return false
}

private struct OrbitWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private struct OrbitContentWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

enum OrbitOverflowFadeEdge {
    case leading
    case trailing
}

/// Horizontal `ScrollView` with subtle edge overflow fade when content exceeds the viewport
/// and optional full-viewport `minWidth` so short diff line backgrounds span edge-to-edge.
/// Uses a native `UIScrollView` so `DrawerEdgePanBridge.Coordinator` arbitrates drawer swipes systemically.
struct OrbitHorizontalOverflowScrollView<Content: View>: View {
    var stretchesToViewport: Bool = false
    var fadeEdge: OrbitOverflowFadeEdge = .trailing
    @ViewBuilder let content: () -> Content

    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    private var hasHorizontalOverflow: Bool {
        viewportWidth > 0 && contentWidth > viewportWidth + 2
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitContentWidthPreferenceKey.self, value: geo.size.width)
                    }
                )
                .frame(minWidth: stretchesToViewport && viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: OrbitWidthPreferenceKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(OrbitWidthPreferenceKey.self) { next in
            if abs(next - viewportWidth) > 0.5 {
                viewportWidth = next
            }
        }
        .onPreferenceChange(OrbitContentWidthPreferenceKey.self) { next in
            if abs(next - contentWidth) > 0.5 {
                contentWidth = next
            }
        }
        .transformPreference(OrbitWidthPreferenceKey.self) { $0 = 0 }
        .transformPreference(OrbitContentWidthPreferenceKey.self) { $0 = 0 }
        .mask {
            if hasHorizontalOverflow {
                HStack(spacing: 0) {
                    if fadeEdge == .leading {
                        LinearGradient(
                            colors: [Color.black.opacity(0.24), Color.black],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 16)
                        Color.black
                    } else {
                        Color.black
                        LinearGradient(
                            colors: [Color.black, Color.black.opacity(0.24)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 16)
                    }
                }
            } else {
                Color.black
            }
        }
    }
}

var orbitPromptStripOverflowFadeEdge: OrbitOverflowFadeEdge {
    if #available(iOS 17.0, *) {
        return .leading
    }
    return .trailing
}

extension View {
    @ViewBuilder
    func orbitDefaultTrailingScrollAnchor() -> some View {
        if #available(iOS 17.0, *) {
            self.defaultScrollAnchor(.trailing)
        } else {
            self
        }
    }
}

struct StageDelegatedPromptContext: Equatable, Sendable {
    let isProviderSubagent: Bool
    let parentHostId: String?
    let parentAgentId: String?
    let parentTitle: String?

    static let none = StageDelegatedPromptContext(
        isProviderSubagent: false,
        parentHostId: nil,
        parentAgentId: nil,
        parentTitle: nil
    )
}

extension FfiAgentMessageDeliveryStatus {
    var logicKind: OrbitAgentMessageDeliveryStatusKind {
        switch self {
        case .queued: return .queued
        case .dispatched: return .dispatched
        case .settled: return .settled
        case .dropped: return .dropped
        }
    }
}
