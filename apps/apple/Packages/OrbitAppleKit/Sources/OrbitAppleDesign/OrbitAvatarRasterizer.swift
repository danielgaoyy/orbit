import CoreGraphics
import SwiftUI

// MARK: - Pure CoreGraphics Avatar Rasterizer (Zero UIKit/AppKit Dependency)

/// Shared high-DPI `CGImage` avatar rasterizer & cache backed by `NSCache`, usable identically
/// on iOS, iPadOS, iPhone Duo, and macOS without reparsing SVG paths on scroll.
public final class OrbitAvatarRasterizer: @unchecked Sendable {
    public static let shared = OrbitAvatarRasterizer()

    private let pathLock = NSLock()
    private var pathsByAssetId: [String: [CGPath]] = [:]
    private let bitmaps: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private init() {}

    public func cachedPaths(for asset: OrbitSubagentAvatarAsset) -> [CGPath] {
        pathLock.lock()
        defer { pathLock.unlock() }
        if let cached = pathsByAssetId[asset.id] { return cached }
        let parsed = asset.layers.map { OrbitSvgPathBuilder.cgPath(from: $0.pathData).cgPath }
        pathsByAssetId[asset.id] = parsed
        return parsed
    }

    /// Renders (or returns from cache) a top-down Retina `CGImage` for `asset`.
    public func cgImage(
        for asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat = 2.0,
        isDark: Bool
    ) -> CGImage? {
        let safeScale = max(displayScale, 1.0)
        let pixels = max(1, Int((max(size, 1.0) * safeScale).rounded()))
        let key = "\(asset.id):\(pixels):\(isDark ? 1 : 0)" as NSString
        if let cached = bitmaps.object(forKey: key) {
            return cached
        }

        let colorSpace = OrbitCGColor.sRGBSpace
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cg = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: pixels * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Flip to top-down SVG coordinates (64×64 viewBox).
        cg.translateBy(x: 0, y: CGFloat(pixels))
        cg.scaleBy(x: 1, y: -1)
        let scale = CGFloat(pixels) / 64.0
        cg.scaleBy(x: scale, y: scale)

        // Pre-clip to circle inside CoreGraphics so the cached CGImage already has anti-aliased
        // transparent corners — eliminating runtime `.clipShape(Circle())` offscreen GPU passes!
        cg.addEllipse(in: CGRect(x: 0, y: 0, width: 64, height: 64))
        cg.clip()

        cg.setFillColor(OrbitCGColor.fromHex(isDark ? asset.darkBgHex : asset.lightBgHex))
        cg.fill(CGRect(x: 0, y: 0, width: 64, height: 64))

        let layerPaths = cachedPaths(for: asset)
        for (layer, path) in zip(asset.layers, layerPaths) {
            cg.setFillColor(OrbitCGColor.fromHex(layer.fillHex, alphaOverride: CGFloat(layer.opacity)))
            cg.addPath(path)
            cg.fillPath()
        }

        guard let rendered = cg.makeImage() else { return nil }
        bitmaps.setObject(rendered, forKey: key, cost: pixels * pixels * 4)
        return rendered
    }
}

/// Cross-platform cached subagent avatar SwiftUI view backed by `OrbitAvatarRasterizer` (`CGImage`).
public struct CachedSubagentAvatarView: View {
    public let seed: String
    public var size: CGFloat
    public var assetOverride: OrbitSubagentAvatarAsset?
    public var statusDotColor: Color?
    public var accessibilityLabelText: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale

    public init(
        seed: String,
        size: CGFloat = 24,
        assetOverride: OrbitSubagentAvatarAsset? = nil,
        statusDotColor: Color? = nil,
        accessibilityLabelText: String? = nil
    ) {
        self.seed = seed
        self.size = size
        self.assetOverride = assetOverride
        self.statusDotColor = statusDotColor
        self.accessibilityLabelText = accessibilityLabelText
    }

    public var body: some View {
        let asset = assetOverride ?? OrbitSubagentAvatarRoster.asset(forSeed: seed)
        let safeScale = max(displayScale, 1.0)
        let avatar = ZStack(alignment: .bottomTrailing) {
            if let cgImage = OrbitAvatarRasterizer.shared.cgImage(
                for: asset,
                size: size,
                displayScale: safeScale,
                isDark: palette.isDark
            ) {
                Image(decorative: cgImage, scale: safeScale)
                    .resizable()
                    .frame(width: size, height: size)
                    .overlay(Circle().stroke(palette.hairline, lineWidth: 0.75))
            } else {
                OrbitSubagentAvatarView(
                    seed: seed,
                    size: size,
                    assetOverride: asset,
                    statusDotColor: nil
                )
            }

            if let statusDotColor {
                let dotSize = max(7, size * 0.34)
                Circle()
                    .fill(statusDotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(Circle().stroke(palette.canvas, lineWidth: 1.25))
            }
        }
        .frame(width: size, height: size)

        if let label = accessibilityLabelText?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            avatar
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            avatar
                .accessibilityHidden(true)
        }
    }
}
