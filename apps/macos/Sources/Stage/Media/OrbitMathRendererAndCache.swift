import AppKit
import Foundation
import OrbitAppleDesign

// MARK: - Real LaTeX / MathML Renderer (24MB Cost-Bounded NSCache + Memory-Pressure Purge)

@MainActor
public final class OrbitMathLatexRenderer {
    public static let shared = OrbitMathLatexRenderer(capacity: 256, isSharedSingleton: true)

    public struct CacheKey: Hashable, Sendable {
        public let latex: String
        public let isDisplay: Bool
        public let isDark: Bool
        public let fontSizeTenths: Int

        public init(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) {
            self.latex = latex
            self.isDisplay = isDisplay
            self.isDark = isDark
            self.fontSizeTenths = Int((fontSize * 10).rounded())
        }
    }

    public struct RenderedMath {
        public let image: NSImage
        public let logicalSize: CGSize
    }

    private final class CacheKeyBox: NSObject {
        let key: CacheKey

        init(_ key: CacheKey) {
            self.key = key
        }

        override var hash: Int {
            key.hashValue
        }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? CacheKeyBox else { return false }
            return key == other.key
        }
    }

    private final class RenderedMathBox: NSObject {
        let key: CacheKey
        let math: RenderedMath

        init(key: CacheKey, math: RenderedMath) {
            self.key = key
            self.math = math
        }
    }

    private final class EvictionTracker: NSObject, NSCacheDelegate {
        var onEvict: ((CacheKey) -> Void)?

        func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
            if let box = obj as? RenderedMathBox {
                onEvict?(box.key)
            }
        }
    }

    public let capacity: Int
    private let cache: NSCache<CacheKeyBox, RenderedMathBox>
    private let evictionTracker = EvictionTracker()
    private var liveKeys: Set<CacheKey> = []
    private var inFlight: [CacheKey: (token: UUID, task: Task<RenderedMath?, Never>)] = [:]
    private var inFlightWaiters: [CacheKey: Int] = [:]

    public convenience init(capacity: Int = 256) {
        self.init(capacity: capacity, isSharedSingleton: false)
    }

    private init(capacity: Int, isSharedSingleton: Bool) {
        let clamped = max(1, capacity)
        self.capacity = clamped
        let c = NSCache<CacheKeyBox, RenderedMathBox>()
        c.countLimit = clamped
        c.totalCostLimit = 24 * 1024 * 1024
        self.cache = c
        evictionTracker.onEvict = { [weak self] key in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.liveKeys.remove(key)
                }
            } else {
                Task { @MainActor [weak self] in
                    _ = self?.liveKeys.remove(key)
                }
            }
        }
        c.delegate = evictionTracker

        if isSharedSingleton {
            OrbitDesignCacheManager.registerPurgeHook("OrbitMathLatexRenderer") {
                Task { @MainActor in
                    OrbitMathLatexRenderer.shared.clearCache()
                }
            }
        }
    }

    public var count: Int { liveKeys.count }

    /// Side-effect-free O(1) cache lookup safe inside SwiftUI `body` / computed properties.
    public func peekCached(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) -> RenderedMath? {
        let key = CacheKey(
            latex: latex.trimmingCharacters(in: .whitespacesAndNewlines),
            isDisplay: isDisplay,
            isDark: isDark,
            fontSize: fontSize
        )
        return cache.object(forKey: CacheKeyBox(key))?.math
    }

    public func cached(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) -> RenderedMath? {
        peekCached(latex: latex, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize)
    }

    public func clearCache() {
        liveKeys.removeAll()
        cache.removeAllObjects()
        for entry in inFlight.values {
            entry.task.cancel()
        }
        inFlight.removeAll()
        inFlightWaiters.removeAll()
    }

    public func render(
        latex: String,
        mathMl: String? = nil,
        isDisplay: Bool,
        isDark: Bool,
        fontSize: CGFloat
    ) async -> RenderedMath? {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return nil }
        let key = CacheKey(latex: trimmed, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize)
        if let hit = cache.object(forKey: CacheKeyBox(key))?.math {
            return hit
        }

        let entry: (token: UUID, task: Task<RenderedMath?, Never>)
        if let existing = inFlight[key] {
            entry = existing
        } else {
            let token = UUID()
            let created = Task<RenderedMath?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                let resolvedMathML = await Self.resolveSanitizedMathML(
                    latex: trimmed,
                    providedMathML: mathMl,
                    isDisplay: isDisplay
                )
                guard !Task.isCancelled, let resolvedMathML else {
                    if self.inFlight[key]?.token == token {
                        self.inFlight.removeValue(forKey: key)
                        self.inFlightWaiters.removeValue(forKey: key)
                    }
                    return nil
                }

                let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotMathML(
                    resolvedMathML,
                    isDisplay: isDisplay,
                    fontSize: fontSize,
                    isDark: isDark
                )
                if self.inFlight[key]?.token == token {
                    self.inFlight.removeValue(forKey: key)
                    self.inFlightWaiters.removeValue(forKey: key)
                }
                guard !Task.isCancelled, let snap else { return nil }
                let rendered = RenderedMath(image: snap.image, logicalSize: snap.logicalSize)
                self.store(rendered, for: key)
                return rendered
            }
            let createdEntry = (token: token, task: created)
            inFlight[key] = createdEntry
            entry = createdEntry
        }

        let waiterGuard = OrbitCacheWaiterReleaseGuard()
        inFlightWaiters[key, default: 0] += 1
        return await withTaskCancellationHandler {
            let result = await entry.task.value
            if waiterGuard.tryAcquireRelease(), inFlight[key]?.token == entry.token {
                let remaining = (inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    inFlightWaiters.removeValue(forKey: key)
                } else {
                    inFlightWaiters[key] = remaining
                }
            }
            return result
        } onCancel: {
            guard waiterGuard.tryAcquireRelease() else { return }
            Task { @MainActor [weak self] in
                guard let self, self.inFlight[key]?.token == entry.token else { return }
                let remaining = (self.inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    self.inFlightWaiters.removeValue(forKey: key)
                    self.inFlight.removeValue(forKey: key)?.task.cancel()
                } else {
                    self.inFlightWaiters[key] = remaining
                }
            }
        }
    }

    private func store(_ value: RenderedMath, for key: CacheKey) {
        liveKeys.insert(key)
        cache.setObject(
            RenderedMathBox(key: key, math: value),
            forKey: CacheKeyBox(key),
            cost: Self.byteCost(of: value)
        )
    }

    private static func byteCost(of math: RenderedMath) -> Int {
        var maxRepBytes = 0
        for rep in math.image.representations {
            if rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
                maxRepBytes = max(maxRepBytes, rep.pixelsWide * rep.pixelsHigh * 4)
            }
        }
        if maxRepBytes == 0 {
            let approxW = max(1, Int((math.logicalSize.width * 2).rounded()))
            let approxH = max(1, Int((math.logicalSize.height * 2).rounded()))
            maxRepBytes = approxW * approxH * 4
        }
        return max(256, maxRepBytes)
    }

    private static func resolveSanitizedMathML(
        latex: String,
        providedMathML: String?,
        isDisplay: Bool
    ) async -> String? {
        if let provided = providedMathML?.trimmingCharacters(in: .whitespacesAndNewlines),
           !provided.isEmpty {
            let sanitizeTask = Task.detached(priority: .userInitiated) {
                sanitizeMathML(provided, isDisplay: isDisplay)
            }
            let clean: String? = await withTaskCancellationHandler {
                await sanitizeTask.value
            } onCancel: {
                sanitizeTask.cancel()
            }
            if let clean {
                return clean
            }
        }
        guard !Task.isCancelled else { return nil }

        let ffiMathML: String? = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
            let wrapped = isDisplay ? "$$\n\(latex)\n$$" : "$\(latex)$"
            let blocks = parseMarkdownPreview(markdown: wrapped, streaming: false)
            for block in blocks {
                switch block {
                case let .mathBlock(_, mml, _, _):
                    if !mml.isEmpty { return mml }
                case let .paragraph(spans):
                    for span in spans {
                        if let mml = span.mathMl, !mml.isEmpty {
                            return mml
                        }
                    }
                default:
                    continue
                }
            }
            return ""
        }
        guard !Task.isCancelled else { return nil }

        let compileTask = Task.detached(priority: .userInitiated) { () -> String? in
            if let ffiMathML, !ffiMathML.isEmpty, let clean = sanitizeMathML(ffiMathML, isDisplay: isDisplay) {
                return clean
            }
            let compiled = latexToMathML(latex, isDisplay: isDisplay)
            return sanitizeMathML(compiled, isDisplay: isDisplay)
        }
        return await withTaskCancellationHandler {
            await compileTask.value
        } onCancel: {
            compileTask.cancel()
        }
    }

    // MARK: - Strict MathML XML Sanitizer (Allowlist matching `apps/desktop/src/components/math-block.tsx`)

    private nonisolated static let allowedMathMLTags: Set<String> = [
        "math", "mrow", "mi", "mn", "mo", "mtext", "mspace",
        "mfrac", "msqrt", "mroot", "msub", "msup", "msubsup",
        "munder", "mover", "munderover", "mtable", "mtr", "mtd",
        "mstyle", "mphantom", "mpadded", "menclose", "mfenced",
    ]

    private nonisolated static let allowedMathMLAttrs: Set<String> = [
        "display", "mathvariant", "stretchy", "fence", "form",
        "lspace", "rspace", "movablelimits", "largeop", "linethickness",
        "accent", "accentunder", "width", "displaystyle", "scriptlevel",
        "columnalign", "rowalign", "open", "close", "separators", "notation",
    ]

    public nonisolated static func sanitizeMathML(_ raw: String, isDisplay: Bool = true) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let delegate = MathMLSanitizerDelegate(isDisplay: isDisplay)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), delegate.didSeeRootMath, !delegate.failed else {
            return nil
        }
        return delegate.output
    }

    private final class MathMLSanitizerDelegate: NSObject, XMLParserDelegate {
        let isDisplay: Bool
        var output: String = ""
        var didSeeRootMath: Bool = false
        var failed: Bool = false
        private var depth: Int = 0
        private var openStack: [String?] = []

        init(isDisplay: Bool) {
            self.isDisplay = isDisplay
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            depth += 1
            if depth > 80 {
                failed = true
                parser.abortParsing()
                return
            }
            let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
            guard OrbitMathLatexRenderer.allowedMathMLTags.contains(local) else {
                openStack.append(nil)
                return
            }
            if local == "math" {
                didSeeRootMath = true
            }
            openStack.append(local)
            output.append("<")
            output.append(local)
            if local == "math" {
                output.append(#" xmlns="http://www.w3.org/1998/Math/MathML""#)
                if attributeDict["display"] == nil {
                    output.append(isDisplay ? #" display="block""# : #" display="inline""#)
                }
            }
            for (rawKey, rawVal) in attributeDict {
                let key = rawKey.lowercased()
                if key == "style" {
                    if let safeStyle = Self.sanitizeStyle(rawVal) {
                        output.append(#" style=""#)
                        output.append(OrbitMathLatexRenderer.escapeXML(safeStyle))
                        output.append(#"""#)
                    }
                    continue
                }
                guard OrbitMathLatexRenderer.allowedMathMLAttrs.contains(key) else { continue }
                output.append(" ")
                output.append(key)
                output.append(#"=""#)
                output.append(OrbitMathLatexRenderer.escapeXML(rawVal))
                output.append(#"""#)
            }
            output.append(">")
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard openStack.last.flatMap({ $0 }) != nil else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(string))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            depth = max(0, depth - 1)
            guard let popped = openStack.popLast(), let tag = popped else { return }
            output.append("</")
            output.append(tag)
            output.append(">")
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private static func sanitizeStyle(_ raw: String) -> String? {
            var safe: [String] = []
            for decl in raw.split(separator: ";") {
                let parts = decl.split(separator: ":", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                guard parts.count == 2 else { continue }
                switch (parts[0], parts[1]) {
                case ("font-weight", "700"), ("font-weight", "bold"):
                    safe.append("font-weight:700")
                case ("font-style", "italic"):
                    safe.append("font-style:italic")
                case ("text-align", "left"), ("text-align", "right"), ("text-align", "center"):
                    safe.append("text-align:\(parts[1])")
                default:
                    continue
                }
            }
            return safe.isEmpty ? nil : safe.joined(separator: ";")
        }
    }

    nonisolated static func escapeXML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }
}
