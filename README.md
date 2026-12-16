[![Stand With Ukraine](https://raw.githubusercontent.com/vshymanskyy/StandWithUkraine/main/banner-direct-single.svg)](https://stand-with-ukraine.pp.ua)

# 🐈 AppCat

**A macOS switcher for links, files, apps, and windows.**

AppCat sits in your menu bar and decides where things open:

- Click a **link** → pick the browser, profile, or native app (or let a rule route it automatically).
- Open a **file** → pick from the apps that can actually handle it.
- Press **⌥Tab** → jump to any running app *or a specific open window* from a Cmd-Tab-style switcher.

Stop launching the wrong browser profile, stop dragging files onto Dock icons, and stop alt-tabbing through six windows to find the one you want.

![macOS](https://img.shields.io/badge/macOS-14.0+-blue)
![License](https://img.shields.io/badge/license-MIT-green)
![Swift](https://img.shields.io/badge/Swift-5.9+-orange)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/rmarinsky/AppCat/badge)](https://scorecard.dev/viewer/?uri=github.com/rmarinsky/AppCat)
[![Made in Ukraine](https://img.shields.io/badge/made_in-ukraine-ffd700.svg?labelColor=0057b7)](https://stand-with-ukraine.pp.ua)

---

## 🚀 What AppCat does

### 🔗 Link routing

Set AppCat as your default browser and it intercepts every link:

- A floating picker appears near your cursor with your **browsers, browser profiles, and any native app** that handles the URL's host (e.g. a Figma link offers Figma.app).
- If a **URL rule** matches, the link is routed automatically — no picker.
- **Private/incognito:** hold `Option` or `Shift` while pressing a picker key to open the link in a private window.
- Multiple links at once open together in the target you choose.

**Native-app routing exceptions:** Figma sign-in and unknown web routes stay in a browser, even when a domain rule targets
Figma. Document links (`design`, `file`, `proto`, `board`, `slides`, `deck`, `make`)
remain eligible for native routing. An HTTP(S) request is not routed straight back
to its sending native app when macOS supplies the sender identity. Figma and Figma
Beta browser requests exclude both desktop variants. Browser rules and profile
choices still apply, and callback query parameters remain intact. Links buffered during
startup stay in one batch; all sender restrictions apply to that batch.

### 🐈 App & window switcher (`⌥Tab`)
The reason AppCat earns its name. Press `⌥Tab` anywhere to open a HUD switcher showing:

- **Running apps and their individual open windows** as tiles — pick a specific window (e.g. the right VS Code project or Chrome window), not just the app.
- Apps **with open windows first**, background/menu-bar apps dimmed below a divider (both toggleable).
- **Ordered by the window you were most recently in**, so it opens focused on the one you just left — tap `⌥Tab` and release to bounce straight back. Each further press steps one window further back; `⇧⌥Tab` steps forward again. Apps you have never switched to fall back to how often you pick them.
- Toggle-shortcut and service-key sessions support arrows, `Tab`, positional keys, and **type-to-focus**, then `Return`. Hold-to-switch sessions use `Tab` / `Shift+Tab` and open on `Option` release.
- Every tile is clickable: press and release on the same tile to select it. Releasing outside
  that tile cancels the click and closes the picker without opening an app. A mouse press takes
  priority over modifier-release selection until the click ends.
- Toggle/service pickers wait for a fresh window snapshot, and newly
  launched apps use their current runtime icon without waiting for the installed-app rescan.

Window awareness uses the Accessibility API (with a Window-menu fallback for Electron editors like VS Code, Cursor, and Zed), so it needs Accessibility permission.

`⌥⌘⇧B` re-opens the last picker.

### 📄 File open-with picker
AppCat registers as a handler for HTML, SVG, PDF and ~150 developer/config file types. It also registers as the default wildcard handler for unrecognized extensions such as `.mdddddd`; this intentionally competes with other implicit file associations, while explicit user-selected defaults keep priority.

The picker ranks exact user-configured and app-declared format matches first, then concrete non-browser LaunchServices matches, then editors marked **Can open any file type**. Sublime Text, VS Code, Cursor, Zed, and JetBrains IDEs receive that universal capability by default, and you can override it per app under **Settings → Apps**. Browsers appear only for HTML/XHTML, SVG, PDF, webarchive, webloc/URL, and MHTML — not JSON, XML, TXT, or unknown extensions. If nothing matches, **Configure apps** opens Apps settings; reopen the file after saving the capability.

### 🧭 URL rules & native-app routing
Auto-route links by pattern. Four match types:

| Type | Matches |
|------|---------|
| **Host** | exact host + subdomains (`github.com`) |
| **Host contains** | substring of the host (`atlassian`) |
| **URL contains** | substring of the whole URL, path included (`/client/`) |
| **Regex** | full regular expression |

Each rule targets a **browser + profile** or a **native app**. AppCat ships deep-link support for ~19 apps (Slack, Teams, Discord, Telegram, WhatsApp, Zoom, Figma, Notion, Miro, Linear, Jira, Obsidian, Loom, Spotify, 1Password, VS Code, …), converting web URLs to their app scheme where possible (e.g. `teams.microsoft.com` → `msteams:`).

### 📊 Main window
Beyond the pickers, AppCat has a full window (Dock icon appears while it's open):

- **Overview** — time saved, total opens, share auto-routed by rules, top browser, a 7-day chart.
- **History** — every open (up to 500), searchable; recent links are also in the menu bar.
- **Suggestions** — AppCat watches your habits and proposes rules ("you opened github.com in Arc 8× this week → make a rule?").

---

## ⌨️ Keyboard shortcuts

**Global:**

| Shortcut | Action |
|----------|--------|
| `⌥Tab` | Open the switcher on the previous window; press again to step further back, release `⌥` to switch |
| `⇧⌥Tab` | Step forward through the switcher |
| `⌥⌘⇧B` | Re-open the last picker |
| Hold `⌥`, press `Tab` / `⇧Tab` | Optional hold-to-switch mode |
| `Caps Lock` or `Escape` taps | Optional service-key trigger |

Both are rebindable under **Settings → Shortcuts**.

**Inside link, toggle-shortcut, and service-key pickers:**

| Key | Action |
|-----|--------|
| `Arrow keys` / `Tab` | Move focus (wraps around) |
| Type letters | Type-to-focus by app, browser, profile, or window name |
| `1`…`0`, then `QWERTY`… | Jump to that position (configured per-item characters take precedence) |
| `Return` | Open the focused item |
| `Escape` | Dismiss |
| `Option` / `Shift` + key | *(link picker only)* open in private mode |

> Picker keys are plain characters — `⌘` and `⌃` are intentionally not used, so app-level shortcuts keep working.

A toggle session also commits when you let go of the activation shortcut's modifiers, the way `⌘Tab` does — so a quick `⌥Tab` tap switches immediately rather than leaving a menu open. Rebind it to a modifier-free key and it stays a plain modal picker you dismiss with `Return` or `Escape`.

Hold-to-switch is deliberately different: hold `Option`, use `Tab` / `Shift+Tab` to cycle, and release `Option` to open. It stays non-activating and shows no indexed shortcut labels.

---

## 🔍 Detection

**Browsers** (~24, detected live): Safari, Chrome (+ Canary/Testing), Firefox (+ Nightly/Dev), Arc, Edge, Brave, Opera, Vivaldi, Chromium, Orion, Zen, Waterfox, SigmaOS, GNOME Web, Tor Browser, Whale, Yandex, and more.

**Profiles:** Chromium profiles (from `Local State`) and Firefox profiles (from `profiles.ini`) appear as separate picker entries, each with its own optional hotkey and visibility.

**Apps:** every installed app is detected for the file picker and switcher; native-app routing covers the curated registry above.

---

## ⚡ Quick Start

### Install
1. Download the latest `.dmg` from [Releases](https://github.com/rmarinsky/AppCat/releases/latest).
2. Drag **AppCat** to Applications.
3. Launch it. Updates arrive automatically via Sparkle.

### First-time setup
1. **Set AppCat as your default browser** — Settings → General → Set as Default Browser.
2. **Grant Accessibility** (for the `⌥Tab` window switcher) when prompted, or in System Settings → Privacy & Security → Accessibility.
3. **Assign hotkeys (optional)** — the **Browsers** and **Apps** screens let you set a character per item; the **Shortcuts** tab holds the two global hotkeys.
4. **Add URL rules (optional)** — Settings → Rules.

---

## 🔒 Privacy

- **No accounts, no analytics, no telemetry, no tracking.** Your history, rules, and stats live only on your Mac in `~/Library/Application Support/AppCat/`.
- AppCat does make a few **functional** network requests: it fetches favicons (Google's S2 service), reads page titles, and follows link redirects to record where a link actually landed — plus Sparkle's update check. It is not fully offline, but nothing about you is sent anywhere.

---

## ⚙️ Settings

Menu bar icon → the main window has these tabs:

- **General** — default browser, launch at login, language.
- **Picker** — what the manual switcher includes (running-without-windows apps, background/menu-bar apps, picker exclusions, size).
- **Browsers** — visibility, order, per-browser & per-profile hotkeys.
- **Apps** — visibility, hotkeys, and per-app file-format editing.
- **Rules** — URL routing rules.
- **Shortcuts** — global hotkeys + the picker key reference.
- **About** — version, links, update check.

## 🖥️ Command line

The app binary is also the `appcat` command. Link it once:

```bash
mkdir -p ~/.local/bin   # make sure this folder is on PATH
ln -s /Applications/AppCat.app/Contents/MacOS/AppCat ~/.local/bin/appcat
```

Output is JSON, so scripts and AI agents can read and change everything the settings window shows:

```bash
appcat open https://github.com --browser Chrome --profile Work   # add --private, or use --app Slack
appcat history --since 2026-12-01 --domain github.com
appcat rules add --pattern github.com --target Chrome --profile Work
appcat rules test https://github.com/x                            # which rule matches
appcat rules set <id> isEnabled=false
appcat browsers set chrome hotkey=c profileVisibility.Default=false
appcat settings set pickerActivationMode holdOptionTab
appcat stats
appcat help                                                       # every command and key
```

Changes apply to the running AppCat at once. `appcat open` starts AppCat when it is not running.
Recording keyboard shortcuts and choosing the default browser stay in the app.

---

## 📦 Build from Source

### Requirements
- macOS 14.0+ (Sonoma)
- Xcode 15+
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)

### Steps
```bash
brew install xcodegen
git clone https://github.com/rmarinsky/AppCat.git
cd AppCat
./generate_project.sh        # generates AppCat.xcodeproj from project.yml
open AppCat.xcodeproj
```

Schemes:
- **AppCat** → Release build → `AppCat.app`
- **AppCat DEV** → Debug build with logging → `AppCat DEV.app` (separate bundle ID, safe to run alongside the release)

### Tests without desktop interaction

Run `bash scripts/test-appcat-headless.sh` for the full unit/integration XCTest suite.
It builds the test bundle and loads it in a separate runner without starting AppCat's
menu bar scene or shortcut listeners. Picker tests prepare sessions with unshown panels;
they do not post input events. Use `bash scripts/test-picker-diagnostics.sh` for the smaller
Foundation-only gesture/diagnostic checks. UI tests remain a separate, opt-in scheme.

Before contributing, install the pinned tools with `mise install`, then run
`mise exec -- lefthook install`. The commit hook scans staged changes; the push hook
scans the refs Git is sending. CI scans the PR history with a pinned Gitleaks image and
scans tracked files with pinned Gitleaks and ripsecrets versions. Run
`mise exec -- bash scripts/check-secrets.sh tree` to scan tracked files. Scanner output
never prints suspected secret values.
These checks catch accidental disclosure; they are not an independent security boundary
against a PR that changes its own workflow, scanner, or tool configuration. Review those
changes explicitly. Checkout credentials are not persisted, and the scan job has no secrets
or write permissions.

---

## ❓ FAQ

**Does AppCat collect any data?**
No accounts, analytics, or telemetry. History and settings stay on your Mac. It does fetch favicons/titles and check for updates — see [Privacy](#-privacy).

**Why does the `⌥Tab` switcher not show other apps' windows?**
It needs Accessibility permission. Grant it in System Settings → Privacy & Security → Accessibility, then reopen the switcher.

**Can I make it keyboard-first?**
Yes. Use Settings → Shortcuts for hold-to-switch or service-key activation, and assign per-browser/per-app picker hotkeys in Settings → Browsers or Settings → Apps.

**Does this work with Raycast/Alfred link handlers?**
Yes — anything that opens the system default browser goes through AppCat.

**How do I uninstall?**
Quit AppCat, drag it from Applications to Trash, and reset your default browser in System Settings.

---

## 🗺️ Roadmap

- [ ] **Hotkey-only mode** (skip the picker UI entirely)
- [ ] **Per-domain profile selection** (auto-pick a browser profile from the URL)
- [ ] **iCloud sync** for rules & settings across Macs
- [ ] **Open in an existing tab** when the target is already loaded

---

## 📄 License

[MIT License](LICENSE) — use it, fork it, whatever.

---

## 🙏 Acknowledgments

Built by [@rmarinsky](https://github.com/rmarinsky). Inspired by Choosy, Browserosaurus, and Velja — free, open-source, and actually maintained.

Sibling apps: **[Papuga](https://github.com/rmarinsky/papuga)** (keyboard-layout fixer) and Diduny.

---

## 💬 Feedback

- ⭐ Star the repo
- 🐛 [Report a bug](https://github.com/rmarinsky/AppCat/issues)
- 💡 Suggest a feature
- [Releases](https://github.com/rmarinsky/AppCat/releases)
