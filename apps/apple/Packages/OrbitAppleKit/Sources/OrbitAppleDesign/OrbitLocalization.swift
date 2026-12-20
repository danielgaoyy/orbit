import Foundation
import Observation
import os

// MARK: - Bundle.module-Backed Trilingual Localization (en / zh-Hans / ja)

public enum OrbitL10n {
    public static let languageDefaultsKey = "orbit.ios.preferredLanguage"

    /// Canonical localization bundle owned by `OrbitAppleDesign` (`Localizable.xcstrings`).
    public static var resourceBundle: Bundle { Bundle.module }

    /// Normalizes a stored or user-selected language preference into one of
    /// `"system"`, `"en"`, `"zh-Hans"`, `"ja"`, or a trimmed BCP-47 tag.
    public static func normalizePreferredLanguage(_ raw: String?) -> String {
        guard let raw else { return "system" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "system" }
        let lower = trimmed.lowercased().replacingOccurrences(of: "_", with: "-")
        if lower == "system" || lower == "auto" {
            return "system"
        }
        if lower == "en" || lower.hasPrefix("en-") {
            return "en"
        }
        if lower == "zh" || lower.hasPrefix("zh-hans") || lower.hasPrefix("zh-cn") {
            return "zh-Hans"
        }
        if lower == "ja" || lower.hasPrefix("ja-") {
            return "ja"
        }
        return trimmed
    }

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

    private struct ResolvedSnapshot {
        let bundle: Bundle
        let hasDedicatedLprojBundle: Bool
        let locale: Locale
        let languageCode: String
    }

    private final class CacheState: @unchecked Sendable {
        private static let maxMemoEntriesPerLanguage = 8_192

        private struct ProtectedState {
            var needsRefresh = true
            var generation: UInt64 = 0
            var missCount: UInt64 = 0
            var hasObservedLanguagePref = false
            var observedLanguagePref: String?
            var cachedLanguageCode: String?
            var cachedResolvedLanguageCode: String = Bundle.module.preferredLocalizations.first ?? "en"
            var cachedBundle: Bundle = .module
            var cachedHasDedicatedLprojBundle = false
            var cachedLocale: Locale = .autoupdatingCurrent
            var memoByLanguage: [String: [String: String]] = [:]
        }

        private struct RawCatalogState {
            var loaded = false
            var allByKey: [String: [String: String]] = [:]
            var distinctEnglishByKey: [String: String] = [:]
        }

        private let state = OSAllocatedUnfairLock(initialState: ProtectedState())
        private let rawCatalog = OSAllocatedUnfairLock(initialState: RawCatalogState())
        private var defaultsObserver: NSObjectProtocol?

        init() {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { [weak self] _ in
                self?.handleDefaultsDidChange()
            }
            OrbitDesignCacheManager.registerPurgeHook("OrbitLocalization") { [weak self] in
                self?.purgeMemoryCaches()
            }
        }

        deinit {
            if let defaultsObserver {
                NotificationCenter.default.removeObserver(defaultsObserver)
            }
        }

        private func handleDefaultsDidChange() {
            let currentPref = UserDefaults.standard.string(forKey: OrbitL10n.languageDefaultsKey)
            state.withLock { st in
                guard st.hasObservedLanguagePref else { return }
                // Ignore unrelated UserDefaults writes (slider drags, window frame saves, etc.).
                guard currentPref != st.observedLanguagePref else { return }
                st.observedLanguagePref = currentPref
                st.generation &+= 1
                st.needsRefresh = true
            }
        }

        func invalidate() {
            let currentPref = UserDefaults.standard.string(forKey: OrbitL10n.languageDefaultsKey)
            state.withLock { st in
                st.observedLanguagePref = currentPref
                st.hasObservedLanguagePref = false
                st.cachedLanguageCode = nil
                st.memoByLanguage.removeAll(keepingCapacity: true)
                st.generation &+= 1
                st.needsRefresh = true
            }
        }

        func purgeMemoryCaches() {
            state.withLock { st in
                st.memoByLanguage.removeAll(keepingCapacity: false)
            }
            rawCatalog.withLock { cat in
                cat.loaded = false
                cat.allByKey.removeAll(keepingCapacity: false)
                cat.distinctEnglishByKey.removeAll(keepingCapacity: false)
            }
        }

        var debugStats: (generation: UInt64, missCount: UInt64) {
            state.withLock { ($0.generation, $0.missCount) }
        }

        var debugMemoEntryCount: Int {
            state.withLock { st in
                st.memoByLanguage.values.reduce(0) { $0 + $1.count }
            }
        }

        func fastMemoHit(cacheKey: String) -> String? {
            state.withLock { st in
                guard !st.needsRefresh else { return nil }
                return st.memoByLanguage[st.cachedResolvedLanguageCode]?[cacheKey]
            }
        }

        func resolved() -> ResolvedSnapshot {
            if let fast = state.withLock({ st -> ResolvedSnapshot? in
                guard !st.needsRefresh else { return nil }
                return ResolvedSnapshot(
                    bundle: st.cachedBundle,
                    hasDedicatedLprojBundle: st.cachedHasDedicatedLprojBundle,
                    locale: st.cachedLocale,
                    languageCode: st.cachedResolvedLanguageCode
                )
            }) {
                return fast
            }

            let seenGeneration = state.withLock { $0.generation }
            let rawPref = UserDefaults.standard.string(forKey: OrbitL10n.languageDefaultsKey)
            let normalized = OrbitL10n.normalizePreferredLanguage(rawPref)
            let code = (normalized == "system") ? "" : normalized

            if let unchanged = state.withLock({ st -> ResolvedSnapshot? in
                guard st.cachedLanguageCode == code else { return nil }
                if st.generation == seenGeneration {
                    st.observedLanguagePref = rawPref
                    st.hasObservedLanguagePref = true
                    st.needsRefresh = false
                }
                return ResolvedSnapshot(
                    bundle: st.cachedBundle,
                    hasDedicatedLprojBundle: st.cachedHasDedicatedLprojBundle,
                    locale: st.cachedLocale,
                    languageCode: st.cachedResolvedLanguageCode
                )
            }) {
                return unchanged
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

            return state.withLock { st in
                st.cachedLanguageCode = code
                st.cachedResolvedLanguageCode = resolvedLang
                st.cachedBundle = resolvedBundle
                st.cachedHasDedicatedLprojBundle = hasDedicatedLproj
                st.cachedLocale = resolvedLocale
                if st.generation == seenGeneration {
                    st.observedLanguagePref = rawPref
                    st.hasObservedLanguagePref = true
                    st.needsRefresh = false
                }
                return ResolvedSnapshot(
                    bundle: resolvedBundle,
                    hasDedicatedLprojBundle: hasDedicatedLproj,
                    locale: resolvedLocale,
                    languageCode: resolvedLang
                )
            }
        }

        func translate(key: String, defaultValue: String) -> String {
            let isIdentityDefault = (defaultValue == key)
            let cacheKey = isIdentityDefault ? key : "\(key)\u{0000}\(defaultValue)"

            if let hit = fastMemoHit(cacheKey: cacheKey) {
                return hit
            }

            let snapshot = resolved()
            if let hit = state.withLock({ $0.memoByLanguage[snapshot.languageCode]?[cacheKey] }) {
                return hit
            }

            let resolvedValue = resolveUncached(
                key: key,
                defaultValue: defaultValue,
                isIdentityDefault: isIdentityDefault,
                snapshot: snapshot
            )

            state.withLock { st in
                st.missCount &+= 1
                var bucket = st.memoByLanguage[snapshot.languageCode] ?? [:]
                if bucket.count >= Self.maxMemoEntriesPerLanguage {
                    bucket.removeAll(keepingCapacity: true)
                }
                bucket[cacheKey] = resolvedValue
                st.memoByLanguage[snapshot.languageCode] = bucket
            }
            return resolvedValue
        }

        private func resolveUncached(
            key: String,
            defaultValue: String,
            isIdentityDefault: Bool,
            snapshot: ResolvedSnapshot
        ) -> String {
            if snapshot.hasDedicatedLprojBundle {
                return NSLocalizedString(
                    key,
                    tableName: nil,
                    bundle: snapshot.bundle,
                    value: defaultValue,
                    comment: ""
                )
            }

            // Modern `.xcstrings` compiles to `Localizable.loctable`; `String(localized:..., locale:)`
            // resolves any in-app selected language directly without requiring legacy `.lproj` folders.
            let localized = String(
                localized: String.LocalizationValue(stringLiteral: key),
                table: nil,
                bundle: snapshot.bundle,
                locale: snapshot.locale
            )
            if localized != key {
                return localized
            }

            let isEnglishLang = snapshot.languageCode == "en"
                || snapshot.languageCode.lowercased().hasPrefix("en-")
            if isEnglishLang {
                if let distinctEn = lookupEnglishRawOverride(
                    key: key,
                    includeIdentityEntry: !isIdentityDefault
                ) {
                    return distinctEn
                }
                return defaultValue
            }

            // Fallback when SwiftPM CLI (`swift test`) copies raw `Localizable.xcstrings`.
            if let rawMatch = lookupRawXcstrings(key: key, languageCode: snapshot.languageCode) {
                return rawMatch
            }
            return defaultValue
        }

        private func ensureRawCatalogLoaded() {
            if rawCatalog.withLock({ $0.loaded }) {
                return
            }
            var parsedAll: [String: [String: String]] = [:]
            var parsedDistinctEn: [String: String] = [:]
            if let url = Bundle.module.url(forResource: "Localizable", withExtension: "xcstrings"),
               let data = try? Data(contentsOf: url),
               let catalog = try? JSONDecoder().decode(XcstringsCatalog.self, from: data),
               let strings = catalog.strings {
                parsedAll.reserveCapacity(strings.count)
                for (entryKey, entry) in strings {
                    guard let locs = entry.localizations else { continue }
                    var byLang: [String: String] = [:]
                    for (lang, loc) in locs {
                        if let value = loc.stringUnit?.value {
                            byLang[lang] = value
                            if lang == "en", value != entryKey {
                                parsedDistinctEn[entryKey] = value
                            }
                        }
                    }
                    if !byLang.isEmpty {
                        parsedAll[entryKey] = byLang
                    }
                }
            }
            let finalAll = parsedAll
            let finalDistinctEn = parsedDistinctEn
            rawCatalog.withLock { cat in
                guard !cat.loaded else { return }
                cat.loaded = true
                cat.allByKey = finalAll
                cat.distinctEnglishByKey = finalDistinctEn
            }
        }

        private func lookupEnglishRawOverride(key: String, includeIdentityEntry: Bool) -> String? {
            ensureRawCatalogLoaded()
            return rawCatalog.withLock { cat in
                if let distinct = cat.distinctEnglishByKey[key] {
                    return distinct
                }
                if includeIdentityEntry, let exact = cat.allByKey[key]?["en"] {
                    return exact
                }
                return nil
            }
        }

        private func lookupRawXcstrings(key: String, languageCode: String) -> String? {
            ensureRawCatalogLoaded()
            return rawCatalog.withLock { cat in
                guard let byLang = cat.allByKey[key] else { return nil }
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
    }

    private static let cacheState = CacheState()

    internal static var _debugCacheStats: (generation: UInt64, missCount: UInt64) {
        cacheState.debugStats
    }

    internal static var _debugMemoEntryCount: Int {
        cacheState.debugMemoEntryCount
    }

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
    /// with optional in-app language override. Steady-state calls hit an O(1) per-language memo dictionary.
    public static func tr(_ key: String) -> String {
        cacheState.translate(key: key, defaultValue: key)
    }

    /// Looks up a disambiguated localization key while providing a human-readable fallback string.
    public static func tr(_ key: String, defaultValue: String) -> String {
        cacheState.translate(key: key, defaultValue: defaultValue)
    }

    public static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let locale = cacheState.resolved().locale
        let format = cacheState.translate(key: key, defaultValue: key)
        return String(format: format, locale: locale, arguments: args)
    }

    /// Formats a disambiguated localization key with a human-readable fallback format string.
    public static func fmtKey(_ key: String, defaultValue: String, _ args: CVarArg...) -> String {
        let locale = cacheState.resolved().locale
        let format = cacheState.translate(key: key, defaultValue: defaultValue)
        return String(format: format, locale: locale, arguments: args)
    }
}

// MARK: - Reactive In-App Language State (SwiftUI + AppKit NSMenu Live Reload)

/// `@MainActor @Observable` singleton tracking Orbit's active language override (`system` / `en` /
/// `zh-Hans` / `ja`) and bumping `revision` on every change so SwiftUI views and native macOS
/// `NSMenu` bars reload in-place without requiring an app restart.
@MainActor
@Observable
public final class OrbitLocalizationState {
    public static let shared = OrbitLocalizationState()

    nonisolated public static let didChangeNotification = Notification.Name("dev.orbit.localization.didChange")
    nonisolated public static let supportedLanguageCodes: [String] = ["system", "en", "zh-Hans", "ja"]

    /// Normalized preference: `"system"`, `"en"`, `"zh-Hans"`, `"ja"`, or a trimmed BCP-47 tag.
    public private(set) var preferredLanguage: String
    /// Monotonically incremented whenever the language selection changes so SwiftUI views and
    /// AppKit observers reading `revision` update immediately.
    public private(set) var revision: UInt64 = 0

    @ObservationIgnored
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: OrbitL10n.languageDefaultsKey)
        self.preferredLanguage = OrbitL10n.normalizePreferredLanguage(stored)
    }

    public static func normalizeLanguageCode(_ raw: String) -> String {
        OrbitL10n.normalizePreferredLanguage(raw)
    }

    /// Updates `preferredLanguage`, persists to `UserDefaults` (`""` for `"system"` to stay 100%
    /// compatible with iOS `OrbitIosStore`), invalidates `OrbitL10n`'s cache, bumps `revision`,
    /// and posts `OrbitLocalizationState.didChangeNotification`.
    public func setLanguage(_ code: String) {
        let normalized = Self.normalizeLanguageCode(code)
        let storedValue = (normalized == "system") ? "" : normalized
        let previousStored = defaults.string(forKey: OrbitL10n.languageDefaultsKey)
        let changed = (preferredLanguage != normalized) || (previousStored != storedValue)

        defaults.set(storedValue, forKey: OrbitL10n.languageDefaultsKey)
        OrbitL10n.invalidateCache()

        if preferredLanguage != normalized {
            preferredLanguage = normalized
        }
        if changed {
            revision &+= 1
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    /// Re-reads `UserDefaults` (e.g. after Cloud Sync or external preference import) and bumps
    /// `revision` if the effective language changed.
    public func refreshFromDefaults() {
        let normalized = OrbitL10n.normalizePreferredLanguage(
            defaults.string(forKey: OrbitL10n.languageDefaultsKey)
        )
        OrbitL10n.invalidateCache()
        guard preferredLanguage != normalized else { return }
        preferredLanguage = normalized
        revision &+= 1
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    /// Reactive effective `Locale` (subscribes SwiftUI observers to `revision`).
    public var effectiveLocale: Locale {
        _ = revision
        return OrbitL10n.effectiveLocale
    }

    /// Reactive resolved language identifier (`en`, `zh-Hans`, `ja`, etc.).
    public var resolvedLanguageCode: String {
        _ = revision
        return OrbitL10n.resolvedLanguageCode
    }

    /// Reactive `OrbitL10n.tr(_:)` wrapper subscribing SwiftUI views to in-place language swaps.
    public func tr(_ key: String) -> String {
        _ = revision
        return OrbitL10n.tr(key)
    }

    /// Reactive `OrbitL10n.tr(_:defaultValue:)` wrapper subscribing SwiftUI views to in-place swaps.
    public func tr(_ key: String, defaultValue: String) -> String {
        _ = revision
        return OrbitL10n.tr(key, defaultValue: defaultValue)
    }
}
