import CoreGraphics
import SwiftUI

// MARK: - Pre-Rasterized Transparent Layer Sprites (For GPU 2.5D Rig Compositing)

/// Pre-rasterized transparent `CGImage` sprites for each semantic SVG group of a subagent portrait,
/// plus the normalized top-down eye center (`fill-box center`) for eye-blink scaling.
///
/// Theme-independent (the backdrop fill is rendered by the host `CALayer`), so light/dark switches
/// never invalidate cached sprite textures.
public struct OrbitAvatarLayerSprites: @unchecked Sendable {
    public let back: CGImage?
    public let head: CGImage?
    public let face: CGImage?
    public let eyes: CGImage?
    /// Normalized `(x, y)` in top-down `[0, 1] × [0, 1]` SVG coordinates (`transform-box: fill-box; transform-origin: center`).
    public let eyesCenterTopDown: CGPoint
    public let pixelSize: Int

    public init(
        back: CGImage?,
        head: CGImage?,
        face: CGImage?,
        eyes: CGImage?,
        eyesCenterTopDown: CGPoint,
        pixelSize: Int
    ) {
        self.back = back
        self.head = head
        self.face = face
        self.eyes = eyes
        self.eyesCenterTopDown = eyesCenterTopDown
        self.pixelSize = pixelSize
    }
}

private final class OrbitAvatarLayerSpritesBox: @unchecked Sendable {
    let sprites: OrbitAvatarLayerSprites
    init(_ sprites: OrbitAvatarLayerSprites) {
        self.sprites = sprites
    }
}

// MARK: - Pure CoreGraphics Avatar Rasterizer (Zero UIKit/AppKit Dependency)

/// Shared high-DPI `CGImage` avatar rasterizer & cache backed by `NSCache`, usable identically
/// on iOS, iPadOS, iPhone Duo, and macOS without reparsing SVG paths on scroll.
public final class OrbitAvatarRasterizer: @unchecked Sendable {
    public static let shared = OrbitAvatarRasterizer()

    private let pathLock = NSLock()
    private var pathsByAssetId: [String: [CGPath]] = [:]
    private var eyesCenterByAssetId: [String: CGPoint] = [:]
    private let bitmaps: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()
    private let spriteCache: NSCache<NSString, OrbitAvatarLayerSpritesBox> = {
        let cache = NSCache<NSString, OrbitAvatarLayerSpritesBox>()
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    private init() {}

    /// Purges all cached avatar bitmaps, 2.5D layer sprites, and compiled SVG paths.
    public func purgeCache() {
        bitmaps.removeAllObjects()
        spriteCache.removeAllObjects()
        pathLock.lock()
        pathsByAssetId.removeAll(keepingCapacity: false)
        eyesCenterByAssetId.removeAll(keepingCapacity: false)
        pathLock.unlock()
    }

    public func cachedPaths(for asset: OrbitSubagentAvatarAsset) -> [CGPath] {
        pathLock.lock()
        defer { pathLock.unlock() }
        if let cached = pathsByAssetId[asset.id] { return cached }
        let parsed = asset.layers.map { OrbitSvgPathCompiler.compile($0.pathData) }
        pathsByAssetId[asset.id] = parsed
        return parsed
    }

    /// Returns the normalized top-down `(x, y)` center of the `.eyes` layer paths in `64×64` SVG space.
    public func eyesCenterTopDown(for asset: OrbitSubagentAvatarAsset) -> CGPoint {
        pathLock.lock()
        if let cached = eyesCenterByAssetId[asset.id] {
            pathLock.unlock()
            return cached
        }
        pathLock.unlock()

        let paths = cachedPaths(for: asset)
        var union = CGRect.null
        for (layer, path) in zip(asset.layers, paths) where layer.group == .eyes {
            let box = path.boundingBoxOfPath
            if !box.isNull && !box.isEmpty {
                union = union.isNull ? box : union.union(box)
            }
        }
        let center: CGPoint
        if union.isNull || union.isEmpty {
            center = CGPoint(x: 0.5, y: 35.0 / 64.0)
        } else {
            center = CGPoint(
                x: min(max(union.midX / 64.0, 0.0), 1.0),
                y: min(max(union.midY / 64.0, 0.0), 1.0)
            )
        }

        pathLock.lock()
        eyesCenterByAssetId[asset.id] = center
        pathLock.unlock()
        return center
    }

    /// Renders (or returns from cache) a top-down Retina `CGImage` for `asset` (static single-blit fast path).
    public func cgImage(
        for asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat = 2.0,
        isDark: Bool
    ) -> CGImage? {
        OrbitDesignCacheManager.ensureRegistered()
        let pixels = OrbitRasterPixelClamp.clampedPixels(size: size, displayScale: displayScale, defaultSize: 24)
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

    /// Renders (or returns from cache) the 4 transparent unclipped Retina `CGImage` layer sprites
    /// (`back`, `head`, `face`, `eyes`) used by the GPU `CAKeyframeAnimation` rig on active avatars.
    public func layerSprites(
        for asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat = 2.0
    ) -> OrbitAvatarLayerSprites {
        OrbitDesignCacheManager.ensureRegistered()
        let pixels = OrbitRasterPixelClamp.clampedPixels(size: size, displayScale: displayScale, defaultSize: 24)
        let key = "\(asset.id):\(pixels)" as NSString
        if let cached = spriteCache.object(forKey: key) {
            return cached.sprites
        }

        let layerPaths = cachedPaths(for: asset)
        let back = renderGroup(.back, asset: asset, paths: layerPaths, pixels: pixels)
        let head = renderGroup(.head, asset: asset, paths: layerPaths, pixels: pixels)
        let face = renderGroup(.face, asset: asset, paths: layerPaths, pixels: pixels)
        let eyes = renderGroup(.eyes, asset: asset, paths: layerPaths, pixels: pixels)
        let eyesCenter = eyesCenterTopDown(for: asset)

        let sprites = OrbitAvatarLayerSprites(
            back: back,
            head: head,
            face: face,
            eyes: eyes,
            eyesCenterTopDown: eyesCenter,
            pixelSize: pixels
        )
        let nonNilLayers = [back, head, face, eyes].compactMap { $0 }.count
        let cost = max(1, nonNilLayers) * pixels * pixels * 4
        spriteCache.setObject(OrbitAvatarLayerSpritesBox(sprites), forKey: key, cost: cost)
        return sprites
    }

    private func renderGroup(
        _ group: OrbitAvatarLayerGroup,
        asset: OrbitSubagentAvatarAsset,
        paths: [CGPath],
        pixels: Int
    ) -> CGImage? {
        var hasLayer = false
        for layer in asset.layers where layer.group == group {
            hasLayer = true
            break
        }
        guard hasLayer else { return nil }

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

        // Flip to top-down 64×64 SVG coordinates. Intentionally unclipped so outer circular
        // `masksToBounds` on the host CALayer clips smoothly while layers translate/rotate.
        cg.translateBy(x: 0, y: CGFloat(pixels))
        cg.scaleBy(x: 1, y: -1)
        let scale = CGFloat(pixels) / 64.0
        cg.scaleBy(x: scale, y: scale)

        for (layer, path) in zip(asset.layers, paths) where layer.group == group {
            cg.setFillColor(OrbitCGColor.fromHex(layer.fillHex, alphaOverride: CGFloat(layer.opacity)))
            cg.addPath(path)
            cg.fillPath()
        }

        return cg.makeImage()
    }
}

/// Cross-platform cached subagent avatar SwiftUI view backed by `OrbitAvatarRasterizer` (`CGImage`).
public struct CachedSubagentAvatarView: View {
    public let seed: String
    public var size: CGFloat
    public var assetOverride: OrbitSubagentAvatarAsset?
    public var status: OrbitSubagentAvatarStatus?
    public var showStatusBadge: Bool
    public var statusDotColor: Color?
    public var accessibilityLabelText: String?

    public init(
        seed: String,
        size: CGFloat = 24,
        assetOverride: OrbitSubagentAvatarAsset? = nil,
        status: OrbitSubagentAvatarStatus? = nil,
        showStatusBadge: Bool = false,
        statusDotColor: Color? = nil,
        accessibilityLabelText: String? = nil
    ) {
        self.seed = seed
        self.size = size
        self.assetOverride = assetOverride
        self.status = status
        self.showStatusBadge = showStatusBadge
        self.statusDotColor = statusDotColor
        self.accessibilityLabelText = accessibilityLabelText
    }

    public var body: some View {
        OrbitSubagentAvatarRendererView(
            seed: seed,
            size: size,
            assetOverride: assetOverride,
            status: status,
            showStatusBadge: showStatusBadge,
            statusDotColor: statusDotColor,
            accessibilityLabelText: accessibilityLabelText
        )
    }
}
