import Foundation

// MARK: - Bundle.module-Backed Trilingual Localization (en / zh-Hans / ja)

public enum OrbitL10n {
    private static let languageDefaultsKey = "orbit.ios.preferredLanguage"

    /// Canonical localization bundle owned by `OrbitAppleDesign` (`Localizable.xcstrings`).
    public static var resourceBundle: Bundle { Bundle.module }

    private final class CacheState: @unchecked Sendable {
        private let lock = NSLock()
        private var needsRefresh = true
        private var generation: UInt64 = 0
        private var cachedLanguageCode: String?
        private var cachedResolvedLanguageCode: String = Bundle.module.preferredLocalizations.first ?? "en"
        private var cachedBundle: Bundle = .module
        private var cachedLocale: Locale = .autoupdatingCurrent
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

        func resolved() -> (bundle: Bundle, locale: Locale, languageCode: String) {
            lock.lock()
            if !needsRefresh {
                let snapshot = (cachedBundle, cachedLocale, cachedResolvedLanguageCode)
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
                return (cachedBundle, cachedLocale, cachedResolvedLanguageCode)
            }
            let resolvedBundle: Bundle
            let resolvedLang: String
            if !code.isEmpty,
               let path = Bundle.module.path(forResource: code, ofType: "lproj"),
               let localized = Bundle(path: path) {
                resolvedBundle = localized
                resolvedLang = code
            } else if !code.isEmpty,
                      let path = Bundle.main.path(forResource: code, ofType: "lproj"),
                      let localized = Bundle(path: path) {
                resolvedBundle = localized
                resolvedLang = code
            } else {
                resolvedBundle = .module
                resolvedLang = Bundle.module.preferredLocalizations.first ?? "en"
            }
            let resolvedLocale = code.isEmpty ? Locale.autoupdatingCurrent : Locale(identifier: code)
            cachedLanguageCode = code
            cachedResolvedLanguageCode = resolvedLang
            cachedBundle = resolvedBundle
            cachedLocale = resolvedLocale
            if generation == seenGeneration {
                needsRefresh = false
            }
            return (resolvedBundle, resolvedLocale, resolvedLang)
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

    /// Looks up a localized string from `OrbitAppleDesign`'s `Localizable.xcstrings` (`en`, `zh-Hans`, `ja`)
    /// with optional in-app language override.
    public static func tr(_ key: String) -> String {
        let bundle = cacheState.resolved().bundle
        return NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
    }

    /// Looks up a disambiguated localization key while providing a human-readable fallback string.
    public static func tr(_ key: String, defaultValue: String) -> String {
        let bundle = cacheState.resolved().bundle
        return NSLocalizedString(key, tableName: nil, bundle: bundle, value: defaultValue, comment: "")
    }

    public static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = NSLocalizedString(key, tableName: nil, bundle: resolved.bundle, value: key, comment: "")
        return String(format: format, locale: resolved.locale, arguments: args)
    }

    /// Formats a disambiguated localization key with a human-readable fallback format string.
    public static func fmtKey(_ key: String, defaultValue: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = NSLocalizedString(key, tableName: nil, bundle: resolved.bundle, value: defaultValue, comment: "")
        return String(format: format, locale: resolved.locale, arguments: args)
    }
}
