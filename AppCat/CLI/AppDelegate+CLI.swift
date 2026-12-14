import AppKit
import Foundation

/// The running app's side of the `appcat` command: it opens links on request and reloads the
/// config files and settings the command changed.
extension AppDelegate {
    func startCLIListener() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(handleCLIRequest(_:)), name: CLIChannel.request, object: nil, suspensionBehavior: .deliverImmediately)
        center.addObserver(self, selector: #selector(handleCLIChange(_:)), name: CLIChannel.changed, object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func handleCLIRequest(_ notification: Notification) {
        guard let info = notification.userInfo as? [String: String], let id = info["id"],
              handledCLIRequestIDs.insert(id).inserted
        else { return }
        let result: Result<String, CLIError> = info["command"] == "open"
            ? openFromCLI(info)
            : .failure(CLIError(message: "unknown command"))
        let (ok, message) = switch result {
        case let .success(message): ("1", message)
        case let .failure(error): ("0", error.message)
        }
        DistributedNotificationCenter.default().postNotificationName(
            CLIChannel.reply, object: nil, userInfo: ["id": id, "ok": ok, "message": message], deliverImmediately: true
        )
    }

    @objc private func handleCLIChange(_ notification: Notification) {
        switch notification.userInfo?["what"] as? String {
        case "rules": urlRulesManager.load(into: appState)
        case "browsers": browserManager.refreshBrowsers(into: appState)
        case "apps": appManager.refreshApps(into: appState)
        case "history": historyManager.load(into: appState)
        case "settings":
            appState.loadSettings()
            pickerActivationListener.refresh(settings: appState.pickerActivationSettings)
        default: break
        }
    }

    private func openFromCLI(_ info: [String: String]) -> Result<String, CLIError> {
        guard let text = info["url"], let url = URL(string: text), url.scheme != nil else {
            return .failure(CLIError(message: "not a URL: \(info["url"] ?? "")"))
        }
        if let key = info["app"] {
            guard let app = appState.apps.first(where: { Self.matches(key, $0.id, $0.displayName) }) else {
                return .failure(CLIError(message: "no app matches \(key)"))
            }
            guard appState.canRouteToNativeApp(app.id) else {
                return .failure(CLIError(message: "\(app.displayName) is hidden or cannot open links"))
            }
            preparePendingOpen(url)
            pickerCoordinator.openURL(with: app, state: appState, source: .cli)
            return .success("opened in \(app.displayName)")
        }
        guard let key = info["browser"] else {
            handleIncomingURLs([url])
            return .success("routed by rules or picker")
        }
        guard let browser = appState.browsers.first(where: { Self.matches(key, $0.id, $0.displayName) }) else {
            return .failure(CLIError(message: "no browser matches \(key)"))
        }
        var profile: BrowserProfile?
        if let profileKey = info["profile"] {
            profile = browser.profiles.first { Self.matches(profileKey, $0.directoryName, $0.displayName, $0.email ?? "") }
            guard profile != nil else {
                return .failure(CLIError(message: "no profile of \(browser.displayName) matches \(profileKey)"))
            }
        }
        preparePendingOpen(url)
        pickerCoordinator.openURL(
            with: browser,
            mode: info["private"] == "1" ? .privateMode : .normal,
            profile: profile,
            state: appState,
            source: .cli
        )
        return .success("opened in \(browser.displayName)" + (profile.map { " / \($0.displayName)" } ?? ""))
    }

    private func preparePendingOpen(_ url: URL) {
        prepareForIncomingRouting()
        appState.pickerInvocationSource = .linkRouting
        appState.setPendingOpen(displayURLs: [url], launchURLs: [url])
    }

    private static func matches(_ key: String, _ candidates: String...) -> Bool {
        candidates.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
    }
}
