import AppKit
import Foundation
import os

@MainActor
final class PickerCoordinator {
    private struct PendingOpenSnapshot {
        let url: URL
        let displayURLs: [URL]
        let launchURLs: [URL]
        let title: String?
    }

    private let browserLauncher: BrowserLauncher
    private let makePickerController: @MainActor (AppState, PickerCoordinator) -> PickerWindowController
    private let urlResolver = URLResolver()
    private var pickerController: PickerWindowController?
    var historyManager: HistoryManager?
    var suggestionsManager: SuggestionsManager?
    var statsManager: StatsManager?
    weak var windowActivationTracker: WindowActivationTracker?
    var onHoldPickerMouseSelection: (() -> Void)?
    var onPickerMousePress: (() -> Void)?

    #if DEV_BUILD
        var diagnostics: PickerDiagnostics? { pickerController?.diagnostics }
    #endif

    convenience init() {
        self.init(browserLauncher: BrowserLauncher())
    }

    init(browserLauncher: BrowserLauncher,
         makePickerController: @escaping @MainActor (AppState, PickerCoordinator) -> PickerWindowController = {
             PickerWindowController(appState: $0, coordinator: $1)
         })
    {
        self.browserLauncher = browserLauncher
        self.makePickerController = makePickerController
    }

    func showPicker(state: AppState) {
        preparePicker(state: state).show()
    }

    /// Capture routing/switcher state without ordering a window or installing input monitors.
    func preparePicker(state: AppState) -> PickerWindowController {
        // Every ordering input of a manual session is captured once, here, and never re-read for
        // the life of that session. Without this, a background app stealing focus mid-session (a
        // notification banner, a helper launching) would reshuffle the row under the user's
        // focused tile while they were still stepping through it.
        if state.isManualPickerPresentation, !state.isPickerSessionActive {
            state.manualPickerTargetCounts = statsManager?.recentManualPickerTargetCounts() ?? [:]
            let activationSnapshot = windowActivationTracker?.sessionSnapshot()
            state.manualPickerWindowRanks = activationSnapshot?.ranks ?? [:]
            state.manualPickerFrontmostKey = activationSnapshot?.frontmostKey
        }
        if pickerController == nil {
            pickerController = makePickerController(state, self)
        }
        // Mark presentation pending before ordering front. `isPickerVisible` flips true only after
        // a successful orderFront so Dock reopen is not blocked during the deactivation wait.
        // Snapshot/focus seeding happens inside show() and does not depend on isPickerVisible.
        state.isPickerPresentationPending = true
        return pickerController!
    }

    /// Build the picker panel + SwiftUI hierarchy ahead of time (ordered out) so the first real
    /// presentation doesn't pay window/view-graph construction on the click-to-picker path.
    func prewarmPicker(state: AppState) {
        guard pickerController == nil, !state.isPickerSessionActive else { return }
        pickerController = makePickerController(state, self)
        pickerController?.prewarm()
    }

    /// Forward a live window-cache refresh to the visible manual switcher session.
    func refreshManualPickerSession() {
        pickerController?.refreshSnapshotForVisibleSession()
    }

    /// Re-assert fullscreen-safe policy, position, and z-order without rebuilding the session.
    func reassertPickerVisibility(state: AppState) {
        guard state.isPickerSessionActive else { return }
        pickerController?.reassertVisibility()
    }

    func moveFocus(delta: Int, state: AppState) {
        guard state.isPickerSessionActive else { return }
        pickerController?.moveFocusForVisibleSession(delta: delta)
    }

    func openFocusedItem(state: AppState) {
        guard state.isPickerSessionActive else { return }
        guard pickerController?.allowsModifierCommit != false else { return }
        guard let pickerController else {
            // No panel backing the session — clear stuck empty/OOB state.
            dismissPicker(state: state)
            return
        }
        pickerController.openFocusedItemForVisibleSession()
    }

    /// `animated: false` after a selection: the exit animation snapshots the picker (~250 ms on
    /// the main thread), and a chosen target should not wait behind it.
    func dismissPicker(state: AppState, animated: Bool = true) {
        pickerController?.close(animated: animated)
        // Clear routing state here too: on the auto-route path the picker controller may not
        // exist yet, and its close() (which also clears) never runs — a stale pendingURL would
        // otherwise block main-window opens and Dock-icon reopen forever. Double-clear is
        // idempotent for the controller-backed path.
        state.isPickerVisible = false
        state.isPickerPresentationPending = false
        state.clearPendingOpen()
        state.pickerInvocationSource = .linkRouting
        state.pickerItemsSnapshot = []
        state.manualPickerWindowRanks = [:]
        state.manualPickerFrontmostKey = nil
    }

    func configureAppsForUnmatchedFile(state: AppState) {
        guard PickerEmptyStatePolicy.action(
            for: state.pendingURL,
            itemCount: 0,
            invocationSource: state.pickerInvocationSource
        ) == .configureApps else { return }

        dismissPicker(state: state)
        state.mainWindowSection = .settingsApps
        MainWindowActivation.requestOpen()
    }

    @discardableResult
    func select(
        _ item: PickerItem,
        mode: BrowserLauncher.OpenMode = .normal,
        state: AppState,
        source: OpenSource = .pickerClick
    ) -> Bool {
        #if DEV_BUILD
            diagnostics?.record("selection.request", detail: "active=\(state.isPickerSessionActive) mouse=\(source == .pickerClick) item=\(diagnostics?.token(for: item.id) ?? 0)")
        #endif
        guard state.isPickerSessionActive else { return false }
        if state.pickerInvocationSource == .holdOptionTab,
           source == .pickerClick
        {
            onHoldPickerMouseSelection?()
        }

        if let app = item.app {
            openURL(
                with: app,
                windowTarget: item.windowTarget,
                state: state,
                source: source
            )
            return true
        }

        guard let browser = item.browser else { return false }
        openURL(
            with: browser,
            mode: mode,
            profile: item.profile,
            windowTarget: item.windowTarget,
            state: state,
            source: source
        )
        return true
    }

    func openURL(
        with browser: InstalledBrowser,
        mode: BrowserLauncher.OpenMode = .normal,
        profile: BrowserProfile? = nil,
        windowTarget: AppWindowTarget? = nil,
        state: AppState,
        source: OpenSource = .pickerClick
    ) {
        #if DEV_BUILD
            let diagnosticContext = diagnostics?.context ?? PickerDiagnosticContext()
            diagnostics?.record("launch.request", detail: "target=\(diagnostics?.token(for: browser.id) ?? 0) hasURL=\(state.pendingURL != nil)")
        #endif
        guard let pendingOpen = snapshotPendingOpen(state: state) else {
            let shouldRecordManualSwitch = state.isManualPickerPresentation
            #if DEV_BUILD
                if UITestRuntime.skipsExternalLaunch {
                    dismissPicker(state: state)
                    return
                }
            #endif
            // Activate first: dismissing snapshots the picker for its exit animation, which costs
            // ~200 ms of main-thread time, and the switch must not wait behind it.
            let activation = browserLauncher.activate(browser: browser, profile: profile, windowTarget: windowTarget)
            let didActivate = activation.succeeded
            dismissPicker(state: state, animated: false)
            #if DEV_BUILD
                diagnostics?.record("launch.activationResult", detail: "success=\(didActivate)", context: diagnosticContext)
            #endif
            // A closed window falls back to activating the app; ranking its stale title then would
            // name a window that no tile represents.
            if activation == .window, let windowTarget {
                windowActivationTracker?.recordWindowActivation(bundleID: windowTarget.bundleID, title: windowTarget.title)
            }
            if shouldRecordManualSwitch, didActivate {
                statsManager?.recordManualPickerSwitch(targetID: windowTarget?.instanceTrackingID ?? browser.id)
                moveCursorToActivatedApp(bundleID: browser.id, windowTarget: windowTarget)
            }
            return
        }
        dismissPickerForSelection(pendingOpen, state: state)
        #if DEV_BUILD
            if UITestRuntime.skipsExternalLaunch { return }
        #endif
        // Launch the original/wrapped URL(s) so Slack click tracking, Teams Safe Links security
        // scanning, OIDC handshakes, etc. still see the click. The normalized URL is only used
        // internally for rule matching, history, and suggestions.
        browserLauncher.open(
            urls: pendingOpen.launchURLs,
            with: browser,
            mode: mode,
            profile: profile
        ) { [weak self] succeeded in
            #if DEV_BUILD
                self?.diagnostics?.record("launch.openResult", detail: "success=\(succeeded)", context: diagnosticContext)
            #endif
            guard succeeded, let self else { return }
            self.recordBrowserOpen(
                pendingOpen,
                browser: browser,
                profile: profile,
                source: source,
                state: state
            )
            self.deferHandoffOverlay(
                .init(
                    icon: browser.icon,
                    destinationName: profile.map { "\(browser.displayName) · \($0.displayName)" } ?? browser.displayName,
                    reason: HandoffReason(source: source),
                    bundleIdentifier: browser.id
                ),
                state: state
            )
        }
    }

    private func moveCursorToActivatedApp(bundleID: String, windowTarget: AppWindowTarget?) {
        guard let pid = windowTarget?.pid
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        else { return }
        CursorFollower.moveToFocus(ofPID: pid)
    }

    func openURL(
        with app: InstalledApp,
        windowTarget: AppWindowTarget? = nil,
        state: AppState,
        source: OpenSource = .pickerClick
    ) {
        #if DEV_BUILD
            let diagnosticContext = diagnostics?.context ?? PickerDiagnosticContext()
            diagnostics?.record("launch.request", detail: "target=\(diagnostics?.token(for: app.id) ?? 0) hasURL=\(state.pendingURL != nil)")
        #endif
        guard let pendingOpen = snapshotPendingOpen(state: state) else {
            let shouldRecordManualSwitch = state.isManualPickerPresentation
            #if DEV_BUILD
                if UITestRuntime.skipsExternalLaunch {
                    dismissPicker(state: state)
                    return
                }
            #endif
            // Activate first: dismissing snapshots the picker for its exit animation, which costs
            // ~200 ms of main-thread time, and the switch must not wait behind it.
            let activation = browserLauncher.activate(app: app, windowTarget: windowTarget)
            let didActivate = activation.succeeded
            dismissPicker(state: state, animated: false)
            #if DEV_BUILD
                diagnostics?.record("launch.activationResult", detail: "success=\(didActivate)", context: diagnosticContext)
            #endif
            // A closed window falls back to activating the app; ranking its stale title then would
            // name a window that no tile represents.
            if activation == .window, let windowTarget {
                windowActivationTracker?.recordWindowActivation(bundleID: windowTarget.bundleID, title: windowTarget.title)
            }
            if shouldRecordManualSwitch, didActivate {
                statsManager?.recordManualPickerSwitch(targetID: windowTarget?.instanceTrackingID ?? app.id)
                moveCursorToActivatedApp(bundleID: app.id, windowTarget: windowTarget)
            }
            return
        }
        guard state.canRouteToNativeApp(app.id) else { return }
        let sourceBundleIDs = state.pendingSourceBundleIDs
        dismissPickerForSelection(pendingOpen, state: state)
        #if DEV_BUILD
            if UITestRuntime.skipsExternalLaunch { return }
        #endif
        browserLauncher.open(urls: pendingOpen.launchURLs, with: app, sourceBundleIDs: sourceBundleIDs) { [weak self] results in
            #if DEV_BUILD
                self?.diagnostics?.record("launch.openResult", detail: "count=\(results.count) succeeded=\(results.filter { $0 }.count)", context: diagnosticContext)
            #endif
            guard let self else { return }
            let successfulIndices = results.indices.filter {
                results[$0]
                    && pendingOpen.displayURLs.indices.contains($0)
                    && pendingOpen.launchURLs.indices.contains($0)
            }
            guard !successfulIndices.isEmpty else { return }
            let successfulOpen = PendingOpenSnapshot(
                url: pendingOpen.url,
                displayURLs: successfulIndices.map { pendingOpen.displayURLs[$0] },
                launchURLs: successfulIndices.map { pendingOpen.launchURLs[$0] },
                title: pendingOpen.title
            )
            self.recordAppOpen(successfulOpen, app: app, source: source, state: state)
            self.deferHandoffOverlay(
                .init(icon: app.icon, destinationName: app.displayName, reason: HandoffReason(source: source), bundleIdentifier: app.id),
                state: state
            )
        }
    }

    func reopenURL(_ urlString: String, state: AppState) {
        guard let url = URL(string: urlString) else { return }
        state.pickerInvocationSource = .linkRouting
        state.setPendingOpen(displayURLs: [url], launchURLs: [url])
        showPicker(state: state)
    }

    private func snapshotPendingOpen(state: AppState) -> PendingOpenSnapshot? {
        guard let url = state.pendingURL else { return nil }
        return PendingOpenSnapshot(
            url: url,
            displayURLs: state.pendingDisplayURLs,
            launchURLs: state.launchURLsForPendingOpen,
            title: state.pendingURLTitle
        )
    }

    private func dismissPickerForSelection(_ pendingOpen: PendingOpenSnapshot, state: AppState) {
        state.lastOpenedURL = pendingOpen.url.absoluteString
        SettingsStorage.shared.lastURL = pendingOpen.url.absoluteString
        dismissPicker(state: state, animated: false)
    }

    private func recordBrowserOpen(
        _ pendingOpen: PendingOpenSnapshot,
        browser: InstalledBrowser,
        profile: BrowserProfile?,
        source: OpenSource,
        state: AppState
    ) {
        let entryIDs = historyManager?.record(
            urls: pendingOpen.displayURLs,
            title: pendingOpen.title,
            appName: browser.displayName,
            profileName: profile?.displayName,
            browserID: browser.id,
            profileDirectoryName: profile?.directoryName,
            targetType: .browser,
            sourceRuleID: source.ruleID,
            originalURLs: pendingOpen.launchURLs,
            state: state
        ) ?? []
        statsManager?.record(source, profileTargeted: profile != nil)
        for (index, entryID) in entryIDs.enumerated() {
            guard pendingOpen.launchURLs.indices.contains(index),
                  pendingOpen.displayURLs.indices.contains(index)
            else { continue }
            resolveFinalURL(
                forEntry: entryID,
                sourceURL: pendingOpen.launchURLs[index],
                displayURL: pendingOpen.displayURLs[index],
                state: state
            )
        }
        deferSuggestionRecompute(state: state)
    }

    private func recordAppOpen(
        _ pendingOpen: PendingOpenSnapshot,
        app: InstalledApp,
        source: OpenSource,
        state: AppState
    ) {
        state.recordAppUsage(app.id)
        let entryIDs = historyManager?.record(
            urls: pendingOpen.displayURLs,
            title: pendingOpen.title,
            appName: app.displayName,
            profileName: nil,
            browserID: app.id,
            profileDirectoryName: nil,
            targetType: .app,
            sourceRuleID: source.ruleID,
            originalURLs: pendingOpen.launchURLs,
            state: state
        ) ?? []
        statsManager?.record(source)
        for (index, entryID) in entryIDs.enumerated() {
            guard pendingOpen.launchURLs.indices.contains(index),
                  pendingOpen.displayURLs.indices.contains(index)
            else { continue }
            resolveFinalURL(
                forEntry: entryID,
                sourceURL: pendingOpen.launchURLs[index],
                displayURL: pendingOpen.displayURLs[index],
                state: state
            )
        }
        deferSuggestionRecompute(state: state)
    }

    private func deferSuggestionRecompute(state: AppState) {
        Task { @MainActor in
            await Task.yield()
            self.suggestionsManager?.recompute(state: state)
        }
    }

    private func deferHandoffOverlay(_ presentation: HandoffPresentation, state: AppState) {
        let locale = state.appLanguage.locale
        let style = state.handoffAnimationStyle
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            HandoffOverlayController.shared.present(presentation, style: style, locale: locale)
        }
    }

    /// Follows server redirects in the background and updates the recorded history
    /// entry to reflect where the user actually lands (e.g. office.com → microsoft.com).
    /// No-ops when the resolved URL is the same as what we already recorded.
    private func resolveFinalURL(forEntry entryID: UUID?, sourceURL: URL, displayURL: URL, state: AppState) {
        guard let entryID else { return }
        let resolver = urlResolver
        Task { @MainActor [weak self] in
            guard let final = await resolver.resolveFinalURL(for: sourceURL) else { return }
            // Skip if the chain landed back at the URL we already recorded — avoids
            // a redundant write and a redundant suggestion recompute.
            if final.absoluteString == displayURL.absoluteString { return }
            guard let self else { return }
            self.historyManager?.updateURL(id: entryID, finalURL: final, state: state)
            self.suggestionsManager?.recompute(state: state)
        }
    }
}
