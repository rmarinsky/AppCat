import AppKit
import Foundation
import LaunchAtLogin

/// Distributed-notification names shared by the `appcat` command and the running app. Each
/// build (release / DEV) talks only to itself because the names carry its bundle id.
enum CLIChannel {
    static var prefix: String {
        Bundle.main.bundleIdentifier ?? "ua.com.rmarinsky.appcat"
    }

    /// CLI → app: a command that needs the running app (opening a link).
    static var request: Notification.Name {
        .init(prefix + ".cli.request")
    }

    /// App → CLI: the result of a request, matched by `id`.
    static var reply: Notification.Name {
        .init(prefix + ".cli.reply")
    }

    /// CLI → app: a config file or setting changed on disk; `what` names which one to reload.
    static var changed: Notification.Name {
        .init(prefix + ".cli.changed")
    }
}

struct CLIError: Error {
    let message: String
}

/// Parsed command line: positional words, `--name value` options and bare flags.
struct CLIArguments {
    static let flags: Set<String> = ["private", "disabled"]

    var positional: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ args: [String]) {
        var index = 0
        while index < args.count {
            let arg = args[index]
            index += 1
            guard arg.hasPrefix("--"), arg.count > 2 else {
                positional.append(arg)
                continue
            }
            let name = String(arg.dropFirst(2))
            if let equals = name.firstIndex(of: "=") {
                options[String(name[..<equals])] = String(name[name.index(after: equals)...])
            } else if Self.flags.contains(name) {
                flags.insert(name)
            } else if index < args.count {
                options[name] = args[index]
                index += 1
            } else {
                flags.insert(name)
            }
        }
    }
}

/// `key=value` edits applied to one JSON object of a config file. Values are read as JSON when
/// they parse (`false`, `3`, `null`, `["a"]`), else as a plain string. `a.b=value` edits key `b`
/// of the dictionary `a`. A `hotkey` edit also sets the layout-independent key code next to it.
enum CLIPatch {
    static func apply(_ assignments: [String], to object: inout [String: Any]) throws {
        for assignment in assignments {
            guard let equals = assignment.firstIndex(of: "=") else {
                throw CLIError(message: "expected key=value, got \(assignment)")
            }
            let key = String(assignment[..<equals])
            let value = parse(String(assignment[assignment.index(after: equals)...]))
            if let dot = key.firstIndex(of: ".") {
                let parent = String(key[..<dot])
                let child = String(key[key.index(after: dot)...])
                var nested = object[parent] as? [String: Any] ?? [:]
                nested[child] = value is NSNull ? nil : value
                object[parent] = nested
                if parent == "profileHotkeys" {
                    var codes = object["profileHotkeyKeyCodes"] as? [String: Any] ?? [:]
                    codes[child] = keyCode(for: value)
                    object["profileHotkeyKeyCodes"] = codes
                }
            } else {
                object[key] = value
                if key == "hotkey" {
                    object["hotkeyKeyCode"] = keyCode(for: value) ?? NSNull()
                }
            }
        }
    }

    static func parse(_ text: String) -> Any {
        if let data = text.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
            return value
        }
        return text
    }

    private static func keyCode(for value: Any) -> UInt16? {
        (value as? String)?.lowercased().first.flatMap { KeyCodeMap.keyCode(for: $0) }
    }
}

@MainActor
enum AppCatCLI {
    static let commands: Set<String> = [
        "open", "history", "rules", "browsers", "apps", "settings", "stats", "help", "--help", "-h",
    ]

    static func handles(_ args: [String]) -> Bool {
        args.first.map(commands.contains) ?? false
    }

    static func run(_ args: [String]) -> Int32 {
        do {
            print(try dispatch(args))
            return 0
        } catch {
            let message = (error as? CLIError)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data((json(["error": message]) + "\n").utf8))
            return 1
        }
    }

    static func dispatch(_ raw: [String]) throws -> String {
        let command = raw[0]
        let args = CLIArguments(Array(raw.dropFirst()))
        switch command {
        case "open": return try open(args)
        case "history": return try history(args)
        case "rules": return try rules(args)
        case "browsers": return try configs(args, kind: .browsers)
        case "apps": return try configs(args, kind: .apps)
        case "settings": return try settings(args)
        case "stats": return stats()
        default: return usage
        }
    }

    // MARK: - open

    private static func open(_ args: CLIArguments) throws -> String {
        guard let url = args.positional.first else { throw CLIError(message: "usage: appcat open <url> [--browser B] [--profile P] [--private] [--app A]") }
        var payload = ["command": "open", "url": url]
        payload["browser"] = args.options["browser"]
        payload["profile"] = args.options["profile"]
        payload["app"] = args.options["app"]
        if args.flags.contains("private") { payload["private"] = "1" }
        if payload["browser"] == nil, payload["profile"] != nil || payload["private"] != nil {
            throw CLIError(message: "--profile and --private need --browser")
        }
        let reply = try sendToApp(payload)
        guard reply["ok"] == "1" else { throw CLIError(message: reply["message"] ?? "failed") }
        return json(["ok": true, "result": reply["message"] ?? ""])
    }

    /// Sends a request to the running app and waits for its reply. Starts the app when it is not
    /// running; the request is re-posted until the app answers (it ignores repeats of one id).
    private static func sendToApp(_ payload: [String: String]) throws -> [String: String] {
        let id = UUID().uuidString
        var info = payload
        info["id"] = id
        var reply: [String: String]?
        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(forName: CLIChannel.reply, object: nil, queue: nil) { note in
            if let userInfo = note.userInfo as? [String: String], userInfo["id"] == id {
                reply = userInfo
            }
        }
        defer { center.removeObserver(token) }

        if let bundleID = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
        }
        let deadline = Date().addingTimeInterval(15)
        while reply == nil, Date() < deadline {
            center.postNotificationName(CLIChannel.request, object: nil, userInfo: info, deliverImmediately: true)
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard let reply else { throw CLIError(message: "AppCat did not answer; is it running?") }
        return reply
    }

    // MARK: - history

    private static func history(_ args: CLIArguments) throws -> String {
        var entries = HistoryStorage.shared.load()
        switch args.positional.first {
        case "delete", "clear":
            // The running app owns history writes, so a link it records meanwhile is kept.
            let ids = args.positional.dropFirst().joined(separator: ",")
            if args.positional.first == "delete", ids.isEmpty {
                throw CLIError(message: "usage: appcat history delete <id>...")
            }
            let reply = try sendToApp(["command": "history-delete", "ids": args.positional.first == "clear" ? "*" : ids])
            guard reply["ok"] == "1" else { throw CLIError(message: reply["message"] ?? "failed") }
            return json(["deleted": Int(reply["message"] ?? "") ?? 0])
        case nil:
            break
        case let other?:
            throw CLIError(message: "unknown history command: \(other)")
        }
        if let search = args.options["search"]?.lowercased() {
            entries = entries.filter { entry in
                [entry.url, entry.title ?? "", entry.domain, entry.appName, entry.profileName ?? ""]
                    .contains { $0.lowercased().contains(search) }
            }
        }
        if let domain = args.options["domain"]?.lowercased() {
            entries = entries.filter { $0.domain.lowercased() == domain || $0.domain.lowercased().hasSuffix("." + domain) }
        }
        if let since = args.options["since"] {
            guard let date = parseDate(since) else { throw CLIError(message: "--since: use YYYY-MM-DD or ISO 8601") }
            entries = entries.filter { $0.openedAt >= date }
        }
        if let limit = args.options["limit"] {
            guard let count = Int(limit), count >= 0 else { throw CLIError(message: "--limit: use a number") }
            entries = Array(entries.prefix(count))
        }
        return try encode(entries)
    }

    private static func parseDate(_ text: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: text)
    }

    // MARK: - rules

    private static func rules(_ args: CLIArguments) throws -> String {
        var rules = RulesStorage.shared.load().sorted { $0.sortOrder < $1.sortOrder }
        let words = Array(args.positional.dropFirst())
        switch args.positional.first {
        case nil, "list":
            return try encode(rules)
        case "test":
            guard let text = words.first, let url = URL(string: text) else { throw CLIError(message: "usage: appcat rules test <url>") }
            // Same display URL that routing matches: shortcut files resolved, wrappers unwrapped.
            let resolved = FileShortcutResolver.resolve(url)
            let routedURL = URLUnwrapper.unwrap(resolved)
            guard let rule = URLRuleMatcher().findMatchingRule(for: routedURL, signInLink: URLUnwrapper.signInLink(resolved), rules: rules) else { return "null" }
            return try encode(rule)
        case "add":
            guard let pattern = args.options["pattern"], let target = args.options["target"] else {
                throw CLIError(message: "usage: appcat rules add --pattern P --target BROWSER_OR_APP [--profile P] [--match host|hostContains|urlContains|regex] [--disabled]")
            }
            let matchText = args.options["match"] ?? URLRule.MatchType.host.rawValue
            guard let matchType = URLRule.MatchType(rawValue: matchText) else {
                throw CLIError(message: "--match: one of \(URLRule.MatchType.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            let state = detectedState()
            var rule = URLRule(
                pattern: pattern,
                matchType: matchType,
                isEnabled: !args.flags.contains("disabled"),
                sortOrder: (rules.map(\.sortOrder).max() ?? -1) + 1
            )
            if let browser = find(target, in: state.browsers, id: \.id, name: \.displayName) {
                rule.browserID = browser.id
                rule.targetType = .browser
                if let profileKey = args.options["profile"] {
                    guard let profile = findProfile(profileKey, in: browser) else {
                        throw CLIError(message: "profile not found in \(browser.displayName): \(profileKey)")
                    }
                    rule.profileDirectoryName = profile.directoryName
                }
            } else if let app = find(target, in: state.apps, id: \.id, name: \.displayName) {
                rule.browserID = app.id
                rule.targetType = .app
            } else {
                throw CLIError(message: "no browser or app matches \(target); see `appcat browsers` and `appcat apps`")
            }
            rules.append(rule)
            try writeJSON(rules, to: ConfigDirectory.rules)
            notifyChanged("rules")
            return try encode(rule)
        case "set":
            guard let key = words.first else { throw CLIError(message: "usage: appcat rules set <id> key=value...") }
            let id = try ruleID(key, in: rules)
            let patched: [URLRule] = try patch(rules, id: id.uuidString, assignments: Array(words.dropFirst()))
            try writeJSON(patched, to: ConfigDirectory.rules)
            notifyChanged("rules")
            return try encode(patched.first { $0.id == id })
        case "remove":
            guard !words.isEmpty else { throw CLIError(message: "usage: appcat rules remove <id>...") }
            let ids = try Set(words.map { try ruleID($0, in: rules) })
            rules.removeAll { ids.contains($0.id) }
            try writeJSON(rules, to: ConfigDirectory.rules)
            notifyChanged("rules")
            return json(["deleted": ids.count])
        case let other?:
            throw CLIError(message: "unknown rules command: \(other)")
        }
    }

    /// A rule id, or a unique prefix of one.
    private static func ruleID(_ text: String, in rules: [URLRule]) throws -> UUID {
        let matches = rules.filter { $0.id.uuidString.lowercased().hasPrefix(text.lowercased()) }
        guard matches.count == 1 else {
            throw CLIError(message: matches.isEmpty ? "no rule with id \(text)" : "id \(text) matches \(matches.count) rules")
        }
        return matches[0].id
    }

    // MARK: - browsers / apps

    private enum ConfigKind: String {
        case browsers
        case apps
    }

    private static func configs(_ args: CLIArguments, kind: ConfigKind) throws -> String {
        switch args.positional.first {
        case nil, "list":
            let state = detectedState()
            switch kind {
            case .browsers: return json(state.browsers.map(describe))
            case .apps: return json(state.apps.map(describe))
            }
        case "set":
            let words = Array(args.positional.dropFirst())
            guard let target = words.first, words.count > 1 else {
                throw CLIError(message: "usage: appcat \(kind.rawValue) set <id|name> key=value...")
            }
            let state = detectedState()
            switch kind {
            case .browsers:
                guard let browser = find(target, in: state.browsers, id: \.id, name: \.displayName) else {
                    throw CLIError(message: "no browser matches \(target)")
                }
                let saved = try loaded(BrowserConfigStorage.shared.load())
                let patched: [BrowserConfig] = try patch(saved, id: browser.id, assignments: Array(words.dropFirst()))
                try writeJSON(patched, to: ConfigDirectory.browsers)
                notifyChanged("browsers")
                return json(describe(detectedState().browsers.first { $0.id == browser.id } ?? browser))
            case .apps:
                guard let app = find(target, in: state.apps, id: \.id, name: \.displayName) else {
                    throw CLIError(message: "no app matches \(target)")
                }
                let saved = try loaded(AppConfigStorage.shared.load())
                let patched: [AppConfig] = try patch(saved, id: app.id, assignments: Array(words.dropFirst()))
                try writeJSON(patched, to: ConfigDirectory.apps)
                notifyChanged("apps")
                return json(describe(detectedState().apps.first { $0.id == app.id } ?? app))
            }
        case let other?:
            throw CLIError(message: "unknown \(kind.rawValue) command: \(other)")
        }
    }

    private static func loaded<T>(_ result: ConfigLoadResult<[T]>) throws -> [T] {
        switch result {
        case .missing: return []
        case let .loaded(value): return value
        case let .failed(error): throw CLIError(message: "config file unreadable: \(error.localizedDescription)")
        }
    }

    /// Browsers and apps as the app sees them: detected on disk, merged with the saved config.
    private static func detectedState() -> AppState {
        let state = AppState()
        BrowserManager().refreshBrowsers(into: state)
        AppManager().refreshApps(into: state)
        return state
    }

    private static func describe(_ browser: InstalledBrowser) -> [String: Any] {
        [
            "id": browser.id,
            "displayName": browser.displayName,
            "isVisible": browser.isVisible,
            "isIgnored": browser.isIgnored,
            "hotkey": browser.hotkey.map { String($0) } ?? NSNull(),
            "sortOrder": browser.sortOrder,
            "supportsPrivateMode": browser.supportsPrivateMode,
            "profiles": browser.profiles.map { profile -> [String: Any] in
                [
                    "directoryName": profile.directoryName,
                    "displayName": profile.displayName,
                    "email": profile.email ?? NSNull(),
                    "hotkey": profile.hotkey.map { String($0) } ?? NSNull(),
                    "isVisible": profile.isVisible,
                ]
            },
        ]
    }

    private static func describe(_ app: InstalledApp) -> [String: Any] {
        [
            "id": app.id,
            "displayName": app.displayName,
            "isVisible": app.isVisible,
            "hotkey": app.hotkey.map { String($0) } ?? NSNull(),
            "sortOrder": app.sortOrder,
            "hostPatterns": app.hostPatterns,
            "urlSchemes": app.urlSchemes,
            "fileFormats": app.fileFormats,
            "customFormats": app.customFormats ?? NSNull(),
            "handlesAllFiles": app.handlesAllFiles,
        ]
    }

    private static func find<T>(_ key: String, in items: [T], id: KeyPath<T, String>, name: KeyPath<T, String>) -> T? {
        let lowered = key.lowercased()
        return items.first { $0[keyPath: id].lowercased() == lowered }
            ?? items.first { $0[keyPath: name].lowercased() == lowered }
    }

    private static func findProfile(_ key: String, in browser: InstalledBrowser) -> BrowserProfile? {
        let lowered = key.lowercased()
        return browser.profiles.first {
            $0.directoryName.lowercased() == lowered
                || $0.displayName.lowercased() == lowered
                || $0.email?.lowercased() == lowered
        }
    }

    // MARK: - settings

    private struct Setting {
        let get: () -> Any
        let set: (String) throws -> Void
    }

    private static var settingsTable: [String: Setting] {
        let storage = SettingsStorage.shared
        return [
            "appLanguage": enumSetting { storage.appLanguage } set: { storage.appLanguage = $0 },
            "handoffAnimationStyle": enumSetting { storage.handoffAnimationStyle } set: { storage.handoffAnimationStyle = $0 },
            "pickerActivationMode": enumSetting { storage.pickerActivationMode } set: { storage.pickerActivationMode = $0 },
            "pickerServiceKey": enumSetting { storage.pickerServiceKey } set: { storage.pickerServiceKey = $0 },
            "pickerServiceTapCount": Setting(get: { storage.pickerServiceTapCount.rawValue }) {
                guard let value = Int($0).flatMap(PickerServiceTapCount.init(rawValue:)) else { throw CLIError(message: "use 1, 2 or 3") }
                storage.pickerServiceTapCount = value
            },
            "pickerScale": Setting(get: { storage.pickerScale }) {
                guard let value = Double($0), value.isFinite else { throw CLIError(message: "use a number from \(PickerScale.minimum) to \(PickerScale.maximum)") }
                storage.pickerScale = value
            },
            "recentLinksCount": Setting(get: { storage.recentLinksCount }) {
                guard let value = Int($0), value > 0 else { throw CLIError(message: "use a positive number") }
                storage.recentLinksCount = value
            },
            "hiddenPickerAppIDs": Setting(get: { storage.hiddenPickerAppIDs.sorted() }) {
                storage.hiddenPickerAppIDs = Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            },
            "selectWithNumberKeys": boolSetting { storage.selectWithNumberKeys } set: { storage.selectWithNumberKeys = $0 },
            "showWindowlessApps": boolSetting { storage.showWindowlessApps } set: { storage.showWindowlessApps = $0 },
            "showBackgroundApps": boolSetting { storage.showBackgroundApps } set: { storage.showBackgroundApps = $0 },
            "launchAtLogin": boolSetting { LaunchAtLogin.isEnabled } set: { LaunchAtLogin.isEnabled = $0 },
        ]
    }

    private static func boolSetting(get: @escaping () -> Bool, set: @escaping (Bool) -> Void) -> Setting {
        Setting(get: get) { text in
            switch text.lowercased() {
            case "true", "1", "yes", "on": set(true)
            case "false", "0", "no", "off": set(false)
            default: throw CLIError(message: "use true or false")
            }
        }
    }

    private static func enumSetting<T: RawRepresentable & CaseIterable>(
        get: @escaping () -> T,
        set: @escaping (T) -> Void
    ) -> Setting where T.RawValue == String {
        Setting(get: { get().rawValue }) { text in
            guard let value = T(rawValue: text) else {
                throw CLIError(message: "use one of: \(T.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            set(value)
        }
    }

    private static func settings(_ args: CLIArguments) throws -> String {
        let table = settingsTable
        switch args.positional.first {
        case nil, "list":
            return json(table.mapValues { $0.get() })
        case "set":
            guard args.positional.count == 3 else { throw CLIError(message: "usage: appcat settings set <key> <value>") }
            let key = args.positional[1]
            guard let setting = table[key] else {
                throw CLIError(message: "unknown setting \(key); one of: \(table.keys.sorted().joined(separator: ", "))")
            }
            do {
                try setting.set(args.positional[2])
            } catch let error as CLIError {
                throw CLIError(message: "\(key): \(error.message)")
            }
            UserDefaults.standard.synchronize()
            notifyChanged("settings")
            return json([key: setting.get()])
        case let other?:
            throw CLIError(message: "unknown settings command: \(other)")
        }
    }

    // MARK: - stats

    private static func stats() -> String {
        func read(_ url: URL) -> Any {
            guard let data = try? Data(contentsOf: url),
                  let value = try? JSONSerialization.jsonObject(with: data)
            else { return NSNull() }
            return value
        }
        return json([
            "daily": read(ConfigDirectory.stats),
            "appUsage": read(ConfigDirectory.appUsage),
        ])
    }

    // MARK: - Helpers

    /// Applies `key=value` edits to the element with `id`, then decodes the whole list again so a
    /// wrong field type fails here instead of corrupting the file.
    private static func patch<T: Codable>(_ items: [T], id: String, assignments: [String]) throws -> [T] {
        guard !assignments.isEmpty else { throw CLIError(message: "nothing to set; pass key=value") }
        let data = try JSONEncoder().encode(items)
        guard var objects = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CLIError(message: "config is not a list")
        }
        guard let index = objects.firstIndex(where: { ($0["id"] as? String)?.lowercased() == id.lowercased() }) else {
            throw CLIError(message: "no saved config for \(id); open AppCat once so it saves it")
        }
        try CLIPatch.apply(assignments, to: &objects[index])
        let patched = try JSONSerialization.data(withJSONObject: objects)
        do {
            return try JSONDecoder().decode([T].self, from: patched)
        } catch {
            throw CLIError(message: "invalid value: \(error)")
        }
    }

    private static func writeJSON(_ value: some Encodable, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    private static func notifyChanged(_ what: String) {
        DistributedNotificationCenter.default().postNotificationName(
            CLIChannel.changed, object: nil, userInfo: ["what": what], deliverImmediately: true
        )
    }

    private static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(
            withJSONObject: value,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        ) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    static let usage = """
    appcat — control AppCat from the terminal. Output is JSON.

      appcat open <url> [--browser B [--profile P] [--private] | --app A]
          Open a link. Without --browser/--app, AppCat routes it by your rules or shows the picker.
          B, P and A take an id or a name (profile: folder, name or email).

      appcat history [--limit N] [--search TEXT] [--domain D] [--since YYYY-MM-DD]
      appcat history delete <id>...
      appcat history clear

      appcat rules [list]
      appcat rules test <url>                 Which rule a link matches (null: none).
      appcat rules add --pattern P --target B|A [--profile P] [--match host|hostContains|urlContains|regex] [--disabled]
      appcat rules set <id> key=value...      e.g. isEnabled=false sortOrder=0 pattern=github.com
      appcat rules remove <id>...             Ids may be a unique prefix.

      appcat browsers [list]
      appcat browsers set <id|name> key=value...
          Keys: displayName isVisible isIgnored hotkey sortOrder
                profileVisibility.<folder>=false profileHotkeys.<folder>=w
      appcat apps [list]
      appcat apps set <id|name> key=value...
          Keys: displayName isVisible hotkey sortOrder customFormats='["pdf"]' handlesAllFiles

      appcat settings [list]
      appcat settings set <key> <value>

      appcat stats                            Daily open counts, time saved and app usage.

    Values are JSON when they parse (true, 3, null, ["a"]), otherwise text.
    Changes apply to the running AppCat at once.
    """
}
