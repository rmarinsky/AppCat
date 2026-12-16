import AppKit

enum RunningAppIconPolicy {
    static func icon(
        previous: InstalledApp?,
        appURL: URL,
        reload: () -> NSImage?
    ) -> NSImage? {
        if previous?.appURL == appURL, let cached = previous?.icon {
            return cached
        }
        return reload()
    }
}

@MainActor
final class AppActivityMonitor {
    private weak var appState: AppState?
    private var observers: [NSObjectProtocol] = []
    private var windowRefreshTask: Task<Void, Never>?
    private var windowEnumerationTask: Task<Void, Never>?
    private var pendingWindowSnapshotCompletions: [@MainActor () -> Void] = []
    private var windowPollingTask: Task<Void, Never>?
    private var appListRefreshTask: Task<Void, Never>?
    private var isStopped = false
    private var lifecycleGeneration = 0
    private let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
    private let windowRefreshDebounce: TimeInterval = 0.25
    // Backstop poll; real changes arrive via workspace notifications, so this can be coarse.
    private let windowPollInterval: UInt64
    private let enumerateWindows: @Sendable () -> [String: [AppWindowTarget]]
    /// Coalesces installed-app rescans triggered by app launch/termination bursts.
    private let appListRefreshDebounce: UInt64 = 2_000_000_000
    /// Fired (debounced) when a running app launches or terminates — the installed-app list
    /// may be stale (e.g. a freshly installed app was just started for the first time).
    var onAppListChanged: (@MainActor () -> Void)?

    /// Fired when a live window snapshot lands while a toggle/service picker session can consume it.
    var onManualPickerNeedsRefresh: (@MainActor () -> Void)?

    /// Records the most-recently-used window order the app switcher ranks by. Optional so the
    /// existing test constructions of this monitor keep working without one.
    private weak var activationTracker: WindowActivationTracker?
    /// Set only in the app: tests drive the monitor without observing real processes.
    private var windowChangeObserver: WindowChangeObserver?

    init(
        appState: AppState,
        windowPollInterval: UInt64 = 5_000_000_000,
        activationTracker: WindowActivationTracker? = nil,
        observesAppWindows: Bool = false,
        enumerateWindows: @escaping @Sendable () -> [String: [AppWindowTarget]] = {
            WindowEnumerator.isTrusted ? WindowEnumerator.runningWindows() : [:]
        }
    ) {
        self.appState = appState
        self.windowPollInterval = windowPollInterval
        self.activationTracker = activationTracker
        self.enumerateWindows = enumerateWindows
        if observesAppWindows {
            windowChangeObserver = WindowChangeObserver { [weak self] in
                self?.scheduleWindowRefresh(after: self?.windowRefreshDebounce ?? 0)
            }
        }
    }

    func start() {
        guard observers.isEmpty else { return }
        isStopped = false

        refreshRunningApplications()
        activationTracker?.seedFromCurrentWindowOrder()
        scheduleWindowRefresh(after: 0.15)
        observeWorkspaceChanges()
        startWindowPolling()
    }

    func stop() {
        isStopped = true
        lifecycleGeneration &+= 1
        for observer in observers {
            workspaceNotificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        windowRefreshTask?.cancel()
        windowRefreshTask = nil
        windowEnumerationTask?.cancel()
        windowEnumerationTask = nil
        pendingWindowSnapshotCompletions.removeAll()
        windowPollingTask?.cancel()
        windowPollingTask = nil
        appListRefreshTask?.cancel()
        appListRefreshTask = nil
        windowChangeObserver?.removeAll()
    }

    func refreshRunningApplications() {
        guard let appState else { return }

        let runningApplications = NSWorkspace.shared.runningApplications
        appState.runningAppBundleIDs = Set(runningApplications.compactMap(\.bundleIdentifier))
        let mainBundleID = Bundle.main.bundleIdentifier
        appState.runningAppsByBundleID = Dictionary(
            runningApplications.compactMap { application -> (String, InstalledApp)? in
                guard let bundleID = application.bundleIdentifier,
                      bundleID != mainBundleID,
                      let appURL = application.bundleURL
                else { return nil }

                let fallbackName = appURL.deletingPathExtension().lastPathComponent
                let icon = RunningAppIconPolicy.icon(
                    previous: appState.runningAppsByBundleID[bundleID],
                    appURL: appURL,
                    reload: { application.icon ?? NSWorkspace.shared.icon(forFile: appURL.path) }
                )
                return (
                    bundleID,
                    InstalledApp(
                        id: bundleID,
                        displayName: application.localizedName ?? fallbackName,
                        appURL: appURL,
                        urlSchemes: [],
                        hostPatterns: [],
                        isVisible: true,
                        sortOrder: 0,
                        isSystemApp: bundleID.hasPrefix("com.apple.") || appURL.path.hasPrefix("/System/"),
                        icon: icon
                    )
                )
            },
            uniquingKeysWith: { current, _ in current }
        )
        // `.regular` apps own a Dock tile + menu bar; `.accessory`/`.prohibited` are menu-bar and
        // background utilities the switcher hides unless the user opts in.
        appState.regularAppBundleIDs = Set(
            runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap(\.bundleIdentifier)
        )
        windowChangeObserver?.sync(pids: Set(
            runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != mainBundleID }
                .map(\.processIdentifier)
        ))
        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        appState.frontmostAppBundleID = frontmostApplication?.bundleIdentifier
        appState.appActivityUpdatedAt = Date()
        // Backstop for window switches *inside* one app (⌘`, clicking a sibling window), which emit
        // no workspace notification. This also runs on the just-in-time refresh every toggle
        // session performs, so the switcher's idea of "the window you are in now" is fresh when the
        // picker opens. The tracker drops AppCat itself, which is frontmost while the picker is key.
        activationTracker?.recordFrontmostRefresh(
            bundleID: frontmostApplication?.bundleIdentifier,
            processIdentifier: frontmostApplication?.processIdentifier
        )
    }

    func refreshWindowSnapshotForPicker() {
        requestWindowSnapshot(priority: .userInitiated)
    }

    /// Fetch the authoritative window list off the main actor before showing a toggle/service
    /// picker. This avoids painting an old cache first and adding newly opened windows later.
    func refreshWindowsForPickerPresentation(completion: @escaping @MainActor () -> Void) {
        windowRefreshTask?.cancel()
        windowRefreshTask = nil
        requestWindowSnapshot(priority: .userInitiated, completion: completion)
    }

    private func observeWorkspaceChanges() {
        observe(NSWorkspace.didLaunchApplicationNotification)
        observe(NSWorkspace.didTerminateApplicationNotification)
        observe(NSWorkspace.didActivateApplicationNotification)
        observe(NSWorkspace.didHideApplicationNotification)
        observe(NSWorkspace.didUnhideApplicationNotification)
        observe(NSWorkspace.activeSpaceDidChangeNotification)
    }

    private func observe(_ notificationName: Notification.Name) {
        let observer = workspaceNotificationCenter.addObserver(
            forName: notificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedBundleID = activatedApp?.bundleIdentifier
            let activatedPID = activatedApp?.processIdentifier
            Task { @MainActor [weak self] in
                self?.handleWorkspaceChange(
                    notificationName,
                    activatedBundleID: activatedBundleID,
                    activatedPID: activatedPID
                )
            }
        }
        observers.append(observer)
    }

    private func handleWorkspaceChange(
        _ notificationName: Notification.Name,
        activatedBundleID: String?,
        activatedPID: pid_t? = nil
    ) {
        // Ignore AppCat's own activation (e.g. when it activates to show the picker). Otherwise
        // every picker presentation would kick off an AX enumeration on the present frame — and
        // AppCat shouldn't rank itself in its own switcher.
        if activatedBundleID == Bundle.main.bundleIdentifier {
            return
        }
        if let activatedBundleID {
            if notificationName == NSWorkspace.didActivateApplicationNotification {
                activationTracker?.recordActivation(
                    bundleID: activatedBundleID,
                    processIdentifier: activatedPID
                )
            }
            if notificationName == NSWorkspace.didTerminateApplicationNotification {
                activationTracker?.forget(bundleID: activatedBundleID)
            }
        }
        if notificationName == NSWorkspace.didLaunchApplicationNotification
            || notificationName == NSWorkspace.didTerminateApplicationNotification
        {
            scheduleAppListRefresh()
        }
        refreshRunningApplications()
        scheduleWindowRefresh(after: windowRefreshDebounce)
    }

    private func scheduleAppListRefresh() {
        appListRefreshTask?.cancel()
        let debounce = appListRefreshDebounce
        appListRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounce)
            guard !Task.isCancelled else { return }
            self?.onAppListChanged?()
            self?.appListRefreshTask = nil
        }
    }

    private func startWindowPolling() {
        windowPollingTask?.cancel()
        let pollInterval = windowPollInterval
        windowPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollInterval)
                guard !Task.isCancelled else { return }
                self?.refreshRunningApplications()
                self?.scheduleWindowRefresh(after: 0)
            }
        }
    }

    private func scheduleWindowRefresh(after delay: TimeInterval) {
        // Hold/link sessions freeze their snapshot; toggle/service keep consuming live refreshes.
        if appState?.isPickerSessionActive == true,
           appState?.pickerInvocationSource.refreshesLiveSnapshot != true
        {
            return
        }

        windowRefreshTask?.cancel()
        windowRefreshTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self?.refreshWindowSnapshot()
        }
    }

    private func refreshWindowSnapshot() {
        requestWindowSnapshot(priority: .utility)
    }

    private func requestWindowSnapshot(
        priority: TaskPriority,
        completion: (@MainActor () -> Void)? = nil
    ) {
        guard !isStopped, appState != nil else { return }
        if let completion {
            pendingWindowSnapshotCompletions.append(completion)
        }
        if let windowEnumerationTask {
            // A waiting picker joins the pass in flight; awaiting it lends that pass this priority.
            if completion != nil {
                Task(priority: priority) { await windowEnumerationTask.value }
            }
            return
        }
        let enumerateWindows = self.enumerateWindows
        let generation = lifecycleGeneration

        // AX enumeration is synchronous cross-process IPC. Keep exactly one pass in flight;
        // cancellation cannot stop that IPC, so replacement tasks only create overlap.
        windowEnumerationTask = Task.detached(priority: priority) { [weak self] in
            let windows = enumerateWindows()
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard self.lifecycleGeneration == generation else { return }
                self.windowEnumerationTask = nil
                guard !self.isStopped, let appState = self.appState else {
                    self.pendingWindowSnapshotCompletions.removeAll()
                    return
                }
                appState.runningWindowsByAppID = windows
                appState.appWindowActivityUpdatedAt = Date()
                let completions = self.pendingWindowSnapshotCompletions
                self.pendingWindowSnapshotCompletions.removeAll()
                if appState.isPickerSessionActive,
                   appState.pickerInvocationSource.refreshesLiveSnapshot
                {
                    self.onManualPickerNeedsRefresh?()
                }
                completions.forEach { $0() }
            }
        }
    }
}
