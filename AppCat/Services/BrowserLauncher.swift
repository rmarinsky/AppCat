import AppKit
import os

@MainActor
protocol BrowserLauncherRunningApplication: AnyObject {
    var isActive: Bool { get }
    var isTerminated: Bool { get }
    var localizedName: String? { get }
    var processIdentifier: pid_t { get }

    @discardableResult func activate(options: NSApplication.ActivationOptions) -> Bool
    @discardableResult func unhide() -> Bool
}

extension NSRunningApplication: BrowserLauncherRunningApplication {}

@MainActor
final class BrowserLauncher {
    enum OpenMode {
        case normal
        case background
        case privateMode
    }

    struct Dependencies {
        var activateWindowTarget: @MainActor (AppWindowTarget) -> Bool
        var runningApplication: @MainActor (String) -> BrowserLauncherRunningApplication?
        var hasOpenWindows: @MainActor (String) -> Bool?
        var activateApplicationWindow: @MainActor (String) -> Bool?
        var openURLs: @MainActor ([URL], URL, NSWorkspace.OpenConfiguration, @escaping @MainActor (BrowserLauncherRunningApplication?, Error?) -> Void) -> Void
        var sendReopenEvent: @MainActor (BrowserLauncherRunningApplication, String) -> Void
        var runExecutable: @MainActor (String, [String]) throws -> Void
        var launchApplication: @MainActor (URL, [String], @escaping @MainActor (BrowserLauncherRunningApplication?, Error?) -> Void) -> Void
        var schedule: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void

        static let live = Dependencies(
            activateWindowTarget: { WindowEnumerator.activate($0) },
            runningApplication: { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first },
            hasOpenWindows: { WindowEnumerator.hasOpenWindows(bundleID: $0) },
            activateApplicationWindow: { WindowEnumerator.activateApplicationWindow(bundleID: $0) },
            openURLs: { urls, appURL, configuration, completion in
                NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { app, error in
                    Task { @MainActor in completion(app, error) }
                }
            },
            sendReopenEvent: { app, displayName in
                let target = NSAppleEventDescriptor(processIdentifier: app.processIdentifier)
                let event = NSAppleEventDescriptor.appleEvent(
                    withEventClass: AEEventClass(kCoreEventClass),
                    eventID: AEEventID(kAEReopenApplication),
                    targetDescriptor: target,
                    returnID: AEReturnID(kAutoGenerateReturnID),
                    transactionID: AETransactionID(kAnyTransactionID)
                )
                do {
                    _ = try event.sendEvent(options: [.noReply, .canSwitchLayer], timeout: 1)
                } catch {
                    Log.apps.debug("Reopen event for \(displayName) failed: \(error.localizedDescription)")
                }
            },
            runExecutable: { executablePath, arguments in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                try process.run()
            },
            launchApplication: { appURL, arguments, completion in
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.arguments = arguments
                // Arguments reach only a new instance. If the app started since the running check,
                // the new instance hands them to it (as a direct executable launch would) and exits.
                configuration.createsNewApplicationInstance = true
                NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, error in
                    Task { @MainActor in completion(app, error) }
                }
            },
            schedule: { delay, action in
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    action()
                }
            }
        )
    }

    private let dependencies: Dependencies

    init(dependencies: Dependencies = .live) {
        self.dependencies = dependencies
    }

    func open(
        url: URL,
        with browser: InstalledBrowser,
        mode: OpenMode = .normal,
        profile: BrowserProfile? = nil,
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        open(urls: [url], with: browser, mode: mode, profile: profile, completion: completion)
    }

    func open(
        urls: [URL],
        with browser: InstalledBrowser,
        mode: OpenMode = .normal,
        profile: BrowserProfile? = nil,
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        guard !urls.isEmpty else {
            completion(false)
            return
        }

        if let profile {
            openWithProfile(urls: urls, browser: browser, profile: profile, mode: mode, completion: completion)
            return
        }

        switch mode {
        case .normal:
            openNormal(urls: urls, browser: browser, inBackground: false, completion: completion)
        case .background:
            openNormal(urls: urls, browser: browser, inBackground: true, completion: completion)
        case .privateMode:
            openPrivate(urls: urls, browser: browser, completion: completion)
        }
    }

    /// How a manual switch landed: on the requested window, or on the app because that window
    /// could not be raised (it closed, or was never given).
    enum ActivationResult: Equatable {
        case window, application, failed

        var succeeded: Bool {
            self != .failed
        }
    }

    @discardableResult
    func activate(
        browser: InstalledBrowser,
        profile: BrowserProfile? = nil,
        windowTarget: AppWindowTarget? = nil
    ) -> ActivationResult {
        if let windowTarget, dependencies.activateWindowTarget(windowTarget) {
            Log.browser.info("Activated \(browser.displayName) window '\(windowTarget.title)'")
            return .window
        }

        if let profile {
            Log.browser.info("Ignoring profile '\(profile.displayName)' for manual activation of \(browser.displayName)")
        }

        return activateApplication(
            bundleID: browser.id,
            displayName: browser.displayName,
            reopenWindowlessWith: browser.appURL
        ) ? .application : .failed
    }

    @discardableResult
    func activate(app: InstalledApp, windowTarget: AppWindowTarget? = nil) -> ActivationResult {
        if let windowTarget, dependencies.activateWindowTarget(windowTarget) {
            Log.apps.info("Activated \(app.displayName) window '\(windowTarget.title)'")
            return .window
        }

        return activateApplication(
            bundleID: app.id,
            displayName: app.displayName,
            reopenWindowlessWith: app.appURL
        ) ? .application : .failed
    }

    private func openNormal(
        urls: [URL],
        browser: InstalledBrowser,
        inBackground: Bool,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !inBackground

        dependencies.openURLs(
            urls,
            browser.appURL,
            config
        ) { [weak self] openedApp, error in
            guard let self else { return }
            if let error {
                Log.browser.error("Failed to open \(urls.count) URL(s) with \(browser.displayName): \(error.localizedDescription)")
                completion(false)
            } else {
                let mode = inBackground ? "background" : "foreground"
                Log.browser.info("Opened \(urls.count) URL(s) with \(browser.displayName) in \(mode)")
                if !inBackground {
                    activateBrowserIfWindowlessAfterOpen(browser, openedApp: openedApp)
                }
                completion(true)
            }
        }
    }

    private func openPrivate(
        urls: [URL],
        browser: InstalledBrowser,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let isLibreWolf = browser.id == BrowserDefinition.libreWolfID
        guard let args = browser.privateModeArgs, !args.isEmpty else {
            if isLibreWolf {
                completion(false)
                return
            }
            // Fallback to normal open if no private mode support
            openNormal(urls: urls, browser: browser, inBackground: false, completion: completion)
            return
        }

        let executablePath = browser.appURL
            .appendingPathComponent("Contents/MacOS")
            .appendingPathComponent(executableName(for: browser))
            .path

        do {
            if isLibreWolf {
                // LibreWolf consumes only one URL per -private-window invocation.
                for url in urls {
                    try dependencies.runExecutable(executablePath, args + [url.absoluteString])
                }
            } else {
                try dependencies.runExecutable(executablePath, args + urls.map(\.absoluteString))
            }
            Log.browser.info("Opened \(urls.count) URL(s) with \(browser.displayName) in private mode")
            activateRunningApp(bundleID: browser.id)
            completion(true)
        } catch {
            Log.browser.error("Failed to open private mode for \(browser.displayName): \(error.localizedDescription)")
            // Never retry a private LibreWolf request in a regular window.
            if isLibreWolf {
                completion(false)
                return
            }
            // Fallback to normal open
            openNormal(urls: urls, browser: browser, inBackground: false, completion: completion)
        }
    }

    private func openWithProfile(
        urls: [URL],
        browser: InstalledBrowser,
        profile: BrowserProfile,
        mode: OpenMode,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let executablePath = browser.appURL
            .appendingPathComponent("Contents/MacOS")
            .appendingPathComponent(executableName(for: browser))
            .path

        var args: [String] = []

        // Profile argument
        switch browser.profileType {
        case .chromium:
            args.append("--profile-directory=\(profile.directoryName)")
        case .firefox:
            args.append(contentsOf: ["-P", profile.displayName])
        case nil:
            break
        }

        // Private mode args
        if mode == .privateMode, let privateArgs = browser.privateModeArgs {
            args.append(contentsOf: privateArgs)
        }

        args.append(contentsOf: urls.map(\.absoluteString))

        // A bare executable launch bypasses LaunchServices, so a browser that is not running
        // starts without coming to the front. Launch it as an app; arguments apply on launch.
        guard dependencies.runningApplication(browser.id) != nil else {
            dependencies.launchApplication(browser.appURL, args) { [weak self] launchedApp, error in
                guard let self else { return }
                if let error {
                    Log.browser.error("Failed to launch \(browser.displayName) with profile '\(profile.displayName)': \(error.localizedDescription)")
                    openNormal(urls: urls, browser: browser, inBackground: false, completion: completion)
                    return
                }
                Log.browser.info("Launched \(browser.displayName) with profile '\(profile.displayName)' for \(urls.count) URL(s)")
                if let launchedApp {
                    activateRunningApplication(launchedApp, displayName: browser.displayName)
                } else {
                    activateRunningApp(bundleID: browser.id)
                }
                completion(true)
            }
            return
        }

        do {
            try dependencies.runExecutable(executablePath, args)
            Log.browser.info("Opened \(urls.count) URL(s) with \(browser.displayName) profile '\(profile.displayName)'")
            activateRunningApp(bundleID: browser.id)
            completion(true)
        } catch {
            Log.browser.error("Failed to open with profile for \(browser.displayName): \(error.localizedDescription)")
            openNormal(urls: urls, browser: browser, inBackground: false, completion: completion)
        }
    }

    // MARK: - Open in native app

    func open(
        url: URL,
        with app: InstalledApp,
        sourceBundleIDs: Set<String> = [],
        completion: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        let candidates = Self.candidateURLs(for: url, app: app, sourceBundleIDs: sourceBundleIDs)
        guard !candidates.isEmpty else {
            completion(false)
            return
        }
        openCandidateURLs(
            candidates[...],
            originalURL: url,
            app: app,
            completion: completion
        )
    }

    func open(
        urls: [URL],
        with app: InstalledApp,
        sourceBundleIDs: Set<String> = [],
        completion: @escaping @MainActor ([Bool]) -> Void = { _ in }
    ) {
        guard !urls.isEmpty else {
            completion([])
            return
        }

        var results = Array(repeating: false, count: urls.count)
        var remaining = urls.count
        for (index, url) in urls.enumerated() {
            open(url: url, with: app, sourceBundleIDs: sourceBundleIDs) { succeeded in
                results[index] = succeeded
                remaining -= 1
                if remaining == 0 {
                    completion(results)
                }
            }
        }
    }

    private func openCandidateURLs(
        _ urls: ArraySlice<URL>,
        originalURL: URL,
        app: InstalledApp,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard let url = urls.first else {
            Log.apps.warning("Could not open \(originalURL) with \(app.displayName); activating selected app as fallback")
            activate(app: app)
            completion(false)
            return
        }

        openWithSelectedApp(url, app: app) { [weak self] succeeded in
            guard let self else {
                completion(false)
                return
            }
            if succeeded {
                completion(true)
            } else {
                self.openCandidateURLs(
                    urls.dropFirst(),
                    originalURL: originalURL,
                    app: app,
                    completion: completion
                )
            }
        }
    }

    private func openWithSelectedApp(
        _ url: URL,
        app: InstalledApp,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        dependencies.openURLs(
            [url],
            app.appURL,
            config
        ) { openedApp, error in
            if let error {
                Log.apps.warning("Failed to open \(url) with \(app.displayName): \(error.localizedDescription)")
                completion(false)
                return
            }

            Log.apps.info("Opened \(url) with \(app.displayName)")
            if let openedApp {
                self.activateRunningApplication(openedApp, displayName: app.displayName)
            } else {
                self.activateRunningApp(bundleID: app.id)
            }
            completion(true)
        }
    }

    static func candidateURLs(for url: URL, app: InstalledApp, sourceBundleIDs: Set<String> = []) -> [URL] {
        guard AppDefinition.allowsNativeApp(for: url, targetBundleID: app.id, sourceBundleIDs: sourceBundleIDs) else { return [] }
        var urls: [URL] = []
        if !url.isFileURL,
           let definition = AppDefinition.registryByID[app.id],
           let deepURL = definition.convertURL?(url)
        {
            urls.append(deepURL)
        }

        urls.append(url)

        if !url.isFileURL,
           let scheme = app.urlSchemes.first,
           let schemeURL = fallbackSchemeURL(for: url, scheme: scheme),
           !urls.contains(schemeURL)
        {
            urls.append(schemeURL)
        }

        return urls
    }

    static func fallbackSchemeURL(for url: URL, scheme: String) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.scheme = scheme
        return components.url
    }

    // MARK: - Helpers

    private func activateApplication(bundleID: String, displayName: String, reopenWindowlessWith appURL: URL?) -> Bool {
        guard let runningApp = dependencies.runningApplication(bundleID) else {
            Log.apps.info("Skipping activation for \(displayName) because it is no longer running")
            return false
        }

        let didActivateWindow = dependencies.activateApplicationWindow(bundleID)
        let didActivate = didActivateWindow == true
            ? true
            : activateRunningApplication(runningApp, displayName: displayName)
        if let appURL, didActivateWindow == false {
            let didReopen = reopenWindowlessApplication(runningApp, appURL: appURL, displayName: displayName)
            scheduleWindowFocusAfterReopen(bundleID: bundleID)
            return didActivate || didReopen
        }

        retryActivateIfActivationDidNotStick(
            runningApp,
            bundleID: bundleID,
            displayName: displayName,
            reopenWindowlessWith: appURL
        )
        return didActivate
    }

    private func scheduleWindowFocusAfterReopen(bundleID: String) {
        for delay in [0.15, 0.55] {
            dependencies.schedule(delay) { [weak self] in
                _ = self?.dependencies.activateApplicationWindow(bundleID)
            }
        }
    }

    @discardableResult
    private func activateRunningApplication(_ app: BrowserLauncherRunningApplication, displayName: String) -> Bool {
        app.unhide()
        let options = strongActivationOptions
        let activated = app.activate(options: options)
        Log.apps.info("Activated \(displayName)")

        for delay in [0.15, 0.55] {
            dependencies.schedule(delay) { [weak app] in
                guard let app else { return }
                guard !app.isTerminated else { return }
                app.unhide()
                app.activate(options: options)
            }
        }

        return activated
    }

    private var strongActivationOptions: NSApplication.ActivationOptions {
        var options: NSApplication.ActivationOptions = [.activateAllWindows]
        if #unavailable(macOS 14.0) {
            options.insert(.activateIgnoringOtherApps)
        }
        return options
    }

    private func retryActivateIfActivationDidNotStick(
        _ runningApp: BrowserLauncherRunningApplication,
        bundleID: String,
        displayName: String,
        reopenWindowlessWith appURL: URL?
    ) {
        dependencies.schedule(0.35) { [weak self, weak runningApp] in
            guard let self, let runningApp else { return }
            guard !runningApp.isTerminated else { return }
            let hasOpenWindows = self.dependencies.hasOpenWindows(bundleID)
            guard !runningApp.isActive || hasOpenWindows == false else { return }
            if let appURL, hasOpenWindows == false {
                reopenWindowlessApplication(runningApp, appURL: appURL, displayName: displayName)
                return
            }
            activateRunningApplication(runningApp, displayName: displayName)
        }
    }

    @discardableResult
    private func reopenWindowlessApplication(
        _ app: BrowserLauncherRunningApplication,
        appURL: URL,
        displayName: String
    ) -> Bool {
        Log.apps.info("Reopening \(displayName) because it is running without open windows at \(appURL.path)")
        dependencies.sendReopenEvent(app, displayName)
        return activateRunningApplication(app, displayName: displayName)
    }

    private func activateRunningApp(bundleID: String) {
        if let app = dependencies.runningApplication(bundleID) {
            activateRunningApplication(app, displayName: app.localizedName ?? bundleID)
        } else {
            // Browser is still launching — wait briefly then activate
            dependencies.schedule(0.8) { [weak self] in
                guard let self,
                      let app = self.dependencies.runningApplication(bundleID)
                else { return }
                self.activateRunningApplication(app, displayName: app.localizedName ?? bundleID)
            }
        }
    }

    private func activateBrowserIfWindowlessAfterOpen(
        _ browser: InstalledBrowser,
        openedApp: BrowserLauncherRunningApplication?
    ) {
        guard dependencies.hasOpenWindows(browser.id) == false else { return }
        if let openedApp {
            activateRunningApplication(openedApp, displayName: browser.displayName)
        } else {
            activateRunningApp(bundleID: browser.id)
        }
    }

    private func executableName(for browser: InstalledBrowser) -> String {
        // Read the executable name from the app bundle's Info.plist
        if let bundle = Bundle(url: browser.appURL),
           let execName = bundle.infoDictionary?["CFBundleExecutable"] as? String
        {
            return execName
        }
        // Fallback: derive from app name
        return browser.appURL.deletingPathExtension().lastPathComponent
    }
}
