import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Native Math Block View (Display & Inline)

struct OrbitMacMathBlockView: View, Equatable {
    let latex: String
    let isDisplay: Bool
    let fontSize: CGFloat
    let palette: OrbitPalette
    let mathMl: String?
    let unicodeFallback: String?
    let isStreaming: Bool

    private struct TaggedRenderedMath {
        let latex: String
        let isDark: Bool
        let isDisplay: Bool
        let math: OrbitMathLatexRenderer.RenderedMath
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var taggedRendered: TaggedRenderedMath?
    @State private var isHovered: Bool = false

    static func == (lhs: OrbitMacMathBlockView, rhs: OrbitMacMathBlockView) -> Bool {
        lhs.isDisplay == rhs.isDisplay
            && lhs.isStreaming == rhs.isStreaming
            && lhs.fontSize == rhs.fontSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.latex == rhs.latex
            && lhs.mathMl == rhs.mathMl
            && lhs.unicodeFallback == rhs.unicodeFallback
    }

    init(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        palette: OrbitPalette,
        mathMl: String? = nil,
        unicodeFallback: String? = nil,
        isStreaming: Bool = false
    ) {
        self.latex = latex
        self.isDisplay = isDisplay
        self.fontSize = fontSize
        self.palette = palette
        self.mathMl = mathMl
        self.unicodeFallback = unicodeFallback
        self.isStreaming = isStreaming
    }

    private var targetRenderFontSize: CGFloat {
        isDisplay ? (fontSize * 1.15).rounded() : fontSize.rounded()
    }

    /// Strictly validates `(latex, isDark, isDisplay)` on `@State` so dark-mode white-ink math
    /// bitmaps never appear in light mode (or vice versa) and stale equations never linger.
    private var cachedHit: OrbitMathLatexRenderer.RenderedMath? {
        if let hit = OrbitMathLatexRenderer.shared.peekCached(
            latex: latex,
            isDisplay: isDisplay,
            isDark: palette.isDark,
            fontSize: targetRenderFontSize
        ) {
            return hit
        }
        guard let tagged = taggedRendered,
              tagged.isDark == palette.isDark,
              tagged.isDisplay == isDisplay,
              tagged.latex == latex else {
            return nil
        }
        return tagged.math
    }

    private var instantFallbackText: String {
        if let fallback = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return fallback
        }
        let converted = OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
        return converted.isEmpty ? latex : converted
    }

    private var taskKey: String {
        "\(latex.hashValue):\(latex.utf8.count):\(isDisplay ? 1 : 0):\(palette.isDark ? 1 : 0):\(Int((fontSize * 10).rounded())):\(isStreaming ? 1 : 0)"
    }

    var body: some View {
        Group {
            if isDisplay {
                displayCard
            } else {
                inlineView
            }
        }
        .task(id: taskKey) {
            let targetSize = targetRenderFontSize
            let currentIsDark = palette.isDark
            let currentLatex = latex
            if let hit = OrbitMathLatexRenderer.shared.cached(
                latex: currentLatex,
                isDisplay: isDisplay,
                isDark: currentIsDark,
                fontSize: targetSize
            ) {
                taggedRendered = TaggedRenderedMath(
                    latex: currentLatex,
                    isDark: currentIsDark,
                    isDisplay: isDisplay,
                    math: hit
                )
                return
            }
            if let tagged = taggedRendered,
               tagged.isDark != currentIsDark || tagged.isDisplay != isDisplay || tagged.latex != currentLatex {
                taggedRendered = nil
            }
            if isStreaming {
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            let result = await OrbitMathLatexRenderer.shared.render(
                latex: currentLatex,
                mathMl: mathMl,
                isDisplay: isDisplay,
                isDark: currentIsDark,
                fontSize: targetSize
            )
            guard !Task.isCancelled else { return }
            if let result {
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    taggedRendered = TaggedRenderedMath(
                        latex: currentLatex,
                        isDark: currentIsDark,
                        isDisplay: isDisplay,
                        math: result
                    )
                }
            } else {
                taggedRendered = nil
            }
        }
    }

    private var displayCard: some View {
        let fallbackDisplaySize = max(13, (fontSize * 1.12).rounded())
        return ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if let hit = cachedHit {
                        Image(nsImage: hit.image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: hit.logicalSize.width, height: hit.logicalSize.height)
                    } else {
                        Text(instantFallbackText)
                            .font(.system(size: fallbackDisplaySize, design: .serif).italic())
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .center)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .frame(maxWidth: .infinity)

            OrbitMacStageCopyButton(text: latex, label: OrbitL10n.tr("Copy LaTeX"), showTextLabel: true)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(palette.elevated.opacity(0.92), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(7)
                .opacity(isHovered ? 1.0 : 0.0)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(latex)
    }

    private var inlineView: some View {
        Group {
            if let hit = cachedHit {
                Image(nsImage: hit.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: hit.logicalSize.width, height: hit.logicalSize.height)
            } else {
                Text(instantFallbackText)
                    .font(.system(size: fontSize.rounded(), design: .serif).italic())
                    .foregroundStyle(palette.fgPrimary)
            }
        }
        .help(latex)
    }
}
