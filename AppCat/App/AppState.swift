import Foundation
import KeyboardShortcuts
import Observation
import os

@Observable
@MainActor
final class AppState {
    @ObservationIgnored private let appUsageStore: AppUsageFileStore
    /// Normalized URL — used for rule matching, history, picker display, and suggestion analysis.
    var pendingURL: URL?
    /// Extra URLs from one system open request, usually multi-file opens from Finder.
    /// The first item still lives in `pendingURL` to preserve the existing picker flow.
    var pendingAdditionalURLs: [URL] = []
    /// URLs that should be launched. For wrapped links and shortcut files, this can differ
    /// from the display/rule-matching URLs stored in `pendingURL` and `pendingAdditionalURLs`.
    var pendingLaunchURLs: [URL] = []
    var pendingSourceBundleIDs: Set<String> = []
    var pendingURLTitle: String?
    var browsers: [InstalledBrowser] = []
    var apps: [InstalledApp] = []
    var lastOpenedURL: String?
    var isPickerVisible: Bool = false
    /// True after `showPicker` starts and before the panel is ordered front (deactivation wait).
    /// Dock reopen and scheduled main-window opens key off `isPickerVisible` only.
    var isPickerPresentationPending: Bool = false
    var isDefaultBrowser: Bool = false
    var isDefaultWebFileHandler: Bool = false
    var isSettingDefaultBrowser: Bool = false
    var isSettingDefaultWebFileHandler: Bool = false
    var focusedBrowserIndex: Int = 0

    var urlRules: [URLRule] = []
    var history: [HistoryEntry] = []
    var suggestions: [RuleSuggestion] = []
    var appUsage: [String: AppUsage] = [:]
    /// Trailing-seven-day successful manual picker selections, snapshotted per session.
    var manualPickerTargetCounts: [String: Int] = [:]
    /// Most-recently-used window order, snapshotted per session so a background app stealing focus
    /// mid-session cannot reshuffle the row under the user's focused tile.
    var manualPickerWindowRanks: [String: Int] = [:]
    /// Identity that was frontmost when the current session opened — the tile the switcher skips
    /// past to land on the previous window.
    var manualPickerFrontmostKey: String?
    var recentLinksCount: Int = 3
    /// Show running apps without open windows in the switcher (dimmed group).
    var showWindowlessApps: Bool = true
    /// Include menu-bar / background apps (`.accessory` / `.prohibited`) in the switcher.
    var showBackgroundApps: Bool = false
    var pickerLayout: PickerLayout = .horizontal
    var pickerScale: Double = PickerScale.defaultValue
    var handoffAnimationStyle: HandoffAnimationStyle = .full
    var selectWithNumberKeys: Bool = true
    var pickerActivationMode: PickerActivationMode = .toggleShortcut
    var pickerServiceKey: PickerServiceKey = .off
    var pickerServiceTapCount: PickerServiceTapCount = .two
    var pickerServiceTapInterval: TimeInterval = PickerActivationSettings.defaultValue.serviceTapInterval
    var hasInputMonitoringPermission = PickerActivationPermission.hasInputMonitoring
    var hasAccessibilityPermission = PickerActivationPermission.hasAccessibility
    var hiddenPickerAppIDs: Set<String> = []
    var pickerItemsSnapshot: [PickerItem] = []
    var pickerInvocationSource: PickerInvocationSource = .linkRouting
    var runningAppBundleIDs: Set<String> = []
    /// Lightweight, live representations of currently running apps. These make a newly launched
    /// app available to the switcher immediately (before the slower installed-app rescan lands)
    /// and carry the app's current runtime icon.
    var runningAppsByBundleID: [String: InstalledApp] = [:]
    /// Bundle IDs of running apps with `.regular` activation policy (Dock apps). Menu-bar
    /// (`.accessory`) and background (`.prohibited`) apps are excluded — the switcher filters by this.
    var regularAppBundleIDs: Set<String> = []
    var runningWindowsByAppID: [String: [AppWindowTarget]] = [:]
    var frontmostAppBundleID: String?
    var appActivityUpdatedAt: Date?
    var appWindowActivityUpdatedAt: Date?
    var appLanguage: AppLanguage = .default
    var mainWindowSection: MainWindowSection = .overview

    var cachedRunningBundleIDs: Set<String>? {
        appActivityUpdatedAt == nil ? nil : runningAppBundleIDs
    }

    var cachedWindowsByAppID: [String: [AppWindowTarget]]? {
        appWindowActivityUpdatedAt == nil ? nil : runningWindowsByAppID
    }

    var isManualPickerPresentation: Bool {
        pickerInvocationSource.isManualPresentation
    }

    /// Session started (possibly still waiting to order front) or already on screen.
    var isPickerSessionActive: Bool {
        isPickerVisible || isPickerPresentationPending
    }

    var showsPickerIncognitoHint: Bool {
        pickerInvocationSource == .linkRouting && pendingURL != nil && pendingURL?.isFileURL != true
    }

    var visibleBrowsers: [InstalledBrowser] {
        browsers.filter { $0.isVisible && !$0.isIgnored }.sorted { $0.sortOrder < $1.sortOrder }
    }

    var pickerBrowsers: [InstalledBrowser] {
        browsers
            .filter { browser in
                !browser.isIgnored && (browser.isVisible || browser.profiles.contains(where: { $0.isVisible }))
            }
            .sorted { $0.sortOrder < $1.sortOrder }
    }

    var ignoredBrowsers: [InstalledBrowser] {
        browsers.filter(\.isIgnored).sorted { $0.sortOrder < $1.sortOrder }
    }

    var visibleApps: [InstalledApp] {
        apps.filter(\.isVisible).sorted { $0.sortOrder < $1.sortOrder }
    }

    /// All apps sorted by usage frequency (most-used first), then alphabetically.
    var appsByFrequency: [InstalledApp] {
        apps.sorted { lhs, rhs in
            let lc = appUsage[lhs.id]?.count ?? 0
            let rc = appUsage[rhs.id]?.count ?? 0
            if lc != rc { return lc > rc }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    /// User-installed apps, most-used first — the top section of the Apps screen. Apps that
    /// declare no file support sink to the bottom (still ranked by use among themselves).
    var installedApps: [InstalledApp] {
        let installed = appsByFrequency.filter { !$0.isSystemApp }
        return installed.filter(\.declaresFileSupport) + installed.filter { !$0.declaresFileSupport }
    }

    var pickerActivationSettings: PickerActivationSettings {
        PickerActivationSettings(
            mode: pickerActivationMode,
            serviceKey: pickerServiceKey,
            serviceTapCount: pickerServiceTapCount,
            serviceTapInterval: pickerServiceTapInterval,
            toggleShortcut: PickerToggleShortcut(
                KeyboardShortcuts.getShortcut(for: .openPickerManually)
            )
        )
    }

    /// Apple / system apps, alphabetical — the bottom section of the Apps screen. These stay
    /// out of the frequency race so they don't crowd out the apps you actually route to; and,
    /// like the installed list, file-less apps sink below the ones that open files.
    var systemApps: [InstalledApp] {
        let system = apps.filter(\.isSystemApp)
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        return system.filter(\.declaresFileSupport) + system.filter { !$0.declaresFileSupport }
    }

    /// Persist exact format overrides plus the user's universal-editor capability.
    func updateAppFormats(appID: String, customFormats: [String]?, handlesAllFiles: Bool) {
        guard let idx = apps.firstIndex(where: { $0.id == appID }) else { return }
        apps[idx].customFormats = customFormats
        apps[idx].handlesAllFiles = handlesAllFiles
        AppConfigStorage.shared.save(apps)
    }

    /// Record one use of an app as an open target and persist the running tally.
    func recordAppUsage(_ bundleID: String) {
        var entry = appUsage[bundleID] ?? AppUsage(count: 0, lastUsed: Date())
        entry.count += 1
        entry.lastUsed = Date()
        appUsage[bundleID] = entry
        appUsageStore.save(appUsage)
    }

    init(appUsageStore: AppUsageFileStore = .usage) {
        self.appUsageStore = appUsageStore
        SettingsStorage.shared.applyLanguagePreference()
        loadSettings()
        appUsage = appUsageStore.load()
        Log.app.debug("AppState initialized")
    }

    /// Reads every stored setting; also called when `appcat settings set` changed one.
    func loadSettings() {
        lastOpenedURL = SettingsStorage.shared.lastURL
        recentLinksCount = SettingsStorage.shared.recentLinksCount
        pickerLayout = .horizontal
        pickerScale = SettingsStorage.shared.pickerScale
        handoffAnimationStyle = SettingsStorage.shared.handoffAnimationStyle
        selectWithNumberKeys = SettingsStorage.shared.selectWithNumberKeys
        pickerActivationMode = SettingsStorage.shared.pickerActivationMode
        pickerServiceKey = SettingsStorage.shared.pickerServiceKey
        pickerServiceTapCount = SettingsStorage.shared.pickerServiceTapCount
        pickerServiceTapInterval = SettingsStorage.shared.pickerServiceTapInterval
        hiddenPickerAppIDs = SettingsStorage.shared.hiddenPickerAppIDs
        appLanguage = SettingsStorage.shared.appLanguage
        showWindowlessApps = SettingsStorage.shared.showWindowlessApps
        showBackgroundApps = SettingsStorage.shared.showBackgroundApps
    }

    var pendingDisplayURLs: [URL] {
        guard let pendingURL else { return [] }
        return [pendingURL] + pendingAdditionalURLs
    }

    var launchURLsForPendingOpen: [URL] {
        let displayURLs = pendingDisplayURLs
        guard !pendingLaunchURLs.isEmpty, pendingLaunchURLs.count == displayURLs.count else {
            return displayURLs
        }
        return pendingLaunchURLs
    }

    var routingApps: [InstalledApp] {
        apps.filter { canRouteToNativeApp($0.id) }
    }

    func canRouteToNativeApp(_ bundleID: String) -> Bool {
        (pendingDisplayURLs + launchURLsForPendingOpen).allSatisfy {
            AppDefinition.allowsNativeApp(for: $0, targetBundleID: bundleID, sourceBundleIDs: pendingSourceBundleIDs)
        }
    }

    func setPendingOpen(displayURLs: [URL], launchURLs: [URL], sourceBundleIDs: Set<String> = []) {
        guard let firstDisplayURL = displayURLs.first else {
            clearPendingOpen()
            return
        }

        let normalizedLaunchURLs = launchURLs.count == displayURLs.count ? launchURLs : displayURLs
        pendingSourceBundleIDs = sourceBundleIDs
        pendingURL = firstDisplayURL
        pendingAdditionalURLs = Array(displayURLs.dropFirst())
        pendingLaunchURLs = normalizedLaunchURLs
        pendingURLTitle = nil
    }

    func clearPendingOpen() {
        pendingSourceBundleIDs = []
        pendingURL = nil
        pendingAdditionalURLs = []
        pendingLaunchURLs = []
        pendingURLTitle = nil
    }

    func setPickerScale(_ value: Double) {
        let clampedValue = PickerScale.clamped(value)
        pickerScale = clampedValue
        SettingsStorage.shared.pickerScale = clampedValue
    }

    func setHandoffAnimationStyle(_ value: HandoffAnimationStyle) {
        handoffAnimationStyle = value
        SettingsStorage.shared.handoffAnimationStyle = value
    }

    func setSelectWithNumberKeys(_ value: Bool) {
        selectWithNumberKeys = value
        SettingsStorage.shared.selectWithNumberKeys = value
    }

    func setPickerActivationMode(_ mode: PickerActivationMode) {
        pickerActivationMode = mode
        SettingsStorage.shared.pickerActivationMode = mode
        notifyPickerActivationSettingsChanged()
    }

    func setPickerServiceKey(_ key: PickerServiceKey) {
        pickerServiceKey = key
        SettingsStorage.shared.pickerServiceKey = key
        notifyPickerActivationSettingsChanged()
    }

    func setPickerServiceTapCount(_ count: PickerServiceTapCount) {
        pickerServiceTapCount = count
        SettingsStorage.shared.pickerServiceTapCount = count
        notifyPickerActivationSettingsChanged()
    }

    func setShowWindowlessApps(_ value: Bool) {
        showWindowlessApps = value
        SettingsStorage.shared.showWindowlessApps = value
    }

    func setShowBackgroundApps(_ value: Bool) {
        showBackgroundApps = value
        SettingsStorage.shared.showBackgroundApps = value
    }

    func setHiddenPickerAppIDs(_ ids: Set<String>) {
        hiddenPickerAppIDs = ids
        SettingsStorage.shared.hiddenPickerAppIDs = ids
    }

    func refreshPickerActivationSettings() {
        notifyPickerActivationSettingsChanged()
    }

    func refreshPickerPermissions(
        inputMonitoring: Bool = PickerActivationPermission.hasInputMonitoring,
        accessibility: Bool = PickerActivationPermission.hasAccessibility
    ) {
        hasInputMonitoringPermission = inputMonitoring
        hasAccessibilityPermission = accessibility
    }

    private func notifyPickerActivationSettingsChanged() {
        NotificationCenter.default.post(name: .pickerActivationSettingsChanged, object: nil)
    }
}
