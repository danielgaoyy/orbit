import Foundation

// MARK: - Typographic Unicode Math Fallback & Pure-Swift LaTeX -> MathML Compiler

extension OrbitMathLatexRenderer {
    public nonisolated static func latexToUnicodeFallback(_ latex: String) -> String {
        var text = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        if text.hasPrefix("$$") && text.hasSuffix("$$") && text.count >= 4 {
            text = String(text.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("$") && text.hasSuffix("$") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        text = replaceBinaryMacro(in: text, names: ["frac", "dfrac", "tfrac"]) { num, den in
            let a = num.count <= 2 ? num : "(\(num))"
            let b = den.count <= 2 ? den : "(\(den))"
            return "\(a)/\(b)"
        }
        text = replaceBinaryMacro(in: text, names: ["binom"]) { n, k in
            "C(\(n), \(k))"
        }
        text = replaceUnaryMacro(in: text, names: ["sqrt"]) { inner in
            inner.count <= 1 ? "√\(inner)" : "√(\(inner))"
        }
        text = replaceUnaryMacro(in: text, names: ["mathbb"]) { inner in
            switch inner {
            case "R": return "ℝ"
            case "N": return "ℕ"
            case "Z": return "ℤ"
            case "Q": return "ℚ"
            case "C": return "ℂ"
            case "E": return "𝔼"
            case "P": return "ℙ"
            default: return inner
            }
        }
        text = replaceUnaryMacro(
            in: text,
            names: ["text", "textrm", "mathrm", "mathbf", "boldsymbol", "mathit", "mathsf", "mathtt", "operatorname"]
        ) { $0 }
        text = replaceUnaryMacro(in: text, names: ["bar", "overline"]) { "\($0)̄" }
        text = replaceUnaryMacro(in: text, names: ["hat"]) { "\($0)̂" }
        text = replaceUnaryMacro(in: text, names: ["vec"]) { "\($0)⃗" }
        text = replaceUnaryMacro(in: text, names: ["tilde"]) { "\($0)̃" }

        for (cmd, sym) in sortedSymbolReplacements {
            text = replaceCommand(cmd, with: sym, in: text)
        }

        for noise in ["\\left", "\\right", "\\big", "\\Big", "\\bigg", "\\Bigg", "\\displaystyle", "\\textstyle"] {
            text = text.replacingOccurrences(of: noise, with: "")
        }
        text = text
            .replacingOccurrences(of: "\\quad", with: "  ")
            .replacingOccurrences(of: "\\qquad", with: "    ")
            .replacingOccurrences(of: "\\,", with: " ")
            .replacingOccurrences(of: "\\;", with: " ")
            .replacingOccurrences(of: "\\:", with: " ")
            .replacingOccurrences(of: "\\!", with: "")
            .replacingOccurrences(of: "\\{", with: "{")
            .replacingOccurrences(of: "\\}", with: "}")
            .replacingOccurrences(of: "\\\\", with: "\n")

        text = convertScriptsToUnicode(text)
        text = text.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public nonisolated static func latexToMathML(_ latex: String, isDisplay: Bool) -> String {
        var source = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.hasPrefix("$$") && source.hasSuffix("$$") && source.count >= 4 {
            source = String(source.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if source.hasPrefix("$") && source.hasSuffix("$") && source.count >= 2 {
            source = String(source.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var parser = LatexMathMLParser(source: source, isDisplay: isDisplay)
        let inner = parser.parseExpression(stopAt: nil)
        let displayAttr = isDisplay ? "block" : "inline"
        return #"<math xmlns="http://www.w3.org/1998/Math/MathML" display="\#(displayAttr)"><mrow>\#(inner)</mrow></math>"#
    }

    private struct LatexMathMLParser {
        let chars: [Character]
        let isDisplay: Bool
        var index: Int = 0

        init(source: String, isDisplay: Bool) {
            self.chars = Array(source)
            self.isDisplay = isDisplay
        }

        private var isAtEnd: Bool { index >= chars.count }

        private mutating func skipSpaces() {
            while index < chars.count && (chars[index] == " " || chars[index] == "\t" || chars[index] == "\n" || chars[index] == "\r") {
                index += 1
            }
        }

        private func peekCommandName(from start: Int) -> String? {
            guard start < chars.count && chars[start] == "\\" else { return nil }
            var i = start + 1
            guard i < chars.count else { return nil }
            if !chars[i].isLetter {
                return String(chars[i])
            }
            while i < chars.count && chars[i].isLetter {
                i += 1
            }
            return String(chars[(start + 1)..<i])
        }

        mutating func parseExpression(stopAt: Set<String>?) -> String {
            var out = ""
            while !isAtEnd {
                skipSpaces()
                guard !isAtEnd else { break }

                if let stopAt {
                    if stopAt.contains("}") && chars[index] == "}" { break }
                    if stopAt.contains("&") && chars[index] == "&" { break }
                    if stopAt.contains("\\\\") && chars[index] == "\\" && index + 1 < chars.count && chars[index + 1] == "\\" {
                        break
                    }
                    if let cmd = peekCommandName(from: index), stopAt.contains("\\\(cmd)") {
                        break
                    }
                }

                let atom = parseAtomWithScripts()
                out.append(atom)
            }
            return out
        }

        private mutating func parseAtomWithScripts() -> String {
            let (base, isLargeOp) = parseAtom()
            var subExpr: String?
            var supExpr: String?

            while true {
                skipSpaces()
                guard !isAtEnd else { break }
                if chars[index] == "_" && subExpr == nil {
                    index += 1
                    subExpr = parseRequiredGroupOrAtom()
                } else if chars[index] == "^" && supExpr == nil {
                    index += 1
                    supExpr = parseRequiredGroupOrAtom()
                } else {
                    break
                }
            }

            let useUnderOver = isLargeOp && isDisplay
            if let subExpr, let supExpr {
                return useUnderOver
                    ? "<munderover>\(base)\(subExpr)\(supExpr)</munderover>"
                    : "<msubsup>\(base)\(subExpr)\(supExpr)</msubsup>"
            } else if let subExpr {
                return useUnderOver
                    ? "<munder>\(base)\(subExpr)</munder>"
                    : "<msub>\(base)\(subExpr)</msub>"
            } else if let supExpr {
                return useUnderOver
                    ? "<mover>\(base)\(supExpr)</mover>"
                    : "<msup>\(base)\(supExpr)</msup>"
            }
            return base
        }

        private mutating func parseRequiredGroupOrAtom() -> String {
            skipSpaces()
            guard !isAtEnd else { return "<mrow></mrow>" }
            if chars[index] == "{" {
                index += 1
                let inner = parseExpression(stopAt: ["}"])
                if !isAtEnd && chars[index] == "}" { index += 1 }
                return "<mrow>\(inner)</mrow>"
            }
            return parseAtom().0
        }

        private mutating func parseOptionalBracketGroup() -> String? {
            skipSpaces()
            guard !isAtEnd && chars[index] == "[" else { return nil }
            index += 1
            var buf = ""
            var depth = 0
            while !isAtEnd {
                let c = chars[index]
                if c == "]" && depth == 0 {
                    index += 1
                    break
                }
                if c == "[" { depth += 1 }
                else if c == "]" { depth -= 1 }
                buf.append(c)
                index += 1
            }
            var sub = LatexMathMLParser(source: buf, isDisplay: false)
            return "<mrow>\(sub.parseExpression(stopAt: nil))</mrow>"
        }

        private mutating func parseRawBracedText() -> String {
            skipSpaces()
            guard !isAtEnd && chars[index] == "{" else { return "" }
            index += 1
            var buf = ""
            var depth = 0
            while !isAtEnd {
                let c = chars[index]
                if c == "}" && depth == 0 {
                    index += 1
                    break
                }
                if c == "{" { depth += 1 }
                else if c == "}" { depth -= 1 }
                buf.append(c)
                index += 1
            }
            return buf
        }

        private mutating func parseAtom() -> (String, Bool) {
            skipSpaces()
            guard !isAtEnd else { return ("", false) }
            let ch = chars[index]

            if ch == "{" {
                index += 1
                let inner = parseExpression(stopAt: ["}"])
                if !isAtEnd && chars[index] == "}" { index += 1 }
                return ("<mrow>\(inner)</mrow>", false)
            }

            if ch == "}" {
                index += 1
                return ("", false)
            }

            if ch == "\\" {
                return parseCommand()
            }

            if ch.isNumber {
                var num = ""
                while !isAtEnd && (chars[index].isNumber || chars[index] == ".") {
                    num.append(chars[index])
                    index += 1
                }
                return ("<mn>\(OrbitMathLatexRenderer.escapeXML(num))</mn>", false)
            }

            if ch.isLetter {
                index += 1
                return ("<mi>\(OrbitMathLatexRenderer.escapeXML(String(ch)))</mi>", false)
            }

            index += 1
            let escaped = OrbitMathLatexRenderer.escapeXML(String(ch))
            if ch == "'" {
                return ("<mo>′</mo>", false)
            }
            return ("<mo>\(escaped)</mo>", false)
        }

        private mutating func parseCommand() -> (String, Bool) {
            index += 1
            guard !isAtEnd else { return ("", false) }

            let first = chars[index]
            if !first.isLetter {
                index += 1
                switch first {
                case ",", ";", ":", " ":
                    return (#"<mspace width="0.18em"></mspace>"#, false)
                case "!":
                    return ("", false)
                case "{", "}":
                    return ("<mo>\(first)</mo>", false)
                case "|":
                    return ("<mo>‖</mo>", false)
                case "\\":
                    return ("<mspace width=\"0.4em\"></mspace>", false)
                default:
                    return ("<mo>\(OrbitMathLatexRenderer.escapeXML(String(first)))</mo>", false)
                }
            }

            var name = ""
            while !isAtEnd && chars[index].isLetter {
                name.append(chars[index])
                index += 1
            }

            switch name {
            case "frac", "dfrac", "tfrac":
                let num = parseRequiredGroupOrAtom()
                let den = parseRequiredGroupOrAtom()
                return ("<mfrac>\(num)\(den)</mfrac>", false)

            case "binom":
                let top = parseRequiredGroupOrAtom()
                let bot = parseRequiredGroupOrAtom()
                return (#"<mrow><mo stretchy="true">(</mo><mfrac linethickness="0">\#(top)\#(bot)</mfrac><mo stretchy="true">)</mo></mrow>"#, false)

            case "sqrt":
                if let degree = parseOptionalBracketGroup() {
                    let body = parseRequiredGroupOrAtom()
                    return ("<mroot>\(body)\(degree)</mroot>", false)
                } else {
                    let body = parseRequiredGroupOrAtom()
                    return ("<msqrt>\(body)</msqrt>", false)
                }

            case "text", "textrm", "mbox":
                let text = parseRawBracedText()
                return ("<mtext>\(OrbitMathLatexRenderer.escapeXML(text))</mtext>", false)

            case "mathrm", "operatorname":
                let text = parseRawBracedText()
                return (#"<mi mathvariant="normal">\#(OrbitMathLatexRenderer.escapeXML(text))</mi>"#, false)

            case "mathbf", "boldsymbol":
                let inner = parseRequiredGroupOrAtom()
                return (#"<mstyle mathvariant="bold">\#(inner)</mstyle>"#, false)

            case "mathit":
                let inner = parseRequiredGroupOrAtom()
                return (#"<mstyle mathvariant="italic">\#(inner)</mstyle>"#, false)

            case "mathbb":
                let text = parseRawBracedText()
                let mapped: String = switch text {
                case "R": "ℝ"
                case "N": "ℕ"
                case "Z": "ℤ"
                case "Q": "ℚ"
                case "C": "ℂ"
                case "E": "𝔼"
                case "P": "ℙ"
                default: text
                }
                return (#"<mi mathvariant="double-struck">\#(OrbitMathLatexRenderer.escapeXML(mapped))</mi>"#, false)

            case "hat":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>^</mo></mover>"#, false)

            case "bar", "overline":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>¯</mo></mover>"#, false)

            case "underline":
                let body = parseRequiredGroupOrAtom()
                return (#"<munder accentunder="true">\#(body)<mo>_</mo></munder>"#, false)

            case "vec":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>→</mo></mover>"#, false)

            case "tilde":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>~</mo></mover>"#, false)

            case "dot":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>˙</mo></mover>"#, false)

            case "ddot":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>¨</mo></mover>"#, false)

            case "left":
                let openDelim = parseDelimiter()
                let body = parseExpression(stopAt: ["\\right"])
                if peekCommandName(from: index) == "right" {
                    index += 6
                }
                let closeDelim = parseDelimiter()
                let openTag = openDelim.isEmpty ? "" : #"<mo stretchy="true">\#(OrbitMathLatexRenderer.escapeXML(openDelim))</mo>"#
                let closeTag = closeDelim.isEmpty ? "" : #"<mo stretchy="true">\#(OrbitMathLatexRenderer.escapeXML(closeDelim))</mo>"#
                return ("<mrow>\(openTag)\(body)\(closeTag)</mrow>", false)

            case "right":
                _ = parseDelimiter()
                return ("", false)

            case "begin":
                let envName = parseRawBracedText()
                return (parseEnvironment(named: envName), false)

            case "quad":
                return (#"<mspace width="1em"></mspace>"#, false)

            case "qquad":
                return (#"<mspace width="2em"></mspace>"#, false)

            case "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits":
                return ("", false)

            case "sum", "prod", "coprod", "bigcup", "bigcap", "bigoplus", "bigotimes", "lim", "limsup", "liminf", "sup", "inf", "max", "min", "argmax", "argmin":
                let sym = OrbitMathLatexRenderer.symbolMap[name] ?? name
                let isWord = ["lim", "limsup", "liminf", "sup", "inf", "max", "min", "argmax", "argmin"].contains(name)
                if isWord {
                    return (#"<mo movablelimits="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, true)
                }
                return (#"<mo largeop="true" movablelimits="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, true)

            case "int", "iint", "iiint", "oint":
                let sym = OrbitMathLatexRenderer.symbolMap[name] ?? "∫"
                return (#"<mo largeop="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, false)

            case "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "log", "ln", "exp", "det", "gcd", "deg", "dim", "hom", "ker", "Pr":
                return (#"<mi mathvariant="normal">\#(name)</mi>"#, false)

            default:
                if let sym = OrbitMathLatexRenderer.symbolMap[name] {
                    let isGreekOrIdent = OrbitMathLatexRenderer.greekCommands.contains(name)
                    let tag = isGreekOrIdent ? "mi" : "mo"
                    return ("<\(tag)>\(OrbitMathLatexRenderer.escapeXML(sym))</\(tag)>", false)
                }
                return (#"<mi mathvariant="normal">\#(OrbitMathLatexRenderer.escapeXML(name))</mi>"#, false)
            }
        }

        private mutating func parseDelimiter() -> String {
            skipSpaces()
            guard !isAtEnd else { return "" }
            let c = chars[index]
            if c == "." {
                index += 1
                return ""
            }
            if c == "\\" {
                index += 1
                guard !isAtEnd else { return "" }
                if !chars[index].isLetter {
                    let sym = String(chars[index])
                    index += 1
                    return sym == "|" ? "‖" : sym
                }
                var name = ""
                while !isAtEnd && chars[index].isLetter {
                    name.append(chars[index])
                    index += 1
                }
                return OrbitMathLatexRenderer.symbolMap[name] ?? name
            }
            index += 1
            return String(c)
        }

        private mutating func parseEnvironment(named envName: String) -> String {
            var rows: [[String]] = []
            var currentRow: [String] = []
            let stopTokens: Set<String> = ["&", "\\\\", "\\end"]

            while !isAtEnd {
                let cell = parseExpression(stopAt: stopTokens)
                currentRow.append(cell)
                skipSpaces()
                guard !isAtEnd else { break }

                if chars[index] == "&" {
                    index += 1
                    continue
                }
                if chars[index] == "\\" && index + 1 < chars.count && chars[index + 1] == "\\" {
                    index += 2
                    rows.append(currentRow)
                    currentRow = []
                    continue
                }
                if peekCommandName(from: index) == "end" {
                    index += 4
                    _ = parseRawBracedText()
                    break
                }
                break
            }
            if !currentRow.isEmpty {
                rows.append(currentRow)
            }

            let tableBody = rows.map { cols in
                let tds = cols.map { "<mtd>\($0)</mtd>" }.joined()
                return "<mtr>\(tds)</mtr>"
            }.joined()
            let table = "<mtable>\(tableBody)</mtable>"

            switch envName {
            case "pmatrix":
                return #"<mrow><mo stretchy="true">(</mo>\#(table)<mo stretchy="true">)</mo></mrow>"#
            case "bmatrix":
                return #"<mrow><mo stretchy="true">[</mo>\#(table)<mo stretchy="true">]</mo></mrow>"#
            case "Bmatrix":
                return #"<mrow><mo stretchy="true">{</mo>\#(table)<mo stretchy="true">}</mo></mrow>"#
            case "vmatrix":
                return #"<mrow><mo stretchy="true">|</mo>\#(table)<mo stretchy="true">|</mo></mrow>"#
            case "Vmatrix":
                return #"<mrow><mo stretchy="true">‖</mo>\#(table)<mo stretchy="true">‖</mo></mrow>"#
            case "cases":
                return #"<mrow><mo stretchy="true">{</mo>\#(table)</mrow>"#
            default:
                return table
            }
        }
    }

    // MARK: - Symbol Tables & Macro Helpers

    fileprivate nonisolated static let greekCommands: Set<String> = [
        "alpha", "beta", "gamma", "delta", "epsilon", "varepsilon", "zeta", "eta",
        "theta", "vartheta", "iota", "kappa", "lambda", "mu", "nu", "xi",
        "pi", "varpi", "rho", "varrho", "sigma", "varsigma", "tau", "upsilon",
        "phi", "varphi", "chi", "psi", "omega",
        "Gamma", "Delta", "Theta", "Lambda", "Xi", "Pi", "Sigma", "Upsilon", "Phi", "Psi", "Omega",
        "hbar", "ell", "infty", "emptyset", "varnothing",
    ]

    fileprivate nonisolated static let symbolMap: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ",
        "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ",
        "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
        "Phi": "Φ", "Psi": "Psi" == "Psi" ? "Ψ" : "Ψ", "Omega": "Ω",
        "sum": "∑", "prod": "∏", "coprod": "∐",
        "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
        "infty": "∞", "partial": "∂", "nabla": "∇", "hbar": "ℏ", "ell": "ℓ",
        "pm": "±", "mp": "∓", "times": "×", "div": "÷", "cdot": "·", "ast": "∗", "star": "⋆",
        "circ": "∘", "bullet": "•", "oplus": "⊕", "otimes": "⊗", "odot": "⊙",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
        "approx": "≈", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝",
        "ll": "≪", "gg": "≫", "doteq": "≐",
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "supset": "⊃",
        "subseteq": "⊆", "supseteq": "⊇", "cup": "∪", "cap": "∩",
        "bigcup": "⋃", "bigcap": "⋂", "setminus": "∖", "emptyset": "∅", "varnothing": "∅",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "lnot": "¬",
        "land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨", "top": "⊤", "bot": "⊥",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔", "iff": "⇔",
        "implies": "⇒", "mapsto": "↦", "uparrow": "↑", "downarrow": "↓",
        "cdots": "⋯", "ldots": "…", "dots": "…", "vdots": "⋮", "ddots": "⋱",
        "langle": "⟨", "rangle": "⟩", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋",
        "angle": "∠", "perp": "⊥", "parallel": "∥", "therefore": "∴", "because": "∵",
        "degree": "°", "prime": "′", "mid": "∣",
    ]

    private nonisolated static let sortedSymbolReplacements: [(String, String)] = {
        symbolMap.sorted { $0.key.count > $1.key.count }
    }()

    private nonisolated static func replaceCommand(_ name: String, with replacement: String, in input: String) -> String {
        let needle = "\\\(name)"
        guard input.contains(needle) else { return input }
        let chars = Array(input)
        let needleChars = Array(needle)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if i + needleChars.count <= chars.count {
                var matched = true
                for j in 0..<needleChars.count {
                    if chars[i + j] != needleChars[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let nextIdx = i + needleChars.count
                    let boundaryOk = nextIdx >= chars.count || !chars[nextIdx].isLetter
                    if boundaryOk {
                        out.append(contentsOf: replacement)
                        i = nextIdx
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private nonisolated static func extractBracedGroup(from chars: [Character], startingAt start: Int) -> (content: String, nextIndex: Int)? {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return nil }
        if chars[i] != "{" {
            return (String(chars[i]), i + 1)
        }
        i += 1
        let contentStart = i
        var depth = 0
        while i < chars.count {
            if chars[i] == "{" { depth += 1 }
            else if chars[i] == "}" {
                if depth == 0 {
                    return (String(chars[contentStart..<i]), i + 1)
                }
                depth -= 1
            }
            i += 1
        }
        return nil
    }

    private nonisolated static func replaceUnaryMacro(
        in input: String,
        names: [String],
        transform: (String) -> String
    ) -> String {
        var current = input
        for name in names {
            let needle = "\\\(name)"
            while let range = current.range(of: needle) {
                let chars = Array(current)
                let startOffset = current.distance(from: current.startIndex, to: range.lowerBound)
                let afterNeedle = startOffset + needle.count
                guard afterNeedle < chars.count, !chars[afterNeedle].isLetter,
                      let group = extractBracedGroup(from: chars, startingAt: afterNeedle) else {
                    break
                }
                let prefix = String(chars[0..<startOffset])
                let suffix = String(chars[group.nextIndex...])
                current = prefix + transform(group.content) + suffix
            }
        }
        return current
    }

    private nonisolated static func replaceBinaryMacro(
        in input: String,
        names: [String],
        transform: (String, String) -> String
    ) -> String {
        var current = input
        for name in names {
            let needle = "\\\(name)"
            while let range = current.range(of: needle) {
                let chars = Array(current)
                let startOffset = current.distance(from: current.startIndex, to: range.lowerBound)
                let afterNeedle = startOffset + needle.count
                guard afterNeedle < chars.count, !chars[afterNeedle].isLetter,
                      let first = extractBracedGroup(from: chars, startingAt: afterNeedle),
                      let second = extractBracedGroup(from: chars, startingAt: first.nextIndex) else {
                    break
                }
                let prefix = String(chars[0..<startOffset])
                let suffix = String(chars[second.nextIndex...])
                current = prefix + transform(first.content, second.content) + suffix
            }
        }
        return current
    }

    private nonisolated static func convertScriptsToUnicode(_ input: String) -> String {
        let superMap: [Character: Character] = [
            "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
            "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ", "x": "ˣ", "T": "ᵀ",
        ]
        let subMap: [Character: Character] = [
            "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
            "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
            "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ",
            "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
        ]
        let chars = Array(input)
        var out = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if (ch == "^" || ch == "_"), let group = extractBracedGroup(from: chars, startingAt: i + 1) {
                let table = ch == "^" ? superMap : subMap
                if !group.content.isEmpty, group.content.allSatisfy({ table[$0] != nil }) {
                    for c in group.content {
                        if let mapped = table[c] { out.append(mapped) }
                    }
                    i = group.nextIndex
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }
}
