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
        let result: Result<String, CLIError> = switch info["command"] {
        case "open": openFromCLI(info)
        case "history-delete": deleteHistoryFromCLI(info["ids"] ?? "")
        default: .failure(CLIError(message: "unknown command"))
        }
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
            let target = normalizeIncomingURL(url)
            guard [target.displayURL, target.launchURL].allSatisfy({
                AppDefinition.allowsNativeApp(for: $0, targetBundleID: app.id, sourceBundleIDs: [])
            }) else {
                return .failure(CLIError(message: "\(app.displayName) cannot open this link"))
            }
            preparePendingOpen(target)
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
        let privateMode = info["private"] == "1"
        if privateMode, !browser.supportsPrivateMode {
            return .failure(CLIError(message: "\(browser.displayName) has no private mode AppCat can open"))
        }
        var profile: BrowserProfile?
        if let profileKey = info["profile"] {
            profile = browser.profiles.first { Self.matches(profileKey, $0.directoryName, $0.displayName, $0.email ?? "") }
            guard profile != nil else {
                return .failure(CLIError(message: "no profile of \(browser.displayName) matches \(profileKey)"))
            }
        }
        preparePendingOpen(normalizeIncomingURL(url))
        pickerCoordinator.openURL(
            with: browser,
            mode: privateMode ? .privateMode : .normal,
            profile: profile,
            state: appState,
            source: .cli
        )
        return .success("opened in \(browser.displayName)" + (profile.map { " / \($0.displayName)" } ?? ""))
    }

    private func preparePendingOpen(_ target: (displayURL: URL, launchURL: URL)) {
        prepareForIncomingRouting()
        appState.pickerInvocationSource = .linkRouting
        appState.setPendingOpen(displayURLs: [target.displayURL], launchURLs: [target.launchURL])
    }

    /// `ids` is a comma list of entry ids, or `*` for all history.
    private func deleteHistoryFromCLI(_ ids: String) -> Result<String, CLIError> {
        let before = appState.history.count
        if ids == "*" {
            historyManager.clearAll(state: appState)
        } else {
            let wanted = Set(ids.split(separator: ",").map { $0.lowercased() })
            let matched = Set(appState.history.map(\.id).filter { wanted.contains($0.uuidString.lowercased()) })
            historyManager.delete(ids: matched, state: appState)
        }
        return .success(String(before - appState.history.count))
    }

    private static func matches(_ key: String, _ candidates: String...) -> Bool {
        candidates.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
    }
}
