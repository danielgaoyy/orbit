import Foundation

// MARK: - Strict XMLParser-Based SVG Sanitizer Allowlist (Fail-Closed)

extension OrbitOffscreenWebKitSnapshotter {
    /// Parses and re-serializes `raw` using `XMLParser` against a strict SVG allowlist:
    /// - Requires a single `<svg>` root element (fails closed to `nil` on XML errors or non-`<svg>` roots).
    /// - Drops `<script>`, `<foreignObject>`, `<iframe>`, `<object>`, `<embed>`, `<meta>`, `<link>`,
    ///   `<base>`, `<a>`, `<image>`, animation/event tags, and their entire subtrees.
    /// - Strips ALL `on*` event attributes, external/script/file/html-data `href`/`xlink:href`,
    ///   and dangerous CSS / external `url(...)` loads inside `<style>` or `style="..."`.
    nonisolated static func sanitizeSVG(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_194_304,
              trimmed.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              trimmed.range(of: "<!ENTITY", options: .caseInsensitive) == nil,
              let data = trimmed.data(using: .utf8) else {
            return nil
        }

        let delegate = SVGSanitizerDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(),
              !delegate.failed,
              delegate.rootCount == 1,
              delegate.didCloseRootSVG,
              !delegate.output.isEmpty else {
            return nil
        }
        return delegate.output
    }

    private final class SVGSanitizerDelegate: NSObject, XMLParserDelegate {
        private static let maxDepth = 64
        private static let maxNodes = 16_384

        var output: String = ""
        var rootCount: Int = 0
        var didCloseRootSVG: Bool = false
        var failed: Bool = false

        private var depth: Int = 0
        private var nodeCount: Int = 0
        private var skippedDepth: Int = 0
        private var openStack: [String] = []
        private var insideStyle: Bool = false
        private var styleBuffer: String = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard !failed else { return }

            if skippedDepth > 0 {
                skippedDepth += 1
                return
            }

            if insideStyle {
                skippedDepth = 1
                return
            }

            let localName = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()

            if depth == 0 {
                rootCount += 1
                guard rootCount == 1, localName == "svg" else {
                    failed = true
                    parser.abortParsing()
                    return
                }
            }

            if depth + 1 > Self.maxDepth {
                failed = true
                parser.abortParsing()
                return
            }

            if localName == "style" {
                nodeCount += 1
                if nodeCount > Self.maxNodes {
                    failed = true
                    parser.abortParsing()
                    return
                }
                depth += 1
                insideStyle = true
                styleBuffer = ""
                openStack.append("style")
                return
            }

            guard let canonicalTag = Self.canonicalAllowedSVGTag(localName) else {
                skippedDepth = 1
                return
            }

            nodeCount += 1
            if nodeCount > Self.maxNodes {
                failed = true
                parser.abortParsing()
                return
            }

            depth += 1
            openStack.append(canonicalTag)
            output.append("<")
            output.append(canonicalTag)

            var hasXmlns = false
            var emittedAttrNames: Set<String> = []
            for rawKey in attributeDict.keys.sorted() {
                guard let rawVal = attributeDict[rawKey],
                      let (canonAttr, safeVal) = Self.sanitizeSVGAttribute(
                        tag: canonicalTag,
                        rawName: rawKey,
                        rawValue: rawVal
                      ) else {
                    continue
                }
                guard emittedAttrNames.insert(canonAttr).inserted else { continue }
                if canonAttr == "xmlns" {
                    hasXmlns = true
                }
                output.append(" ")
                output.append(canonAttr)
                output.append(#"=""#)
                output.append(OrbitMathLatexRenderer.escapeXML(safeVal))
                output.append(#"""#)
            }

            if canonicalTag == "svg" && !hasXmlns {
                output.append(#" xmlns="http://www.w3.org/2000/svg""#)
            }
            output.append(">")
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !failed, skippedDepth == 0 else { return }
            if insideStyle {
                styleBuffer.append(string)
                return
            }
            guard !openStack.isEmpty else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(string))
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard !failed, skippedDepth == 0 else { return }
            guard let text = String(data: CDATABlock, encoding: .utf8) else { return }
            if insideStyle {
                styleBuffer.append(text)
                return
            }
            guard !openStack.isEmpty else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(text))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard !failed else { return }

            if skippedDepth > 0 {
                skippedDepth -= 1
                return
            }

            depth = max(0, depth - 1)
            guard let tag = openStack.popLast() else { return }
            if tag == "style" {
                insideStyle = false
                let safeCSS = Self.sanitizeSVGStyleSheet(styleBuffer)
                styleBuffer = ""
                if !safeCSS.isEmpty {
                    output.append("<style>")
                    output.append(safeCSS)
                    output.append("</style>")
                }
                return
            }

            output.append("</")
            output.append(tag)
            output.append(">")
            if depth == 0 && tag == "svg" {
                didCloseRootSVG = true
            }
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private static func canonicalAllowedSVGTag(_ lowerLocal: String) -> String? {
            switch lowerLocal {
            case "svg": return "svg"
            case "g": return "g"
            case "defs": return "defs"
            case "symbol": return "symbol"
            case "use": return "use"
            case "title": return "title"
            case "desc": return "desc"
            case "path": return "path"
            case "rect": return "rect"
            case "circle": return "circle"
            case "ellipse": return "ellipse"
            case "line": return "line"
            case "polyline": return "polyline"
            case "polygon": return "polygon"
            case "text": return "text"
            case "tspan": return "tspan"
            case "lineargradient": return "linearGradient"
            case "radialgradient": return "radialGradient"
            case "stop": return "stop"
            case "clippath": return "clipPath"
            case "mask": return "mask"
            case "pattern": return "pattern"
            case "marker": return "marker"
            case "filter": return "filter"
            case "feblend": return "feBlend"
            case "fecolormatrix": return "feColorMatrix"
            case "fecomponenttransfer": return "feComponentTransfer"
            case "fecomposite": return "feComposite"
            case "feconvolvematrix": return "feConvolveMatrix"
            case "fediffuselighting": return "feDiffuseLighting"
            case "fedisplacementmap": return "feDisplacementMap"
            case "fedropshadow": return "feDropShadow"
            case "feflood": return "feFlood"
            case "fefunca": return "feFuncA"
            case "fefuncb": return "feFuncB"
            case "fefuncg": return "feFuncG"
            case "fefuncr": return "feFuncR"
            case "fegaussianblur": return "feGaussianBlur"
            case "femerge": return "feMerge"
            case "femergenode": return "feMergeNode"
            case "femorphology": return "feMorphology"
            case "feoffset": return "feOffset"
            case "fespecularlighting": return "feSpecularLighting"
            case "fetile": return "feTile"
            case "feturbulence": return "feTurbulence"
            default: return nil
            }
        }

        private static func canonicalAllowedSVGAttr(_ rawName: String) -> String? {
            let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let localLower = lower.split(separator: ":").last.map(String.init) ?? lower
            if lower.hasPrefix("on") || localLower.hasPrefix("on") {
                return nil
            }
            switch lower {
            case "xmlns": return "xmlns"
            case "xmlns:xlink": return "xmlns:xlink"
            case "id": return "id"
            case "class": return "class"
            case "style": return "style"
            case "viewbox": return "viewBox"
            case "width": return "width"
            case "height": return "height"
            case "x": return "x"
            case "y": return "y"
            case "x1": return "x1"
            case "y1": return "y1"
            case "x2": return "x2"
            case "y2": return "y2"
            case "cx": return "cx"
            case "cy": return "cy"
            case "r": return "r"
            case "rx": return "rx"
            case "ry": return "ry"
            case "d": return "d"
            case "points": return "points"
            case "dx": return "dx"
            case "dy": return "dy"
            case "rotate": return "rotate"
            case "textlength": return "textLength"
            case "lengthadjust": return "lengthAdjust"
            case "preserveaspectratio": return "preserveAspectRatio"
            case "transform": return "transform"
            case "gradienttransform": return "gradientTransform"
            case "patterntransform": return "patternTransform"
            case "gradientunits": return "gradientUnits"
            case "patternunits": return "patternUnits"
            case "patterncontentunits": return "patternContentUnits"
            case "clippathunits": return "clipPathUnits"
            case "maskunits": return "maskUnits"
            case "maskcontentunits": return "maskContentUnits"
            case "filterunits": return "filterUnits"
            case "primitiveunits": return "primitiveUnits"
            case "markerwidth": return "markerWidth"
            case "markerheight": return "markerHeight"
            case "markerunits": return "markerUnits"
            case "refx": return "refX"
            case "refy": return "refY"
            case "orient": return "orient"
            case "offset": return "offset"
            case "fx": return "fx"
            case "fy": return "fy"
            case "fr": return "fr"
            case "spreadmethod": return "spreadMethod"
            case "fill": return "fill"
            case "fill-opacity": return "fill-opacity"
            case "fill-rule": return "fill-rule"
            case "stroke": return "stroke"
            case "stroke-width": return "stroke-width"
            case "stroke-opacity": return "stroke-opacity"
            case "stroke-linecap": return "stroke-linecap"
            case "stroke-linejoin": return "stroke-linejoin"
            case "stroke-miterlimit": return "stroke-miterlimit"
            case "stroke-dasharray": return "stroke-dasharray"
            case "stroke-dashoffset": return "stroke-dashoffset"
            case "opacity": return "opacity"
            case "stop-color": return "stop-color"
            case "stop-opacity": return "stop-opacity"
            case "color": return "color"
            case "visibility": return "visibility"
            case "display": return "display"
            case "overflow": return "overflow"
            case "vector-effect": return "vector-effect"
            case "shape-rendering": return "shape-rendering"
            case "text-rendering": return "text-rendering"
            case "image-rendering": return "image-rendering"
            case "color-interpolation": return "color-interpolation"
            case "color-interpolation-filters": return "color-interpolation-filters"
            case "mix-blend-mode": return "mix-blend-mode"
            case "isolation": return "isolation"
            case "paint-order": return "paint-order"
            case "font-family": return "font-family"
            case "font-size": return "font-size"
            case "font-weight": return "font-weight"
            case "font-style": return "font-style"
            case "font-variant": return "font-variant"
            case "letter-spacing": return "letter-spacing"
            case "word-spacing": return "word-spacing"
            case "text-anchor": return "text-anchor"
            case "dominant-baseline": return "dominant-baseline"
            case "alignment-baseline": return "alignment-baseline"
            case "baseline-shift": return "baseline-shift"
            case "text-decoration": return "text-decoration"
            case "writing-mode": return "writing-mode"
            case "direction": return "direction"
            case "unicode-bidi": return "unicode-bidi"
            case "xml:space": return "xml:space"
            case "clip-path": return "clip-path"
            case "mask": return "mask"
            case "filter": return "filter"
            case "marker-start": return "marker-start"
            case "marker-mid": return "marker-mid"
            case "marker-end": return "marker-end"
            case "href": return "href"
            case "xlink:href": return "xlink:href"
            case "in": return "in"
            case "in2": return "in2"
            case "result": return "result"
            case "stddeviation": return "stdDeviation"
            case "mode": return "mode"
            case "type": return "type"
            case "values": return "values"
            case "slope": return "slope"
            case "intercept": return "intercept"
            case "amplitude": return "amplitude"
            case "exponent": return "exponent"
            case "tablevalues": return "tableValues"
            case "operator": return "operator"
            case "k1": return "k1"
            case "k2": return "k2"
            case "k3": return "k3"
            case "k4": return "k4"
            case "order": return "order"
            case "kernelmatrix": return "kernelMatrix"
            case "divisor": return "divisor"
            case "bias": return "bias"
            case "targetx": return "targetX"
            case "targety": return "targetY"
            case "edgemode": return "edgeMode"
            case "surfacescale": return "surfaceScale"
            case "diffuseconstant": return "diffuseConstant"
            case "specularconstant": return "specularConstant"
            case "specularexponent": return "specularExponent"
            case "scale": return "scale"
            case "xchannelselector": return "xChannelSelector"
            case "ychannelselector": return "yChannelSelector"
            case "flood-color": return "flood-color"
            case "flood-opacity": return "flood-opacity"
            case "radius": return "radius"
            case "basefrequency": return "baseFrequency"
            case "numoctaves": return "numOctaves"
            case "seed": return "seed"
            case "stitchtiles": return "stitchTiles"
            case "role": return "role"
            case "aria-label": return "aria-label"
            case "aria-labelledby": return "aria-labelledby"
            case "aria-describedby": return "aria-describedby"
            case "aria-hidden": return "aria-hidden"
            case "focusable": return "focusable"
            default: return nil
            }
        }

        private static func isSafeLocalFragmentId(_ id: String) -> Bool {
            guard !id.isEmpty, id.count <= 128 else { return false }
            return id.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x5F || v == 0x2D || v == 0x2E
            }
        }

        private static func compactLowercased(_ raw: String) -> String {
            var out = ""
            out.reserveCapacity(raw.count)
            for scalar in raw.unicodeScalars {
                let v = scalar.value
                if v <= 0x20 || (v >= 0x7F && v <= 0x9F) {
                    continue
                }
                if v >= 0x41 && v <= 0x5A, let lower = UnicodeScalar(v + 32) {
                    out.unicodeScalars.append(lower)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        }

        private static func canonicalLocalFragmentURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let compact = compactLowercased(trimmed)
            guard compact.hasPrefix("url("), compact.hasSuffix(")") else { return nil }
            guard let openRange = trimmed.range(of: "url(", options: [.caseInsensitive]),
                  let closeIdx = trimmed.lastIndex(of: ")"),
                  closeIdx > openRange.upperBound else {
                return nil
            }
            var inner = String(trimmed[openRange.upperBound..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if (inner.hasPrefix("\"") && inner.hasSuffix("\""))
                || (inner.hasPrefix("'") && inner.hasSuffix("'")) {
                guard inner.count >= 2 else { return nil }
                inner = String(inner.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard inner.hasPrefix("#") else { return nil }
            let fragment = String(inner.dropFirst())
            guard isSafeLocalFragmentId(fragment) else { return nil }
            return "url(#\(fragment))"
        }

        private static func sanitizeSVGAttribute(
            tag: String,
            rawName: String,
            rawValue: String
        ) -> (String, String)? {
            guard let canon = canonicalAllowedSVGAttr(rawName) else { return nil }
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)

            switch canon {
            case "xmlns":
                guard tag == "svg", trimmed == "http://www.w3.org/2000/svg" else { return nil }
                return (canon, trimmed)

            case "xmlns:xlink":
                guard tag == "svg", trimmed == "http://www.w3.org/1999/xlink" else { return nil }
                return (canon, trimmed)

            case "id":
                guard isSafeLocalFragmentId(trimmed) else { return nil }
                return (canon, trimmed)

            case "href", "xlink:href":
                guard tag == "use" || tag == "linearGradient" || tag == "radialGradient" || tag == "pattern" else {
                    return nil
                }
                guard trimmed.hasPrefix("#") else { return nil }
                let frag = String(trimmed.dropFirst())
                guard isSafeLocalFragmentId(frag) else { return nil }
                return (canon, "#\(frag)")

            case "style":
                let safeDecls = sanitizeCSSDeclarations(trimmed)
                guard !safeDecls.isEmpty else { return nil }
                return (canon, safeDecls)

            case "fill", "stroke", "clip-path", "mask", "filter", "marker-start", "marker-mid", "marker-end":
                let compact = compactLowercased(trimmed)
                if compact.contains("\\")
                    || compact.contains("javascript:")
                    || compact.contains("vbscript:")
                    || compact.contains("file:")
                    || compact.contains("data:")
                    || compact.contains("expression(")
                    || compact.contains("-moz-binding") {
                    return nil
                }
                if compact.contains("url(") {
                    guard let safeURL = canonicalLocalFragmentURL(trimmed) else { return nil }
                    return (canon, safeURL)
                }
                return (canon, trimmed)

            default:
                let compact = compactLowercased(trimmed)
                if compact.contains("javascript:")
                    || compact.contains("vbscript:")
                    || compact.contains("file:")
                    || compact.contains("data:text/html")
                    || compact.contains("data:image/svg")
                    || compact.contains("expression(")
                    || compact.contains("-moz-binding")
                    || compact.contains("url(") {
                    return nil
                }
                return (canon, trimmed)
            }
        }

        private static func stripCSSComments(from css: String) -> String {
            var out = ""
            out.reserveCapacity(css.count)
            var idx = css.startIndex
            while idx < css.endIndex {
                if let start = css[idx...].range(of: "/*") {
                    out.append(contentsOf: css[idx..<start.lowerBound])
                    if let end = css[start.upperBound...].range(of: "*/") {
                        idx = end.upperBound
                    } else {
                        break
                    }
                } else {
                    out.append(contentsOf: css[idx...])
                    break
                }
            }
            return out
        }

        private static func sanitizeCSSDeclarations(_ rawDecls: String) -> String {
            let uncommented = stripCSSComments(from: rawDecls)
            var safe: [String] = []
            for part in uncommented.split(separator: ";") {
                let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty, let colonIdx = piece.firstIndex(of: ":") else { continue }
                let prop = String(piece[..<colonIdx])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let val = String(piece[piece.index(after: colonIdx)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prop.isEmpty, !val.isEmpty else { continue }
                guard prop.unicodeScalars.allSatisfy({ scalar in
                    let v = scalar.value
                    return (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D
                }) else {
                    continue
                }
                if prop == "behavior" || prop == "-moz-binding" {
                    continue
                }

                let compactVal = compactLowercased(val)
                if compactVal.contains("\\")
                    || compactVal.contains("<")
                    || compactVal.contains("javascript:")
                    || compactVal.contains("vbscript:")
                    || compactVal.contains("file:")
                    || compactVal.contains("data:")
                    || compactVal.contains("expression(")
                    || compactVal.contains("-moz-binding")
                    || compactVal.contains("@import") {
                    continue
                }
                if compactVal.contains("url(") {
                    guard let safeURL = canonicalLocalFragmentURL(val) else { continue }
                    safe.append("\(prop):\(safeURL)")
                    continue
                }
                safe.append("\(prop):\(val)")
            }
            return safe.joined(separator: ";")
        }

        private static func sanitizeSVGStyleSheet(_ rawCSS: String) -> String {
            let cleaned = stripCSSComments(from: rawCSS)
            guard !cleaned.isEmpty else { return "" }

            var sanitizedRules: [String] = []
            var cursor = cleaned.startIndex

            while cursor < cleaned.endIndex {
                guard let openBrace = cleaned[cursor...].firstIndex(of: "{") else {
                    break
                }
                let rawSelector = String(cleaned[cursor..<openBrace])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let afterOpen = cleaned.index(after: openBrace)
                guard let closeBrace = cleaned[afterOpen...].firstIndex(of: "}") else {
                    break
                }
                let rawBody = String(cleaned[afterOpen..<closeBrace])
                cursor = cleaned.index(after: closeBrace)

                let selectorCandidate: String = {
                    if let lastSemi = rawSelector.lastIndex(of: ";") {
                        return String(rawSelector[rawSelector.index(after: lastSemi)...])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return rawSelector
                }()
                guard !selectorCandidate.isEmpty else { continue }
                let compactSelector = compactLowercased(selectorCandidate)
                if compactSelector.contains("@")
                    || compactSelector.contains("<")
                    || compactSelector.contains("\\")
                    || compactSelector.contains("javascript:")
                    || compactSelector.contains("vbscript:")
                    || compactSelector.contains("expression(")
                    || compactSelector.contains("url(") {
                    continue
                }

                let safeBody = sanitizeCSSDeclarations(rawBody)
                if !safeBody.isEmpty {
                    sanitizedRules.append("\(selectorCandidate){\(safeBody)}")
                }
            }

            return sanitizedRules.joined(separator: "\n")
        }
    }
}
