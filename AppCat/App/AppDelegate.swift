import AppKit
import KeyboardShortcuts
import os
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    let browserManager = BrowserManager()
    let appManager = AppManager()
    let urlRulesManager = URLRulesManager()
    let defaultBrowserManager = DefaultBrowserManager()
    let pickerCoordinator = PickerCoordinator()
    let historyManager = HistoryManager()
    let suggestionsManager = SuggestionsManager()
    let statsManager = StatsManager()
    lazy var updaterManager = UpdaterManager { [weak self] in
        guard let state = self?.appState else { return false }
        return state.isPickerSessionActive || state.pendingURL != nil
            || state.isSettingDefaultBrowser || state.isSettingDefaultWebFileHandler
    }
    let windowActivationTracker = WindowActivationTracker()
    lazy var appActivityMonitor = AppActivityMonitor(
        appState: appState,
        activationTracker: windowActivationTracker,
        observesAppWindows: true
    )
    let pickerActivationListener = PickerActivationListener()
    private var mainWindowController: MainWindowController?
    private var openMainWindowObserver: NSObjectProtocol?
    private var pickerActivationSettingsObserver: NSObjectProtocol?
    private var shortcutDidChangeObserver: NSObjectProtocol?
    private var shortcutRecorderActiveObserver: NSObjectProtocol?
    /// Scheduled "open the main window" work. Stored so an incoming URL or a manual picker can
    /// cancel it outright instead of racing the fire-time guard.
    private var pendingMainWindowOpen: DispatchWorkItem?
    /// Toggle/service pickers wait for a fresh off-main AX window pass. The token prevents a late
    /// completion from presenting after a second trigger cancelled the session or a URL arrived.
    private var pendingManualPickerPresentationID: UUID?
    let commitModifierWatcher = PickerCommitModifierWatcher()
    /// Shortcut presses that arrived while a toggle session was still waiting on its window
    /// enumeration, applied once the session exists.
    private var pendingManualPickerAdvances = 0
    /// The activation modifiers came back up before the session was presentable; commit on arrival.
    private var pendingManualPickerCommit = false
    /// A mouse click inside hold-to-switch commits the target immediately. Any queued Tab step from
    /// that same hold gesture must not create a new picker while Option is still down.
    private var suppressHoldPickerUntilOptionRelease = false
    /// URLs can arrive before `applicationDidFinishLaunching` loads browsers/rules/apps (the
    /// launch kAEGetURL event is delivered right after `applicationWillFinishLaunching`). Buffer
    /// them until launch configuration is ready, then flush.
    private var isLaunchConfigured = false
    private var bufferedLaunchRequests: [(urls: [URL], sourceBundleIDs: Set<String>)] = []
    /// `appcat` re-posts a request until answered; each id is handled once.
    var handledCLIRequestIDs = Set<String>()

    override init() {
        super.init()
        pickerCoordinator.onHoldPickerMouseSelection = { [weak self] in
            self?.suppressHoldPickerUntilOptionRelease = NSEvent.modifierFlags.contains(.option)
        }
        pickerCoordinator.onPickerMousePress = { [weak self] in
            guard let self else { return }
            // Once the mouse owns a gesture, modifier release must not commit another item.
            self.commitModifierWatcher.disarm()
            self.pendingManualPickerCommit = false
            if self.appState.pickerInvocationSource == .holdOptionTab {
                self.suppressHoldPickerUntilOptionRelease = true
            }
        }
    }

    // MARK: - Lifecycle

    func applicationWillFinishLaunching(_: Notification) {
        // Register before launch completes so the URL that launched the app is delivered as an
        // event (ahead of didFinishLaunching) instead of racing the post-launch timers.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_: Notification) {
        #if DEV_BUILD
            if configureUITestSessionIfRequested() {
                return
            }
        #endif

        openMainWindowObserver = NotificationCenter.default.addObserver(
            forName: .openMainWindow,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.openMainWindow()
            }
        }
        pickerActivationSettingsObserver = NotificationCenter.default.addObserver(
            forName: .pickerActivationSettingsChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pickerActivationListener.refresh(settings: self.appState.pickerActivationSettings)
            }
        }
        // Recording a new toggle shortcut changes which key the tap has to claim.
        shortcutDidChangeObserver = NotificationCenter.default.addObserver(
            forName: .keyboardShortcutByNameDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pickerActivationListener.refresh(settings: self.appState.pickerActivationSettings)
            }
        }
        // Release the shortcut while a recorder is open, so the user can type over it.
        shortcutRecorderActiveObserver = NotificationCenter.default.addObserver(
            forName: .keyboardShortcutRecorderActiveStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let isActive = notification.userInfo?["isActive"] as? Bool ?? false
            Task { @MainActor [weak self] in
                self?.pickerActivationListener.setRecordingShortcut(isActive)
            }
        }

        browserManager.refreshBrowsers(into: appState)
        appManager.refreshApps(into: appState)
        urlRulesManager.load(into: appState)
        defaultBrowserManager.checkIsDefault(state: appState)
        historyManager.load(into: appState)
        statsManager.load()
        statsManager.backfillIfNeeded(history: appState.history, rules: appState.urlRules)
        appActivityMonitor.start()
        // Rescan installed apps when running apps launch/terminate (debounced) — the switcher
        // hotkey no longer rescans, so this keeps the app list current in the background.
        appActivityMonitor.onAppListChanged = { [weak self] in
            guard let self else { return }
            // Browsers first: the app scan excludes the current browser list.
            self.browserManager.refreshBrowsers(into: self.appState)
            self.appManager.refreshAppsInBackground(into: self.appState)
        }
        appActivityMonitor.onManualPickerNeedsRefresh = { [weak self] in
            self?.pickerCoordinator.refreshManualPickerSession()
        }
        pickerCoordinator.historyManager = historyManager
        pickerCoordinator.suggestionsManager = suggestionsManager
        pickerCoordinator.statsManager = statsManager
        pickerCoordinator.windowActivationTracker = windowActivationTracker
        suggestionsManager.loadCached(into: appState)
        suggestionsManager.analyseIfNeeded(state: appState)
        _ = updaterManager

        GlobalShortcuts.migrateLegacyDefaultsIfNeeded()
        configurePickerActivationListener()

        // Fallback path only. When the event tap is running it swallows the shortcut before the
        // Carbon hotkey is ever dispatched, so this fires solely when the tap is unavailable —
        // most often because Input Monitoring has not been granted. Lower priority than the tap
        // (any other app may hold the same combination), but better than doing nothing.
        // Key *down*, so the window enumeration and the modifier watcher both start one key event
        // earlier and a repeated press steps immediately. `.reopenLastPicker` stays on key up.
        KeyboardShortcuts.onKeyDown(for: .openPickerManually) { [weak self] in
            guard let self, self.appState.pickerActivationMode == .toggleShortcut else { return }
            self.openPickerManually(source: .toggleShortcut)
            self.pickerActivationListener.beginToggleRepeatWithoutEventTap()
        }
        KeyboardShortcuts.onKeyUp(for: .reopenLastPicker) { [weak self] in
            guard let self, let last = self.appState.lastOpenedURL else { return }
            self.pickerCoordinator.reopenURL(last, state: self.appState)
        }

        Log.app.info("AppCat launched")

        // Register the plain-launch fallback BEFORE flushing buffered URLs — order matters.
        // If the app was cold-launched to service a link/file, flushing routes it synchronously
        // and `handleIncomingURLs` cancels this scheduled open at its top. The auto-route path
        // clears `pendingURL` synchronously, so if we flushed first this fallback's fire-time
        // guard would later see clean state (pendingURL == nil, no picker) and still pop the
        // main window over the routed link.
        scheduleMainWindowOpen(section: .overview, delay: 0.35)

        // Launch configuration is ready — release any URLs that arrived during launch.
        isLaunchConfigured = true
        flushBufferedLaunchURLs()
        startCLIListener()

        // Pre-build the picker panel + SwiftUI hierarchy so the first link click doesn't pay
        // view-graph construction. Deferred so it never competes with launch URL handling.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.pickerCoordinator.prewarmPicker(state: self.appState)
        }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        guard appState.pendingURL == nil, !appState.isPickerVisible else {
            // A picker/routing session is active — don't promote to .regular or steal focus.
            return true
        }

        openMainWindow()
        return true
    }

    func applicationDidBecomeActive(_: Notification) {
        #if DEV_BUILD
            pickerCoordinator.diagnostics?.record("app.didBecomeActive")
            Log.picker.notice(
                "[DEBUG-picker-ordering] app.didBecomeActive.begin appActive=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue) sessionActive=\(self.appState.isPickerSessionActive) stateVisible=\(self.appState.isPickerVisible)"
            )
        #endif
        appState.refreshPickerPermissions()
        pickerActivationListener.refresh(settings: appState.pickerActivationSettings)
        let shouldRestoreRegularPolicy = PickerPanelInteractionPolicy.shouldRestoreRegularPolicy(
            isPickerVisible: appState.isPickerVisible,
            isMainWindowVisibleOnActiveSpace: MainWindowActivation.isMainWindowVisibleOnActiveSpace
        )
        #if DEV_BUILD
            Log.picker.notice(
                "[DEBUG-picker-ordering] app.didBecomeActive.restoreDecision restoreRegular=\(shouldRestoreRegularPolicy) policy=\(NSApp.activationPolicy().rawValue)"
            )
        #endif
        if shouldRestoreRegularPolicy {
            NSApp.setActivationPolicy(.regular)
        }
        #if DEV_BUILD
            Log.picker.notice(
                "[DEBUG-picker-ordering] app.didBecomeActive.end appActive=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue) sessionActive=\(self.appState.isPickerSessionActive) stateVisible=\(self.appState.isPickerVisible)"
            )
        #endif
    }

    func applicationWillTerminate(_: Notification) {
        if let openMainWindowObserver {
            NotificationCenter.default.removeObserver(openMainWindowObserver)
        }
        if let pickerActivationSettingsObserver {
            NotificationCenter.default.removeObserver(pickerActivationSettingsObserver)
        }
        if let shortcutDidChangeObserver {
            NotificationCenter.default.removeObserver(shortcutDidChangeObserver)
        }
        if let shortcutRecorderActiveObserver {
            NotificationCenter.default.removeObserver(shortcutRecorderActiveObserver)
        }
        pickerActivationListener.stop()
        commitModifierWatcher.disarm()
        appActivityMonitor.stop()
        HistoryStorage.shared.flush()
        StatsStorage.shared.flush()
        AppUsageFileStore.usage.flush()
    }

    func openMainWindow() {
        if mainWindowController == nil {
            Log.app.info("Creating main window controller")
            mainWindowController = MainWindowController(
                appState: appState,
                browserManager: browserManager,
                appManager: appManager,
                urlRulesManager: urlRulesManager,
                defaultBrowserManager: defaultBrowserManager,
                pickerCoordinator: pickerCoordinator,
                historyManager: historyManager,
                suggestionsManager: suggestionsManager,
                statsManager: statsManager,
                updaterManager: updaterManager
            )
        }

        Log.app.info("Opening main window")
        mainWindowController?.show()
    }

    private func scheduleMainWindowOpen(section: MainWindowSection? = nil, delay: TimeInterval) {
        cancelScheduledMainWindowOpen()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingMainWindowOpen = nil
            // Second line of defense — the primary one is explicit cancellation on incoming URLs.
            guard self.appState.pendingURL == nil, !self.appState.isPickerVisible else {
                Log.app.info(
                    "Skipping scheduled main window open: hasPendingURL=\(self.appState.pendingURL != nil, privacy: .public), pickerVisible=\(self.appState.isPickerVisible, privacy: .public)"
                )
                return
            }
            guard self.mainWindowController?.window?.isVisible != true else {
                Log.app.info("Scheduled main window open focused existing window")
                MainWindowActivation.focusMainWindowIfAvailable()
                return
            }
            if let section {
                self.appState.mainWindowSection = section
            }
            Log.app.info("Scheduled main window open will create/show window")
            self.openMainWindow()
        }
        pendingMainWindowOpen = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelScheduledMainWindowOpen() {
        pendingMainWindowOpen?.cancel()
        pendingMainWindowOpen = nil
    }

    // MARK: - Global Shortcuts

    private func configurePickerActivationListener() {
        pickerActivationListener.onHoldStep = { [weak self] delta in
            self?.cycleManualPicker(delta: delta)
        }
        pickerActivationListener.onHoldRelease = { [weak self] in
            self?.openFocusedManualPickerItem()
        }
        pickerActivationListener.onServiceKeyTrigger = { [weak self] in
            self?.openPickerManually(source: .serviceKey)
        }
        pickerActivationListener.onToggleShortcut = { [weak self] in
            self?.openPickerManually(source: .toggleShortcut)
        }
        pickerActivationListener.onToggleShortcutRepeat = { [weak self] in
            // A held shortcut only steps a picker that is up or on its way; it never reopens one.
            guard let self,
                  self.appState.isPickerSessionActive || self.pendingManualPickerPresentationID != nil
            else { return }
            self.openPickerManually(source: .toggleShortcut)
        }
        pickerActivationListener.refresh(settings: appState.pickerActivationSettings)
    }

    /// Show the manual app/window switcher.
    private func openPickerManually(source: PickerInvocationSource) {
        switch PickerManualActivationPolicy.action(
            isPickerVisible: appState.isPickerSessionActive,
            isPresentationPending: pendingManualPickerPresentationID != nil,
            advancesOnRepeat: source.advancesFocusOnRepeatedInvocation,
            isLinkRoutingSessionActive: appState.pendingURL != nil
                || (appState.isPickerSessionActive && appState.pickerInvocationSource == .linkRouting)
        ) {
        case .ignore:
            return
        case let .advanceFocus(delta):
            advanceManualPickerFocus(delta: delta)
            return
        case .confirmFocusedItem:
            pickerCoordinator.openFocusedItem(state: appState)
            return
        case .cancelPendingPresentation:
            pendingManualPickerPresentationID = nil
            appState.pickerInvocationSource = .linkRouting
            return
        case .presentPicker:
            break
        }

        armCommitModifierWatcher(for: source)
        presentManualPicker(source: source)
    }

    /// A press that lands before the session exists (during the window-enumeration wait) is banked
    /// and applied the moment it does, so a fast double-tap still lands two windows back.
    private func advanceManualPickerFocus(delta: Int) {
        guard appState.isPickerSessionActive else {
            pendingManualPickerAdvances += delta
            return
        }
        pickerCoordinator.moveFocus(delta: delta, state: appState)
    }

    private func armCommitModifierWatcher(for source: PickerInvocationSource) {
        pendingManualPickerCommit = false
        commitModifierWatcher.disarm()
        guard source == .toggleShortcut,
              let modifiers = PickerCommitModifierPolicy.watchedModifiers(
                  for: KeyboardShortcuts.getShortcut(for: .openPickerManually)
              )
        else { return }

        commitModifierWatcher.isSessionAlive = { [weak self] in
            guard let self else { return false }
            return PickerCommitModifierPolicy.isToggleSessionAlive(
                invocationSource: self.appState.pickerInvocationSource,
                isPickerSessionActive: self.appState.isPickerSessionActive,
                isManualPresentationPending: self.pendingManualPickerPresentationID != nil
            )
        }
        commitModifierWatcher.onCommit = { [weak self] in
            guard let self else { return }
            guard self.appState.isPickerSessionActive else {
                // Released before the panel could be presented. Commit as soon as the pending
                // presentation lands, which closes the session without ever ordering the panel
                // front — a quick ⌥Tab tap switches with no flash, exactly like ⌘Tab.
                self.pendingManualPickerCommit = true
                return
            }
            self.pickerCoordinator.openFocusedItem(state: self.appState)
        }
        commitModifierWatcher.arm(watching: modifiers)
    }

    private func cycleManualPicker(delta: Int) {
        #if DEV_BUILD
            pickerCoordinator.diagnostics?.record("shortcut.holdStep", detail: "delta=\(delta) suppressed=\(suppressHoldPickerUntilOptionRelease)")
        #endif
        guard appState.pendingURL == nil else { return }
        let stepAction = PickerHoldGestureSuppressionPolicy.stepAction(
            isSuppressedUntilOptionRelease: suppressHoldPickerUntilOptionRelease
        )
        guard stepAction == .handle else {
            Log.picker.debug("Ignored hold picker step after mouse selection until Option release")
            return
        }
        if !appState.isPickerSessionActive {
            presentManualPicker(source: .holdOptionTab)
        } else if appState.pickerInvocationSource == .holdOptionTab {
            pickerCoordinator.reassertPickerVisibility(state: appState)
        }
        guard appState.pickerInvocationSource == .holdOptionTab else { return }
        pickerCoordinator.moveFocus(delta: delta, state: appState)
    }

    private func openFocusedManualPickerItem() {
        #if DEV_BUILD
            pickerCoordinator.diagnostics?.record("shortcut.optionRelease", detail: "suppressed=\(suppressHoldPickerUntilOptionRelease)")
        #endif
        switch PickerHoldGestureSuppressionPolicy.releaseAction(
            isSuppressedUntilOptionRelease: suppressHoldPickerUntilOptionRelease,
            invocationSource: appState.pickerInvocationSource,
            isPickerSessionActive: appState.isPickerSessionActive
        ) {
        case .clearSuppression:
            suppressHoldPickerUntilOptionRelease = false
            Log.picker.debug("Cleared hold picker mouse-selection suppression on Option release")
        case .openFocusedItem:
            pickerCoordinator.openFocusedItem(state: appState)
        case .ignore:
            break
        }
    }

    private func presentManualPicker(source: PickerInvocationSource) {
        #if DEV_BUILD
            pickerCoordinator.diagnostics?.record("manual.request", detail: "source=\(String(describing: source))")
        #endif
        cancelScheduledMainWindowOpen()
        pendingManualPickerPresentationID = nil
        pendingManualPickerAdvances = 0
        appActivityMonitor.refreshRunningApplications()
        appState.clearPendingOpen()
        appState.pickerInvocationSource = source

        if source.requiresFreshSnapshotBeforePresentation {
            let presentationID = UUID()
            pendingManualPickerPresentationID = presentationID
            appActivityMonitor.refreshWindowsForPickerPresentation { [weak self] in
                guard let self,
                      self.pendingManualPickerPresentationID == presentationID,
                      self.appState.pickerInvocationSource == source
                else { return }
                self.pendingManualPickerPresentationID = nil
                self.pickerCoordinator.showPicker(state: self.appState)
                self.drainPendingManualPickerInput()
            }
            return
        }

        if appState.cachedWindowsByAppID == nil {
            // Hold-⌥Tab must appear immediately after the chord. Warm the next snapshot off-main
            // instead of blocking the first presentation on synchronous Accessibility IPC.
            appActivityMonitor.refreshWindowSnapshotForPicker()
        }
        pickerCoordinator.showPicker(state: appState)
    }

    /// Applies steps and a release that arrived while the session was still being built.
    private func drainPendingManualPickerInput() {
        if pendingManualPickerAdvances != 0 {
            pickerCoordinator.moveFocus(delta: pendingManualPickerAdvances, state: appState)
            pendingManualPickerAdvances = 0
        }
        guard pendingManualPickerCommit else { return }
        pendingManualPickerCommit = false
        pickerCoordinator.openFocusedItem(state: appState)
    }

    // MARK: - URL Handling

    func application(_: NSApplication, open urls: [URL]) {
        handleIncomingURLs(urls, sourceBundleIDs: Self.senderBundleIDs(from: NSAppleEventManager.shared().currentAppleEvent))
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReply _: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let rawURL = URL(string: urlString)
        else {
            Log.app.error("Received invalid URL event")
            return
        }

        handleIncomingURLs([rawURL], sourceBundleIDs: Self.senderBundleIDs(from: event))
    }

    static func senderBundleIDs(from event: NSAppleEventDescriptor?) -> Set<String> {
        guard let pid = event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
              pid > 0,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return [] }
        return [bundleID]
    }

    func handleIncomingURLs(_ rawURLs: [URL], sourceBundleIDs: Set<String> = []) {
        #if DEV_BUILD
            pickerCoordinator.diagnostics?.record("routing.received", detail: "count=\(rawURLs.count)")
        #endif
        guard !rawURLs.isEmpty else { return }

        // A routing request supersedes any scheduled main-window open — cancel it outright so a
        // late-firing timer can never pop the main window over the picker.
        prepareForIncomingRouting()

        guard isLaunchConfigured else {
            // Launch config (browsers/rules/apps) isn't loaded yet — routing now would misfire.
            bufferedLaunchRequests.append((rawURLs, sourceBundleIDs))
            Log.app.info("Buffered \(rawURLs.count) URL(s) until launch configuration completes")
            return
        }

        let incomingURLs = rawURLs.map(normalizeIncomingURL)
        let displayURLs = incomingURLs.map(\.displayURL)
        let launchURLs = incomingURLs.map(\.launchURL)
        guard let url = displayURLs.first else { return }

        appState.pickerInvocationSource = .linkRouting
        appState.setPendingOpen(displayURLs: displayURLs, launchURLs: launchURLs, sourceBundleIDs: sourceBundleIDs)

        if rawURLs.count > 1 {
            Log.app.info("Received \(rawURLs.count) URL(s); primary: \(url.absoluteString)")
        } else {
            Log.app.info("Received URL: \(url.absoluteString)")
        }

        // Check URL rules before showing picker. Multi-file opens use the first file/URL
        // as the routing signal, then launch the full batch in the chosen browser.
        if let match = urlRulesManager.findMatch(
            for: url,
            browsers: appState.browsers,
            apps: appState.routingApps,
            rules: appState.urlRules.filter { $0.targetType != .app || appState.canRouteToNativeApp($0.browserID) },
            sourceBundleIDs: sourceBundleIDs,
            signInLink: URLUnwrapper.signInLink(launchURLs.first)
        ) {
            let source = OpenSource.autoRoute(ruleID: match.ruleID)
            switch match {
            case let .browser(browser, profile, _):
                pickerCoordinator.openURL(with: browser, profile: profile, state: appState, source: source)
                return
            case let .app(app, _):
                pickerCoordinator.openURL(with: app, state: appState, source: source)
                return
            }
        }

        pickerCoordinator.showPicker(state: appState)
    }

    /// Startup links share one picker batch; retain every sender restriction for that batch.
    static func mergeBufferedRequests(_ requests: [(urls: [URL], sourceBundleIDs: Set<String>)])
        -> (urls: [URL], sourceBundleIDs: Set<String>) {
        (requests.flatMap(\.urls), Set(requests.flatMap(\.sourceBundleIDs)))
    }

    /// End every manual-picker input path before a URL starts a new routing session. In
    /// particular, a modifier release from the old Option-Tab gesture must not commit the new
    /// link picker, and queued focus steps must not carry into its destination list.
    func prepareForIncomingRouting() {
        cancelScheduledMainWindowOpen()
        pendingManualPickerPresentationID = nil
        pendingManualPickerAdvances = 0
        pendingManualPickerCommit = false
        suppressHoldPickerUntilOptionRelease = false
        commitModifierWatcher.disarm()
        if appState.isPickerSessionActive {
            pickerCoordinator.dismissPicker(state: appState)
        }
    }

    #if DEV_BUILD
        func startPendingTogglePickerForUITest() {
            openPickerManually(source: .toggleShortcut)
        }

        func completeLaunchConfigurationForUITest(routing urls: [URL] = []) {
            isLaunchConfigured = true
            if !urls.isEmpty {
                handleIncomingURLs(urls)
            }
        }
    #endif

    private func flushBufferedLaunchURLs() {
        guard !bufferedLaunchRequests.isEmpty else { return }
        let request = Self.mergeBufferedRequests(bufferedLaunchRequests)
        bufferedLaunchRequests = []
        handleIncomingURLs(request.urls, sourceBundleIDs: request.sourceBundleIDs)
    }

    func normalizeIncomingURL(_ rawURL: URL) -> (displayURL: URL, launchURL: URL) {
        let shortcutURL = FileShortcutResolver.resolve(rawURL)
        let displayURL = URLUnwrapper.unwrap(shortcutURL)
        let launchURL = shortcutURL == rawURL ? rawURL : shortcutURL

        if shortcutURL != rawURL {
            Log.app.info("Resolved shortcut: \(rawURL.absoluteString) → \(shortcutURL.absoluteString)")
        }

        if displayURL != shortcutURL {
            Log.app.info("Unwrapped URL: \(shortcutURL.absoluteString) → \(displayURL.absoluteString)")
        }

        return (displayURL, launchURL)
    }
}
