import Foundation

// MARK: - Bundle.module-Backed Trilingual Localization (en / zh-Hans / ja)

public enum OrbitL10n {
    private static let languageDefaultsKey = "orbit.ios.preferredLanguage"

    /// Canonical localization bundle owned by `OrbitAppleDesign` (`Localizable.xcstrings`).
    public static var resourceBundle: Bundle { Bundle.module }

    private struct XcstringsCatalog: Decodable {
        struct Entry: Decodable {
            struct Localization: Decodable {
                struct StringUnit: Decodable {
                    let value: String?
                }
                let stringUnit: StringUnit?
            }
            let localizations: [String: Localization]?
        }
        let strings: [String: Entry]?
    }

    private final class CacheState: @unchecked Sendable {
        private let lock = NSLock()
        private var needsRefresh = true
        private var generation: UInt64 = 0
        private var cachedLanguageCode: String?
        private var cachedResolvedLanguageCode: String = Bundle.module.preferredLocalizations.first ?? "en"
        private var cachedBundle: Bundle = .module
        private var cachedHasDedicatedLprojBundle = false
        private var cachedLocale: Locale = .autoupdatingCurrent
        private var loadedRawXcstrings = false
        private var rawXcstringsTable: [String: [String: String]] = [:]
        private var defaultsObserver: NSObjectProtocol?

        init() {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { [weak self] _ in
                self?.invalidate()
            }
        }

        deinit {
            if let defaultsObserver {
                NotificationCenter.default.removeObserver(defaultsObserver)
            }
        }

        func invalidate() {
            lock.lock()
            generation &+= 1
            needsRefresh = true
            lock.unlock()
        }

        func resolved() -> (bundle: Bundle, hasDedicatedLprojBundle: Bool, locale: Locale, languageCode: String) {
            lock.lock()
            if !needsRefresh {
                let snapshot = (
                    cachedBundle,
                    cachedHasDedicatedLprojBundle,
                    cachedLocale,
                    cachedResolvedLanguageCode
                )
                lock.unlock()
                return snapshot
            }
            let seenGeneration = generation
            lock.unlock()

            let code = UserDefaults.standard.string(forKey: languageDefaultsKey) ?? ""

            lock.lock()
            defer { lock.unlock() }
            if cachedLanguageCode == code {
                if generation == seenGeneration {
                    needsRefresh = false
                }
                return (
                    cachedBundle,
                    cachedHasDedicatedLprojBundle,
                    cachedLocale,
                    cachedResolvedLanguageCode
                )
            }
            let resolvedBundle: Bundle
            let hasDedicatedLproj: Bool
            let resolvedLang: String
            if !code.isEmpty,
               let path = Bundle.module.path(forResource: code, ofType: "lproj"),
               let localized = Bundle(path: path) {
                resolvedBundle = localized
                hasDedicatedLproj = true
                resolvedLang = code
            } else if !code.isEmpty,
                      let path = Bundle.main.path(forResource: code, ofType: "lproj"),
                      let localized = Bundle(path: path) {
                resolvedBundle = localized
                hasDedicatedLproj = true
                resolvedLang = code
            } else {
                resolvedBundle = .module
                hasDedicatedLproj = false
                resolvedLang = code.isEmpty ? (Bundle.module.preferredLocalizations.first ?? "en") : code
            }
            let resolvedLocale = code.isEmpty ? Locale.autoupdatingCurrent : Locale(identifier: code)
            cachedLanguageCode = code
            cachedResolvedLanguageCode = resolvedLang
            cachedBundle = resolvedBundle
            cachedHasDedicatedLprojBundle = hasDedicatedLproj
            cachedLocale = resolvedLocale
            if generation == seenGeneration {
                needsRefresh = false
            }
            return (resolvedBundle, hasDedicatedLproj, resolvedLocale, resolvedLang)
        }

        func lookupRawXcstrings(key: String, languageCode: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            if !loadedRawXcstrings {
                loadedRawXcstrings = true
                if let url = Bundle.module.url(forResource: "Localizable", withExtension: "xcstrings"),
                   let data = try? Data(contentsOf: url),
                   let catalog = try? JSONDecoder().decode(XcstringsCatalog.self, from: data),
                   let strings = catalog.strings {
                    var table: [String: [String: String]] = [:]
                    table.reserveCapacity(strings.count)
                    for (entryKey, entry) in strings {
                        guard let locs = entry.localizations else { continue }
                        var byLang: [String: String] = [:]
                        for (lang, loc) in locs {
                            if let value = loc.stringUnit?.value {
                                byLang[lang] = value
                            }
                        }
                        if !byLang.isEmpty {
                            table[entryKey] = byLang
                        }
                    }
                    rawXcstringsTable = table
                }
            }
            guard let byLang = rawXcstringsTable[key] else { return nil }
            if let exact = byLang[languageCode] {
                return exact
            }
            let normalized = languageCode.replacingOccurrences(of: "_", with: "-")
            if let exact = byLang[normalized] {
                return exact
            }
            if normalized.lowercased().hasPrefix("zh-hans") || normalized.lowercased().hasPrefix("zh-cn") {
                return byLang["zh-Hans"]
            }
            if let base = normalized.split(separator: "-").first.map(String.init),
               let baseMatch = byLang[base] {
                return baseMatch
            }
            return nil
        }
    }

    private static let cacheState = CacheState()

    public static func invalidateCache() {
        cacheState.invalidate()
    }

    public static var effectiveLocale: Locale {
        cacheState.resolved().locale
    }

    /// Resolved bundle localization identifier (`en`, `zh-Hans`, `ja`, etc.).
    public static var resolvedLanguageCode: String {
        cacheState.resolved().languageCode
    }

    public static var isEnglish: Bool {
        resolvedLanguageCode.lowercased().hasPrefix("en")
    }

    private static func lookup(
        _ key: String,
        defaultValue: String,
        resolved: (bundle: Bundle, hasDedicatedLprojBundle: Bool, locale: Locale, languageCode: String)
    ) -> String {
        if resolved.hasDedicatedLprojBundle {
            return NSLocalizedString(key, tableName: nil, bundle: resolved.bundle, value: defaultValue, comment: "")
        }
        // Modern `.xcstrings` compiles to `Localizable.loctable`; `String(localized:..., locale:)`
        // resolves any in-app selected language directly without requiring legacy `.lproj` folders.
        let localized = String(
            localized: String.LocalizationValue(stringLiteral: key),
            table: nil,
            bundle: resolved.bundle,
            locale: resolved.locale
        )
        if localized != key {
            return localized
        }
        // Fallback when SwiftPM CLI (`swift test` on Xcode 16) copies raw `Localizable.xcstrings`.
        if let rawMatch = cacheState.lookupRawXcstrings(key: key, languageCode: resolved.languageCode) {
            return rawMatch
        }
        return defaultValue
    }

    /// Looks up a localized string from `OrbitAppleDesign`'s `Localizable.xcstrings` (`en`, `zh-Hans`, `ja`)
    /// with optional in-app language override.
    public static func tr(_ key: String) -> String {
        let resolved = cacheState.resolved()
        return lookup(key, defaultValue: key, resolved: resolved)
    }

    /// Looks up a disambiguated localization key while providing a human-readable fallback string.
    public static func tr(_ key: String, defaultValue: String) -> String {
        let resolved = cacheState.resolved()
        return lookup(key, defaultValue: defaultValue, resolved: resolved)
    }

    public static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = lookup(key, defaultValue: key, resolved: resolved)
        return String(format: format, locale: resolved.locale, arguments: args)
    }

    /// Formats a disambiguated localization key with a human-readable fallback format string.
    public static func fmtKey(_ key: String, defaultValue: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = lookup(key, defaultValue: defaultValue, resolved: resolved)
        return String(format: format, locale: resolved.locale, arguments: args)
    }
}
