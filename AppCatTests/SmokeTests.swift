@testable import AppCat
import AppKit
import ApplicationServices
import SwiftUI
import XCTest

final class SmokeTests: XCTestCase {
    func testTargetLoads() {
        XCTAssertTrue(true)
    }

    func testBundleDeclaresDefaultWildcardFileHandler() throws {
        let documentTypes = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]]
        )
        let wildcardType = try XCTUnwrap(documentTypes.first { documentType in
            let extensions = documentType["CFBundleTypeExtensions"] as? [String]
            return extensions == ["*"]
        })

        XCTAssertEqual(wildcardType["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(wildcardType["LSHandlerRank"] as? String, "Default")
        XCTAssertNil(wildcardType["LSItemContentTypes"])
    }

    func testCustomFileFormatsArePickerAppMatches() throws {
        let app = makeApp(id: "test.editor.yaml", customFormats: ["yaml"])
        let url = try makeTempFile(named: "config.yaml")

        let matches = PickerItem.matchingApps(for: url, in: [app])

        XCTAssertEqual(matches.map(\.id), ["test.editor.yaml"])
    }

    func testCustomFileFormatsOverrideDetectedFormats() throws {
        let app = makeApp(
            id: "test.editor.override",
            customFormats: ["yaml"],
            detectedFormats: ["md"]
        )
        let url = try makeTempFile(named: "README.md")

        let matches = PickerItem.matchingApps(for: url, in: [app])

        XCTAssertFalse(matches.contains(where: { $0.id == "test.editor.override" }))
    }

    func testExactFormatsRankBeforeUniversalEditorsForKnownAndUnknownFiles() throws {
        let exactEditor = makeApp(id: "test.editor.yaml", customFormats: ["yaml"])
        let universalEditor = makeApp(id: "test.editor.universal", handlesAllFiles: true)
        let yamlURL = try makeTempFile(named: "config.yaml")
        let jsonURL = try makeTempFile(named: "payload.json")
        let unknownURL = try makeTempFile(named: "payload.romanunknownformat")

        XCTAssertEqual(
            InstalledApp.rankedFileApps(
                candidates: [universalEditor, exactEditor],
                url: yamlURL,
                capableIDs: [],
                hiddenBrowserIDs: []
            ).map(\.id),
            ["test.editor.yaml", "test.editor.universal"]
        )
        XCTAssertEqual(PickerItem.matchingApps(for: jsonURL, in: [exactEditor, universalEditor]).map(\.id), [
            "test.editor.universal",
        ])
        XCTAssertEqual(PickerItem.matchingApps(for: unknownURL, in: [exactEditor, universalEditor]).map(\.id), [
            "test.editor.universal",
        ])
    }

    func testFilePickerRanksCustomThenDeclaredThenLaunchServicesThenUniversal() throws {
        let custom = makeApp(id: "test.editor.custom", sortOrder: 3, customFormats: ["yaml"])
        let declared = makeApp(id: "test.editor.declared", sortOrder: 2, detectedFormats: ["yaml"])
        let launchServices = makeApp(id: "test.editor.launch-services", sortOrder: 1)
        let universal = makeApp(id: "test.editor.universal", sortOrder: 0, handlesAllFiles: true)
        let url = try makeTempFile(named: "config.yaml")

        let ranked = InstalledApp.rankedFileApps(
            candidates: [universal, launchServices, declared, custom],
            url: url,
            capableIDs: [launchServices.id],
            hiddenBrowserIDs: []
        )

        XCTAssertEqual(ranked.map(\.id), [custom.id, declared.id, launchServices.id, universal.id])
    }

    func testFormatNormalizationPreservesServiceFileTokens() {
        XCTAssertEqual(InstalledApp.normalizedFileFormat(".env.local"), "env.local")
        XCTAssertEqual(InstalledApp.normalizedFileFormat("docker-compose.yml"), "docker-compose.yml")
        XCTAssertEqual(InstalledApp.normalizedFileFormat(" YAML "), "yaml")
    }

    func testCanOpenTargetDropsAppsThatOpenNeitherFilesNorLinks() {
        XCTAssertFalse(makeApp(id: "test.inert").canOpenTarget)
        XCTAssertTrue(makeApp(id: "test.file", detectedFormats: ["txt"]).canOpenTarget)
        XCTAssertTrue(makeApp(id: "test.host", hostPatterns: ["slack.com"]).canOpenTarget)
        XCTAssertTrue(makeApp(id: "test.scheme", urlSchemes: ["slack"]).canOpenTarget)
    }

    func testDeveloperFilesHideLaunchServicesBrowsersButKeepEditors() throws {
        let yamlURL = try makeTempFile(named: "config.yaml")
        let editor = makeApp(id: "test.editor", customFormats: ["yaml"])
        let browser = makeApp(id: "com.apple.Safari", displayName: "Safari")

        let ranked = InstalledApp.rankedFileApps(
            candidates: [editor, browser],
            url: yamlURL,
            capableIDs: ["test.editor", "com.apple.Safari"],
            hiddenBrowserIDs: ["com.apple.Safari"]
        )

        XCTAssertEqual(ranked.map(\.id), ["test.editor"])
    }

    func testWebMarkupFilesKeepBrowsersAsCandidates() throws {
        // For html (not a developer file) the caller passes an empty hidden-browser set, so a
        // browser that LaunchServices reports as capable still appears alongside the editor.
        let htmlURL = try makeTempFile(named: "index.html")
        let editor = makeApp(id: "test.editor", customFormats: ["html"])
        let browser = makeApp(id: "com.apple.Safari", displayName: "Safari")

        let ranked = InstalledApp.rankedFileApps(
            candidates: [editor, browser],
            url: htmlURL,
            capableIDs: ["test.editor", "com.apple.Safari"],
            hiddenBrowserIDs: []
        )

        XCTAssertEqual(Set(ranked.map(\.id)), ["test.editor", "com.apple.Safari"])
    }

    func testBrowsersOnlyMatchWebAndPreviewFileFormats() throws {
        let browser = makeBrowser()
        let supportedNames = ["index.html", "image.svg", "document.pdf", "page.webarchive", "link.webloc", "mail.mhtml"]
        let unsupportedNames = ["data.json", "feed.xml", "notes.txt", "payload.romanunknownformat"]

        for name in supportedNames {
            let url = try makeTempFile(named: name)
            XCTAssertEqual(PickerItem.matchingBrowsers(for: url, in: [browser]).map(\.id), [browser.id], name)
        }

        for name in unsupportedNames {
            let url = try makeTempFile(named: name)
            XCTAssertTrue(PickerItem.matchingBrowsers(for: url, in: [browser]).isEmpty, name)
        }
    }

    func testPinnedBrowserStillMatchesDeveloperFileViaCustomFormats() throws {
        // The escape hatch: a user who added "json" to a browser's formats keeps it (Rank 0/1),
        // even though the same browser would otherwise be hidden for developer files.
        let jsonURL = try makeTempFile(named: "data.json")
        let pinnedBrowser = makeApp(id: "com.apple.Safari", displayName: "Safari", customFormats: ["json"])

        let ranked = InstalledApp.rankedFileApps(
            candidates: [pinnedBrowser],
            url: jsonURL,
            capableIDs: ["com.apple.Safari"],
            hiddenBrowserIDs: ["com.apple.Safari"]
        )

        XCTAssertEqual(ranked.map(\.id), ["com.apple.Safari"])
    }

    func testBrowserCannotUseUniversalFileCapability() throws {
        let url = try makeTempFile(named: "payload.romanunknownformat")
        let browser = makeApp(
            id: "com.apple.Safari",
            displayName: "Safari",
            handlesAllFiles: true
        )

        let ranked = InstalledApp.rankedFileApps(
            candidates: [browser],
            url: url,
            capableIDs: [],
            hiddenBrowserIDs: [browser.id]
        )

        XCTAssertTrue(ranked.isEmpty)
    }

    func testFilePickerEmptyStateOffersConfigurationOnlyForUnmatchedRoutedFiles() throws {
        let fileURL = try makeTempFile(named: "payload.romanunknownformat")
        let webURL = try XCTUnwrap(URL(string: "https://example.com"))

        XCTAssertEqual(
            PickerEmptyStatePolicy.action(
                for: fileURL,
                itemCount: 0,
                invocationSource: .linkRouting
            ),
            .configureApps
        )
        XCTAssertEqual(
            PickerEmptyStatePolicy.action(
                for: fileURL,
                itemCount: 1,
                invocationSource: .linkRouting
            ),
            .none
        )
        XCTAssertEqual(
            PickerEmptyStatePolicy.action(
                for: fileURL,
                itemCount: 0,
                invocationSource: .toggleShortcut
            ),
            .none
        )
        XCTAssertEqual(
            PickerEmptyStatePolicy.action(
                for: webURL,
                itemCount: 0,
                invocationSource: .linkRouting
            ),
            .none
        )
    }

    func testConfirmConfiguresUnmatchedRoutedFilesAndOtherwiseKeepsNormalSelection() throws {
        let fileURL = try makeTempFile(named: "payload.romanunknownformat")

        XCTAssertEqual(
            PickerConfirmPolicy.action(
                itemCount: 0,
                focusedIndex: 0,
                url: fileURL,
                invocationSource: .linkRouting
            ),
            .configureApps
        )
        XCTAssertEqual(
            PickerConfirmPolicy.action(
                itemCount: 3,
                focusedIndex: 1,
                url: fileURL,
                invocationSource: .linkRouting
            ),
            .openItem(1)
        )
        XCTAssertEqual(
            PickerConfirmPolicy.action(
                itemCount: 0,
                focusedIndex: 0,
                url: nil,
                invocationSource: .toggleShortcut
            ),
            .consume
        )
    }

    func testPickerShortcutAssignerUsesDigitsThenQwertyLetters() {
        let items = (0 ..< 12).map { index in
            PickerItem(app: makeApp(id: "test.app.\(index)"))
        }

        let assignments = PickerShortcutAssigner.assignments(for: items, positionalEnabled: true)

        XCTAssertEqual(assignments[items[0].id]?.key, "1")
        XCTAssertEqual(assignments[items[8].id]?.key, "9")
        XCTAssertEqual(assignments[items[9].id]?.key, "0")
        XCTAssertEqual(assignments[items[10].id]?.key, "q")
        XCTAssertEqual(assignments[items[11].id]?.key, "w")
    }

    func testPickerShortcutAssignerMatchesByKeyCode() throws {
        let items = (0 ..< 11).map { index in
            PickerItem(app: makeApp(id: "test.app.\(index)"))
        }
        let qKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "q"))

        let item = PickerShortcutAssigner.item(forKeyCode: qKeyCode, in: items, positionalEnabled: true)

        XCTAssertEqual(item?.id, items[10].id)
    }

    func testPickerInvocationSourceDefinesSessionInteractionPolicy() {
        // Hold-⌥Tab is excluded from `startsOnPreviousItem` deliberately: it already reaches the
        // previous window by presenting at 0 and stepping +1, so opting in would double-advance.
        let expectations: [(PickerInvocationSource, Bool, Bool, Bool, Bool, Bool, Bool)] = [
            (.linkRouting, false, false, false, true, false, false),
            (.toggleShortcut, true, false, true, true, true, true),
            (.serviceKey, true, false, true, true, true, true),
            (.holdOptionTab, true, true, false, false, false, false),
        ]

        for (
            source,
            isManual,
            isHoldToSwitch,
            refreshesSnapshot,
            requiresKeyboardFocus,
            startsOnPreviousItem,
            advancesOnRepeat
        ) in expectations {
            XCTAssertEqual(source.isManualPresentation, isManual)
            XCTAssertEqual(source.isHoldToSwitch, isHoldToSwitch)
            XCTAssertEqual(source.refreshesLiveSnapshot, refreshesSnapshot)
            XCTAssertEqual(source.requiresKeyboardFocus, requiresKeyboardFocus)
            XCTAssertEqual(source.startsOnPreviousItem, startsOnPreviousItem)
            XCTAssertEqual(source.advancesFocusOnRepeatedInvocation, advancesOnRepeat)
        }
    }

    func testPickerCellsDoNotUseNativeButtonFocusRing() {
        XCTAssertFalse(PickerCellFocusPolicy.allowsNativeFocus)
    }

    func testPickerPanelUsesBorderlessNonactivatingStyle() {
        XCTAssertTrue(PickerPanelInteractionPolicy.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(PickerPanelInteractionPolicy.styleMask.contains(.fullSizeContentView))
        XCTAssertFalse(
            PickerPanelInteractionPolicy.styleMask.contains(.titled),
            "The picker must stay borderless: a titled panel inflates the frame and its content/frame "
                + "mismatch breaks click hit-testing"
        )
    }

    @MainActor
    func testPickerHostingViewAcceptsFirstResponder() {
        let hostingView = PickerHostingView(rootView: EmptyView())

        XCTAssertTrue(hostingView.acceptsFirstResponder)
        XCTAssertTrue(
            hostingView.acceptsFirstMouse(for: nil),
            "First click on an inactive nonactivating panel must select, not activate-only"
        )
        XCTAssertTrue(
            hostingView.needsPanelToBecomeKey,
            "Picker hit-tested views must be able to make the nonactivating panel key"
        )
    }

    @MainActor
    func testPickerPanelBecomesKeyOnlyForViewsThatNeedIt() {
        let panel = NSPanel()

        PickerPanelInteractionPolicy.apply(to: panel)

        XCTAssertTrue(panel.becomesKeyOnlyIfNeeded)
    }

    func testPickerPanelUsesTheCrossApplicationFullscreenOverlayPolicy() {
        let behavior = PickerPanelInteractionPolicy.collectionBehavior
        let sources: [PickerInvocationSource] = [
            .linkRouting,
            .toggleShortcut,
            .serviceKey,
            .holdOptionTab,
        ]

        for source in sources {
            XCTAssertTrue(behavior.contains(.canJoinAllSpaces), "\(source) must join all Spaces")
            XCTAssertTrue(
                behavior.contains(.canJoinAllApplications),
                "\(source) must join other apps' fullscreen Spaces"
            )
            XCTAssertTrue(
                behavior.contains(.fullScreenAuxiliary),
                "\(source) must display beside a fullscreen window"
            )
            XCTAssertTrue(behavior.contains(.stationary), "\(source) must not move with Mission Control")
            XCTAssertTrue(behavior.contains(.ignoresCycle), "\(source) must stay out of window cycling")
            XCTAssertEqual(
                PickerPanelInteractionPolicy.windowLevel,
                NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
            )
        }
    }

    @MainActor
    func testPickerFullscreenPolicyCanBeReappliedToAReusedPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: PickerPanelInteractionPolicy.styleMask,
            backing: .buffered,
            defer: false
        )
        panel.level = .normal
        panel.collectionBehavior = []
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = true

        PickerPanelInteractionPolicy.apply(to: panel)

        XCTAssertEqual(panel.level, NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1))
        XCTAssertEqual(panel.collectionBehavior, PickerPanelInteractionPolicy.collectionBehavior)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertFalse(panel.hidesOnDeactivate)
    }

    func testPickerRestoresRegularActivationPolicyOnlyWhenApplicationIsActive() {
        XCTAssertEqual(PickerPanelInteractionPolicy.presentationActivationPolicy, .accessory)
        XCTAssertEqual(
            PickerPanelInteractionPolicy.dismissalActivationPolicy(
                isApplicationActive: true,
                isMainWindowVisibleOnActiveSpace: true
            ),
            .regular
        )
        XCTAssertEqual(
            PickerPanelInteractionPolicy.dismissalActivationPolicy(
                isApplicationActive: true,
                isMainWindowVisibleOnActiveSpace: false
            ),
            .accessory
        )
        XCTAssertEqual(
            PickerPanelInteractionPolicy.dismissalActivationPolicy(
                isApplicationActive: false,
                isMainWindowVisibleOnActiveSpace: true
            ),
            .accessory
        )
        XCTAssertEqual(
            PickerPanelInteractionPolicy.dismissalActivationPolicy(
                isApplicationActive: false,
                isMainWindowVisibleOnActiveSpace: false
            ),
            .accessory
        )
    }

    func testRegularPolicyIsRestoredWhenSettingsBecomesActiveAgain() {
        XCTAssertTrue(
            PickerPanelInteractionPolicy.shouldRestoreRegularPolicy(
                isPickerVisible: false,
                isMainWindowVisibleOnActiveSpace: true
            )
        )
        XCTAssertFalse(
            PickerPanelInteractionPolicy.shouldRestoreRegularPolicy(
                isPickerVisible: true,
                isMainWindowVisibleOnActiveSpace: true
            )
        )
        XCTAssertFalse(
            PickerPanelInteractionPolicy.shouldRestoreRegularPolicy(
                isPickerVisible: false,
                isMainWindowVisibleOnActiveSpace: false
            )
        )
    }

    func testActiveApplicationOrInterruptedSettlingWaitsForDeactivationBeforePresentingPicker() {
        XCTAssertTrue(PickerPanelInteractionPolicy.shouldWaitForApplicationDeactivation(
            isApplicationActive: true,
            wasWaitingForDeactivation: false
        ))
        XCTAssertTrue(PickerPanelInteractionPolicy.shouldWaitForApplicationDeactivation(
            isApplicationActive: false,
            wasWaitingForDeactivation: true
        ))
        XCTAssertFalse(PickerPanelInteractionPolicy.shouldWaitForApplicationDeactivation(
            isApplicationActive: false,
            wasWaitingForDeactivation: false
        ))
    }

    func testPickerRefocusesWhileInteractingAndDismissesOnClickAway() {
        let sessionID = UUID()
        // During the presentation grace period, always refocus regardless of pointer position.
        XCTAssertEqual(
            PickerPanelInteractionPolicy.keyResignAction(
                requiresKeyboardFocus: true,
                isInDismissGracePeriod: true,
                isPointerInsidePanel: false,
                observedSessionID: sessionID,
                activeSessionID: sessionID
            ),
            .refocus
        )
        // Pointer over the panel: activation churn (LaunchServices settling, focus steal) must not
        // tear the picker down out from under an in-flight click — refocus to reclaim key + active.
        XCTAssertEqual(
            PickerPanelInteractionPolicy.keyResignAction(
                requiresKeyboardFocus: true,
                isInDismissGracePeriod: false,
                isPointerInsidePanel: true,
                observedSessionID: sessionID,
                activeSessionID: sessionID
            ),
            .refocus
        )
        // Pointer outside the panel and past the grace period: a genuine click-away, so dismiss.
        XCTAssertEqual(
            PickerPanelInteractionPolicy.keyResignAction(
                requiresKeyboardFocus: true,
                isInDismissGracePeriod: false,
                isPointerInsidePanel: false,
                observedSessionID: sessionID,
                activeSessionID: sessionID
            ),
            .dismiss
        )
        XCTAssertEqual(
            PickerPanelInteractionPolicy.keyResignAction(
                requiresKeyboardFocus: false,
                isInDismissGracePeriod: false,
                isPointerInsidePanel: false,
                observedSessionID: sessionID,
                activeSessionID: sessionID
            ),
            .ignore
        )
    }

    func testServiceAndTogglePickersRequireFreshWindowsBeforePresentation() {
        XCTAssertTrue(PickerInvocationSource.serviceKey.requiresFreshSnapshotBeforePresentation)
        XCTAssertTrue(PickerInvocationSource.toggleShortcut.requiresFreshSnapshotBeforePresentation)
        XCTAssertFalse(PickerInvocationSource.holdOptionTab.requiresFreshSnapshotBeforePresentation)
        XCTAssertFalse(PickerInvocationSource.linkRouting.requiresFreshSnapshotBeforePresentation)
    }

    @MainActor
    func testSwitcherUsesFreshRuntimeAppAndIconBeforeInstalledAppRescan() throws {
        let bundleID = "test.runtime.editor"
        let runtimeIcon = NSImage(size: NSSize(width: 32, height: 32))
        var runtimeApp = makeApp(id: bundleID, displayName: "Runtime Editor")
        runtimeApp.icon = runtimeIcon

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [bundleID],
            windowsByAppID: [:],
            regularBundleIDs: [bundleID],
            runningAppsByBundleID: [bundleID: runtimeApp]
        )

        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.app?.id, bundleID)
        XCTAssertEqual(item.displayName, "Runtime Editor")
        XCTAssertTrue(item.icon === runtimeIcon)
    }

    @MainActor
    func testSwitcherPrefersCurrentRuntimeIconForConfiguredApp() throws {
        let bundleID = "test.runtime.cursor"
        let configuredIcon = NSImage(size: NSSize(width: 16, height: 16))
        let runtimeIcon = NSImage(size: NSSize(width: 32, height: 32))
        var configuredApp = makeApp(id: bundleID, displayName: "Cursor")
        configuredApp.icon = configuredIcon
        var runtimeApp = configuredApp
        runtimeApp.icon = runtimeIcon

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [configuredApp],
            appUsage: [:],
            runningBundleIDs: [bundleID],
            windowsByAppID: [:],
            regularBundleIDs: [bundleID],
            runningAppsByBundleID: [bundleID: runtimeApp]
        )

        XCTAssertTrue(try XCTUnwrap(items.first).icon === runtimeIcon)
    }

    @MainActor
    func testRoutingPickerAlsoPrefersCurrentRuntimeIcon() throws {
        let bundleID = "test.runtime.router"
        let runtimeIcon = NSImage(size: NSSize(width: 32, height: 32))
        let configuredApp = makeApp(
            id: bundleID,
            displayName: "Runtime Router",
            hostPatterns: ["example.com"]
        )
        var runtimeApp = configuredApp
        runtimeApp.icon = runtimeIcon

        let items = try PickerItem.items(
            for: XCTUnwrap(URL(string: "https://example.com/path")),
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [configuredApp],
            appUsage: [:],
            runningAppsByBundleID: [bundleID: runtimeApp]
        )

        XCTAssertTrue(try XCTUnwrap(items.first).icon === runtimeIcon)
    }

    func testPrivateModeModifiersApplyOnlyToLinkRoutingShortcuts() {
        assertOpenMode(.privateMode, modifiers: [.option], source: .linkRouting)
        assertOpenMode(.privateMode, modifiers: [.shift], source: .linkRouting)
        assertOpenMode(.normal, modifiers: [], source: .linkRouting)
        assertOpenMode(.normal, modifiers: [.option], source: .serviceKey)
    }

    func testOnlyVisibleHoldPickerOpensFocusedItemOnOptionRelease() {
        XCTAssertTrue(PickerInvocationSource.holdOptionTab.opensFocusedItemOnOptionRelease(isPickerVisible: true))
        XCTAssertFalse(PickerInvocationSource.holdOptionTab.opensFocusedItemOnOptionRelease(isPickerVisible: false))
        XCTAssertFalse(PickerInvocationSource.serviceKey.opensFocusedItemOnOptionRelease(isPickerVisible: true))
    }

    func testRepeatedManualShortcutStepsThroughVisiblePicker() {
        XCTAssertEqual(
            PickerManualActivationPolicy.action(
                isPickerVisible: true,
                isPresentationPending: false,
                advancesOnRepeat: true
            ),
            .advanceFocus(delta: 1)
        )
    }

    func testRepeatedManualShortcutConfirmsWhenAdvancingIsDisabled() {
        XCTAssertEqual(
            PickerManualActivationPolicy.action(
                isPickerVisible: true,
                isPresentationPending: false,
                advancesOnRepeat: false
            ),
            .confirmFocusedItem
        )
    }

    /// A second press during the window-enumeration wait is the ⌘Tab "two windows back" gesture:
    /// nothing is on screen yet to cancel, so it must bank a step rather than drop the session.
    func testRepeatedManualShortcutStepsWhilePresentationIsPending() {
        XCTAssertEqual(
            PickerManualActivationPolicy.action(
                isPickerVisible: false,
                isPresentationPending: true,
                advancesOnRepeat: true
            ),
            .advanceFocus(delta: 1)
        )
    }

    func testRepeatedManualShortcutCancelsPendingPresentationWhenAdvancingIsDisabled() {
        XCTAssertEqual(
            PickerManualActivationPolicy.action(
                isPickerVisible: false,
                isPresentationPending: true,
                advancesOnRepeat: false
            ),
            .cancelPendingPresentation
        )
    }

    func testManualShortcutPresentsPickerWhenIdle() {
        for advancesOnRepeat in [true, false] {
            XCTAssertEqual(
                PickerManualActivationPolicy.action(
                    isPickerVisible: false,
                    isPresentationPending: false,
                    advancesOnRepeat: advancesOnRepeat
                ),
                .presentPicker
            )
        }
    }

    func testHoldOptionTabInvokesOpenCallbackWhenOptionIsReleased() throws {
        let listener = PickerActivationListener()
        let step = expectation(description: "Tab advances picker focus")
        let release = expectation(description: "Option release confirms focused item")
        listener.onHoldStep = { delta in
            XCTAssertEqual(delta, 1)
            step.fulfill()
        }
        listener.onHoldRelease = {
            release.fulfill()
        }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .holdOptionTab,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45
        ))
        defer { listener.stop() }

        let tabDown = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: 48,
            keyDown: true
        ))
        tabDown.flags = [.maskAlternate]
        _ = listener.handle(type: .keyDown, event: tabDown)

        let optionUp = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: 58,
            keyDown: false
        ))
        optionUp.flags = []
        _ = listener.handle(type: .flagsChanged, event: optionUp)

        wait(for: [step, release], timeout: 1)
    }

    func testHoldOptionTabReleasesWhenOptionReleaseWasMissed() throws {
        let listener = PickerActivationListener()
        let release = expectation(description: "Missed Option release still confirms focused item")
        var optionDown = true
        listener.isOptionKeyDown = { optionDown }
        listener.onHoldRelease = { release.fulfill() }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .holdOptionTab,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45
        ))
        defer { listener.stop() }

        let tabDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        tabDown.flags = [.maskAlternate]
        _ = listener.handle(type: .keyDown, event: tabDown)

        // Option still held: the session must survive a reconcile.
        listener.reconcileHoldWithPhysicalModifiers()

        // The tap was disabled while Option came up, so no flagsChanged ever arrives.
        optionDown = false
        let disabled = try XCTUnwrap(CGEvent(source: nil))
        _ = listener.handle(type: .tapDisabledByTimeout, event: disabled)

        wait(for: [release], timeout: 1)
    }

    func testHoldShiftOptionTabRepeatsWhileTabIsHeld() throws {
        let listener = PickerActivationListener()
        var steps: [Int] = []
        var tabDown = true
        var shiftDown = true
        listener.isTabKeyDown = { tabDown }
        listener.isOptionKeyDown = { true }
        listener.isShiftKeyDown = { shiftDown }
        listener.onHoldStep = { steps.append($0) }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .holdOptionTab,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45
        ))
        defer { listener.stop() }

        let press = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        press.flags = [.maskAlternate, .maskShift]
        XCTAssertNil(listener.handle(type: .keyDown, event: press))

        // A system autorepeat is swallowed without a second step: the repeat tick owns repeats.
        let autorepeat = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        autorepeat.flags = [.maskAlternate, .maskShift]
        autorepeat.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertNil(listener.handle(type: .keyDown, event: autorepeat))

        listener.holdTabRepeatTick()
        shiftDown = false
        listener.holdTabRepeatTick()
        tabDown = false
        listener.holdTabRepeatTick()

        XCTAssertEqual(steps, [-1, -1, 1])
    }

    func testToggleShortcutIsSwallowedAndFiresOnKeyDown() throws {
        let listener = PickerActivationListener()
        let fired = expectation(description: "Toggle shortcut opens the picker")
        listener.onToggleShortcut = { fired.fulfill() }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        ))
        defer { listener.stop() }

        let tabDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        // Real events carry device-side bits alongside the modifier; matching must survive them.
        tabDown.flags = [.maskAlternate, .maskNonCoalesced]
        XCTAssertNil(listener.handle(type: .keyDown, event: tabDown), "key down must be swallowed")

        let tabUp = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: false))
        tabUp.flags = []
        XCTAssertNil(listener.handle(type: .keyUp, event: tabUp), "key up must be swallowed")

        wait(for: [fired], timeout: 1)
    }

    func testHeldToggleShortcutRepeatsUntilReleased() throws {
        let listener = PickerActivationListener()
        var repeats = 0
        var isDown = true
        listener.onToggleShortcutRepeat = { repeats += 1 }
        listener.isToggleShortcutDown = { _ in isDown }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        ))
        defer { listener.stop() }

        listener.toggleRepeatTick()
        XCTAssertEqual(repeats, 0, "nothing repeats before the shortcut is pressed")

        let press = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        press.flags = [.maskAlternate]
        XCTAssertNil(listener.handle(type: .keyDown, event: press))
        listener.toggleRepeatTick()
        listener.toggleRepeatTick()
        XCTAssertEqual(repeats, 2)

        isDown = false
        listener.toggleRepeatTick()
        isDown = true
        let release = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: false))
        XCTAssertNil(listener.handle(type: .keyUp, event: release))
        listener.toggleRepeatTick()
        XCTAssertEqual(repeats, 2, "a lost or real key up ends the repeat")
    }

    func testHotKeyFallbackRepeatsWhileTheShortcutIsHeld() {
        let listener = PickerActivationListener()
        var repeats = 0
        var isDown = true
        listener.onToggleShortcutRepeat = { repeats += 1 }
        listener.isToggleShortcutDown = { _ in isDown }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        ))
        defer { listener.stop() }

        listener.beginToggleRepeatWithoutEventTap()
        listener.toggleRepeatTick()
        XCTAssertEqual(repeats, 1)
        isDown = false
        listener.toggleRepeatTick()
        XCTAssertEqual(repeats, 1, "the repeat stops once the keys are released")
    }

    func testToggleShortcutIgnoresNonMatchingModifiers() throws {
        let listener = PickerActivationListener()
        listener.onToggleShortcut = { XCTFail("⌥⌘Tab must not trigger an ⌥Tab shortcut") }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        ))
        defer { listener.stop() }

        let tabDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        tabDown.flags = [.maskAlternate, .maskCommand]
        XCTAssertNotNil(listener.handle(type: .keyDown, event: tabDown), "must pass through")
    }

    func testToggleShortcutIsReleasedWhileRecording() throws {
        let listener = PickerActivationListener()
        listener.onToggleShortcut = { XCTFail("shortcut must not fire while recording") }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        ))
        defer { listener.stop() }
        listener.setRecordingShortcut(true)

        let tabDown = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 48, keyDown: true))
        tabDown.flags = [.maskAlternate]
        XCTAssertNotNil(
            listener.handle(type: .keyDown, event: tabDown),
            "the recorder must be able to capture the combination it is replacing"
        )
    }

    func testToggleModeNeedsEventTapOnlyWithAShortcut() {
        let withShortcut = PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .off,
            serviceTapCount: .two,
            serviceTapInterval: 0.45,
            toggleShortcut: PickerToggleShortcut(keyCode: 48, modifiers: [.maskAlternate])
        )
        XCTAssertTrue(withShortcut.needsEventTap)
        XCTAssertFalse(PickerActivationSettings.defaultValue.needsEventTap)
    }

    func testServiceKeyColdFirstEscapePassesThroughForMultiTap() throws {
        let listener = PickerActivationListener()
        var triggered = false
        listener.onServiceKeyTrigger = { triggered = true }
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .escape,
            serviceTapCount: .two,
            serviceTapInterval: 0.45
        ))
        defer { listener.stop() }

        let escape = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: 53,
            keyDown: true
        ))
        // Cold first tap: counted but not swallowed.
        XCTAssertNotNil(listener.handle(type: .keyDown, event: escape))
        XCTAssertFalse(triggered)

        // Second tap within the sequence: swallowed and triggers.
        let trigger = expectation(description: "Service key completed")
        listener.onServiceKeyTrigger = { trigger.fulfill() }
        XCTAssertNil(listener.handle(type: .keyDown, event: escape))
        wait(for: [trigger], timeout: 1)
    }

    func testServiceKeyAutorepeatPassesThrough() throws {
        let listener = PickerActivationListener()
        listener.configureForDirectHandleTesting(settings: PickerActivationSettings(
            mode: .toggleShortcut,
            serviceKey: .escape,
            serviceTapCount: .one,
            serviceTapInterval: 0.45
        ))
        defer { listener.stop() }

        let escape = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: 53,
            keyDown: true
        ))
        escape.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertNotNil(listener.handle(type: .keyDown, event: escape))
    }

    @MainActor
    func testPickerPresentationPendingDoesNotBlockReopenPolicy() {
        // Dock reopen keys off isPickerVisible only — pending presentation must not block it.
        XCTAssertTrue(
            PickerPanelInteractionPolicy.shouldRestoreRegularPolicy(
                isPickerVisible: false,
                isMainWindowVisibleOnActiveSpace: true
            )
        )
        let state = AppState()
        state.isPickerPresentationPending = true
        state.isPickerVisible = false
        XCTAssertTrue(state.isPickerSessionActive)
        XCTAssertFalse(state.isPickerVisible)
    }

    func testPickerSurfaceUsesSharedAdaptiveNeutralTint() throws {
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let darkTint = PickerSurfaceAppearance.adaptiveTint(for: darkAppearance)
        let lightTint = PickerSurfaceAppearance.adaptiveTint(for: lightAppearance)

        XCTAssertEqual(darkTint.alphaComponent, 0.08, accuracy: 0.001)
        XCTAssertEqual(lightTint.alphaComponent, 0.04, accuracy: 0.001)
    }

    func testPickerShortcutAssignerShowsConfiguredAndPositionalKeys() throws {
        let configuredKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "f"))
        let configured = PickerItem(app: makeApp(
            id: "test.figma",
            hotkey: "f",
            hotkeyKeyCode: configuredKeyCode
        ))
        let positional = PickerItem(app: makeApp(id: "test.cursor"))
        let items = [configured, positional]

        let assignments = PickerShortcutAssigner.assignments(
            for: items,
            positionalEnabled: true
        )

        XCTAssertEqual(assignments[configured.id]?.source, .configured)
        XCTAssertEqual(assignments[positional.id]?.source, .positional)
    }

    func testHoldPickerShortcutAssignerOpensItemsByKey() throws {
        let configuredKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "f"))
        let configured = PickerItem(app: makeApp(
            id: "test.figma",
            hotkey: "f",
            hotkeyKeyCode: configuredKeyCode
        ))

        let item = PickerShortcutAssigner.item(
            forKeyCode: configuredKeyCode,
            in: [configured],
            positionalEnabled: true
        )

        XCTAssertEqual(item?.id, configured.id)
    }

    @MainActor
    func testServiceKeyPickerIndexesOverflowItemsWithLettersWhenHoldModeIsConfigured() throws {
        let state = AppState()
        state.pickerActivationMode = .holdOptionTab
        state.pickerInvocationSource = .serviceKey
        let items = (0 ..< 11).map { index in
            PickerItem(app: makeApp(id: "test.service.\(index)"))
        }
        let zeroKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "0"))
        let qKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "q"))

        let assignments = PickerShortcutAssigner.assignments(
            for: items,
            positionalEnabled: true
        )
        let selectedItem = PickerShortcutAssigner.item(
            forKeyCode: qKeyCode,
            in: items,
            positionalEnabled: true
        )

        XCTAssertTrue(state.pickerInvocationSource.refreshesLiveSnapshot)
        XCTAssertEqual(assignments[items[0].id]?.key, "1")
        XCTAssertEqual(assignments[items[9].id]?.key, "0")
        XCTAssertEqual(assignments[items[10].id]?.key, "q")
        XCTAssertEqual(
            PickerShortcutAssigner.item(
                forKeyCode: zeroKeyCode,
                in: items,
                positionalEnabled: true
            )?.id,
            items[9].id
        )
        XCTAssertEqual(selectedItem?.id, items[10].id)
    }

    func testRoutingPickerKeepsPositionalLetterDirectSelection() throws {
        let items = (0 ..< 11).map { index in
            PickerItem(app: makeApp(id: "test.routing.\(index)"))
        }
        let qKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "q"))

        let selectedItem = PickerShortcutAssigner.item(
            forKeyCode: qKeyCode,
            in: items,
            positionalEnabled: true
        )

        XCTAssertEqual(selectedItem?.id, items[10].id)
    }

    func testConfiguredPickerShortcutOpensItemByKey() throws {
        let configuredKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "f"))
        let configured = PickerItem(app: makeApp(
            id: "test.figma",
            hotkey: "f",
            hotkeyKeyCode: configuredKeyCode
        ))

        let item = PickerShortcutAssigner.item(
            forKeyCode: configuredKeyCode,
            in: [configured],
            positionalEnabled: true
        )

        XCTAssertEqual(item?.id, configured.id)
    }

    func testPickerPanelWidthUsesContentWidthForSmallItemCounts() {
        let expected: CGFloat = 342

        let width = PickerMetrics.panelWidth(itemCount: 3, availableWidth: 1200)

        XCTAssertEqual(width, expected, accuracy: 0.001)
    }

    func testPickerMetricsScaleTogether() {
        let scale: CGFloat = 1.35

        XCTAssertEqual(PickerMetrics.iconSize(scale: scale), 118.8, accuracy: 0.001)
        XCTAssertEqual(PickerMetrics.itemWidth(scale: scale), 126.9, accuracy: 0.001)
        XCTAssertEqual(PickerMetrics.panelWidth(itemCount: 3, availableWidth: 1200, scale: scale), 461.7, accuracy: 0.001)
    }

    func testRoutingFooterReservesEqualScaledShortcutGapsWithoutOverlap() {
        for scale: CGFloat in [0.5, 1, 2] {
            let gap = PickerMetrics.shortcutVerticalGap(scale: scale)
            let footerGap = PickerMetrics.panelHeight(showsIncognitoHint: true, scale: scale)
                - PickerMetrics.scrollHeight(showsIncognitoHint: true, scale: scale)
                - PickerMetrics.hintHeight(scale: scale)
                - PickerMetrics.hintBottomInset(scale: scale)

            XCTAssertEqual(gap, 4 * scale, accuracy: 0.001)
            XCTAssertEqual(footerGap, gap, accuracy: 0.001)
            XCTAssertGreaterThan(
                PickerMetrics.panelHeight(showsIncognitoHint: true, scale: scale),
                PickerMetrics.scrollHeight(showsIncognitoHint: true, scale: scale)
                    + PickerMetrics.hintHeight(scale: scale)
            )
        }
    }

    func testPickerIconGapUsesCompactAppSwitcherSpacing() {
        let iconGap = PickerMetrics.itemWidth()
            - PickerMetrics.iconSize()
            + PickerMetrics.itemSpacing()
        let focusGap = PickerMetrics.itemWidth()
            - PickerMetrics.iconChromeSize()
            + PickerMetrics.itemSpacing()

        XCTAssertEqual(iconGap, 8, accuracy: 0.001)
        XCTAssertEqual(focusGap, 4, accuracy: 0.001)
    }

    func testPickerPanelWidthClampsToAvailableScreenWidth() {
        let width = PickerMetrics.panelWidth(itemCount: 40, availableWidth: 700)

        XCTAssertEqual(width, 684, accuracy: 0.001)
    }

    func testManualPickerPanelCentersInVisibleFrame() {
        let origin = PickerPanelPositioning.centeredOrigin(
            panelSize: NSSize(width: 352, height: 162),
            visibleFrame: NSRect(x: 100, y: 50, width: 1200, height: 800)
        )

        XCTAssertEqual(origin.x, 524, accuracy: 0.001)
        XCTAssertEqual(origin.y, 369, accuracy: 0.001)
    }

    func testRoutingPickerPanelPositionsNearCursor() {
        let origin = PickerPanelPositioning.nearCursorOrigin(
            mouseLocation: NSPoint(x: 700, y: 500),
            panelSize: NSSize(width: 352, height: 162),
            visibleFrame: NSRect(x: 100, y: 50, width: 1200, height: 800),
            scale: 1
        )

        XCTAssertEqual(origin.x, 524, accuracy: 0.001)
        XCTAssertEqual(origin.y, 459, accuracy: 0.001)
    }

    func testRoutingPickerPanelPositionClampsToVisibleFrame() {
        let origin = PickerPanelPositioning.nearCursorOrigin(
            mouseLocation: NSPoint(x: 40, y: 30),
            panelSize: NSSize(width: 352, height: 162),
            visibleFrame: NSRect(x: 100, y: 50, width: 1200, height: 800),
            scale: 1
        )

        XCTAssertEqual(origin.x, 108, accuracy: 0.001)
        XCTAssertEqual(origin.y, 58, accuracy: 0.001)
    }

    func testTypeAheadFocusesAppByName() {
        let items = [
            PickerItem(app: makeApp(id: "test.cursor", displayName: "Cursor")),
            PickerItem(app: makeApp(id: "test.figma", displayName: "Figma")),
        ]

        XCTAssertEqual(PickerTypeAheadMatcher.firstMatchIndex(in: items, query: "fig"), 1)
    }

    func testTypeAheadFocusesWindowByTitle() {
        let app = makeApp(id: "test.cursor", displayName: "Cursor")
        let items = [
            PickerItem(app: makeApp(id: "test.figma", displayName: "Figma")),
            PickerItem(app: app, windowTarget: AppWindowTarget(bundleID: app.id, title: "mac apps", index: 0)),
        ]

        XCTAssertEqual(PickerTypeAheadMatcher.firstMatchIndex(in: items, query: "mac"), 1)
    }

    func testTypeAheadFocusesBrowserProfile() {
        let profile = BrowserProfile(directoryName: "Default", displayName: "Work", email: "work@example.com")
        let items = [
            PickerItem(app: makeApp(id: "test.figma", displayName: "Figma")),
            PickerItem(browser: makeBrowser(profiles: [profile]), profile: profile),
        ]

        XCTAssertEqual(PickerTypeAheadMatcher.firstMatchIndex(in: items, query: "wor"), 1)
        XCTAssertEqual(PickerTypeAheadMatcher.firstMatchIndex(in: items, query: "edge"), nil)
        XCTAssertEqual(PickerTypeAheadMatcher.firstMatchIndex(in: items, query: "chrome"), 1)
    }

    func testPickerShortcutAssignerUsesAppHotkeys() throws {
        let item = PickerItem(app: makeApp(id: "test.figma", displayName: "Figma", hotkey: "f", hotkeyKeyCode: 3))
        let fKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "f"))

        let match = PickerShortcutAssigner.item(forKeyCode: fKeyCode, in: [item], positionalEnabled: true)

        XCTAssertEqual(match?.id, item.id)
    }

    func testPickerShortcutAssignerMatchesBrowserAndProfileHotkeysByKeyCode() throws {
        var browser = makeBrowser()
        browser.hotkey = "b"
        browser.hotkeyKeyCode = try XCTUnwrap(KeyCodeMap.keyCode(for: "b"))
        let profile = try BrowserProfile(
            directoryName: "Default",
            displayName: "Work",
            email: nil,
            hotkey: "w",
            hotkeyKeyCode: XCTUnwrap(KeyCodeMap.keyCode(for: "w"))
        )
        let profileBrowser = makeBrowser(profiles: [profile])
        let items = [
            PickerItem(browser: browser),
            PickerItem(browser: profileBrowser, profile: profile),
        ]

        XCTAssertEqual(
            try PickerShortcutAssigner.item(
                forKeyCode: XCTUnwrap(KeyCodeMap.keyCode(for: "b")),
                in: items,
                positionalEnabled: true
            )?.id,
            browser.id
        )
        XCTAssertEqual(
            try PickerShortcutAssigner.item(
                forKeyCode: XCTUnwrap(KeyCodeMap.keyCode(for: "w")),
                in: items,
                positionalEnabled: true
            )?.id,
            "\(profileBrowser.id):\(profile.directoryName)"
        )
    }

    func testPickerShortcutAssignerSkipsConfiguredKeyForPositionalPool() throws {
        let appWithCustomKey = try PickerItem(app: makeApp(
            id: "test.custom",
            hotkey: "q",
            hotkeyKeyCode: XCTUnwrap(KeyCodeMap.keyCode(for: "q"))
        ))
        let positionalItems = (0 ..< 11).map { index in
            PickerItem(app: makeApp(id: "test.positional.\(index)"))
        }
        let items = [appWithCustomKey] + positionalItems

        let assignments = PickerShortcutAssigner.assignments(for: items, positionalEnabled: true)

        XCTAssertEqual(assignments[appWithCustomKey.id]?.key, "q")
        XCTAssertEqual(assignments[positionalItems[0].id]?.key, "1")
        XCTAssertEqual(assignments[positionalItems[9].id]?.key, "0")
        XCTAssertEqual(assignments[positionalItems[10].id]?.key, "w")
    }

    func testPickerShortcutAssignerShowsConfiguredKeyOnOnlyFirstWindowItem() throws {
        let app = try makeApp(
            id: "test.cursor",
            displayName: "Cursor",
            hotkey: "c",
            hotkeyKeyCode: XCTUnwrap(KeyCodeMap.keyCode(for: "c"))
        )
        let items = [
            PickerItem(app: app, windowTarget: AppWindowTarget(bundleID: app.id, title: "One", index: 0)),
            PickerItem(app: app, windowTarget: AppWindowTarget(bundleID: app.id, title: "Two", index: 1)),
        ]

        let assignments = PickerShortcutAssigner.assignments(for: items, positionalEnabled: true)

        XCTAssertEqual(assignments[items[0].id]?.key, "c")
        XCTAssertEqual(assignments[items[0].id]?.source, .configured)
        XCTAssertEqual(assignments[items[1].id]?.key, "1")
        XCTAssertEqual(assignments[items[1].id]?.source, .positional)
    }

    func testBrowserConfigPreservesBrowserAndProfileHotkeySymbols() {
        let profile = BrowserProfile(
            directoryName: "Default",
            displayName: "Work",
            email: nil,
            hotkey: ".",
            hotkeyKeyCode: 47
        )
        var browser = makeBrowser(profiles: [profile])
        browser.hotkey = "/"
        browser.hotkeyKeyCode = 44

        let config = BrowserConfig(from: browser)

        XCTAssertEqual(config.hotkey, "/")
        XCTAssertEqual(config.hotkeyKeyCode, 44)
        XCTAssertEqual(config.profileHotkeys?["Default"], ".")
        XCTAssertEqual(config.profileHotkeyKeyCodes?["Default"], 47)
    }

    func testWindowFilterRejectsKnownMenuCommandTitles() {
        let commandTitles = [
            "Show Next Tab",
            "Merge All Windows",
            "Move Tab to New Window",
            "Close All",
            "New Group",
            "Add Contact",
            "Toggle Full Screen",
        ]
        let candidates = commandTitles.enumerated().map { index, title in
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: title,
                index: index,
                source: .ax,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isMinimized: false,
                isModal: false
            )
        }

        XCTAssertTrue(WindowEnumerator.filteredWindowCandidates(candidates).isEmpty)
    }

    func testAXWindowRoleFilterRejectsFinderDesktopElement() {
        XCTAssertFalse(WindowEnumerator.isApplicationWindowRole(kAXScrollAreaRole as String))
        XCTAssertTrue(WindowEnumerator.isApplicationWindowRole(kAXWindowRole as String))
    }

    func testCoreGraphicsSnapshotLoadsOnlyOncePerEnumerationPass() {
        var loadCount = 0
        var snapshot = WindowEnumerator.CoreGraphicsSnapshot()

        let first = snapshot.windowInfo {
            loadCount += 1
            return [["window": 1]]
        }
        let second = snapshot.windowInfo {
            loadCount += 1
            return []
        }

        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(loadCount, 1)
    }

    // MARK: - Launch z-order seed

    private func cgWindow(
        pid: pid_t,
        title: String? = nil,
        layer: Int = 0,
        alpha: Double = 1,
        isOnscreen: Bool = true,
        width: Double = 800,
        height: Double = 600
    ) -> [String: Any] {
        var info: [String: Any] = [
            kCGWindowOwnerPID as String: Int(pid),
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowIsOnscreen as String: isOnscreen,
            kCGWindowSharingState as String: 1,
            kCGWindowBounds as String: ["Width": width, "Height": height, "X": 0, "Y": 0],
        ]
        if let title { info[kCGWindowName as String] = title }
        return info
    }

    /// Apps must appear in Core Graphics stacking order, and — because `kCGWindowName` is withheld
    /// without Screen Recording — a title-less entry must still contribute its app's position.
    func testFrontToBackSeedFollowsCoreGraphicsOrderWithoutTitles() {
        let bundleIDs: [pid_t: String] = [10: "test.front", 20: "test.back"]

        let seed = WindowEnumerator.frontToBackWindows(
            windowInfo: [cgWindow(pid: 10), cgWindow(pid: 20), cgWindow(pid: 10)],
            bundleIDForPID: { bundleIDs[$0] },
            windowsForBundleID: { bundleID, _ in
                [AppWindowTarget(bundleID: bundleID, title: "\(bundleID) window", index: 0)]
            }
        )

        XCTAssertEqual(seed.map(\.bundleID), ["test.front", "test.back"])
        XCTAssertEqual(seed.map(\.title), ["test.front window", "test.back window"])
    }

    func testFrontToBackSeedSkipsNonWindowAndUnknownCoreGraphicsEntries() {
        let seed = WindowEnumerator.frontToBackWindows(
            windowInfo: [
                cgWindow(pid: 99), // no bundle id mapping (not a regular app / AppCat itself)
                cgWindow(pid: 10, layer: 25), // menu bar / overlay layer
                cgWindow(pid: 10, isOnscreen: false),
                cgWindow(pid: 10, width: 20, height: 20), // too small to be a content window
                cgWindow(pid: 10),
            ],
            bundleIDForPID: { $0 == 10 ? "test.app" : nil },
            windowsForBundleID: { bundleID, _ in
                [AppWindowTarget(bundleID: bundleID, title: "Window", index: 0)]
            }
        )

        XCTAssertEqual(seed.map(\.bundleID), ["test.app"])
    }

    /// Where Screen Recording did grant titles, Core Graphics order leads and Accessibility only
    /// contributes windows it alone knows about.
    func testFrontToBackSeedPrefersCoreGraphicsTitlesWhenPresent() {
        let seed = WindowEnumerator.frontToBackWindows(
            windowInfo: [cgWindow(pid: 10, title: "Second"), cgWindow(pid: 10, title: "First")],
            bundleIDForPID: { _ in "test.app" },
            windowsForBundleID: { bundleID, _ in
                [
                    AppWindowTarget(bundleID: bundleID, title: "First", index: 0),
                    AppWindowTarget(bundleID: bundleID, title: "Only In Accessibility", index: 1),
                ]
            }
        )

        XCTAssertEqual(seed.map(\.title), ["Second", "First", "Only In Accessibility"])
    }

    func testWindowFilterRejectsChromiumFindBar() {
        let candidates = [
            "Find on page for\n    Diduny Calendar · 1",
            "Diduny Calendar · 1",
            "Find on Page Setup - Google Chrome",
        ].enumerated().map { index, title in
            WindowEnumerator.WindowCandidate(
                bundleID: "com.microsoft.edgemac",
                title: title,
                index: index,
                source: .ax,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isMinimized: false,
                isModal: false
            )
        }

        XCTAssertEqual(
            WindowEnumerator.filteredWindowCandidates(candidates).map(\.title),
            ["Diduny Calendar · 1", "Find on Page Setup - Google Chrome"]
        )
    }

    func testChromeForTestingRegistryMatchesItsRealBundleID() {
        // Info.plist of every Chrome for Testing build: CFBundleIdentifier = com.google.chrome.for.testing
        let definition = BrowserDefinition.registry["com.google.chrome.for.testing"]
        XCTAssertEqual(definition?.profileDataPath, "Google/Chrome for Testing")
        XCTAssertEqual(definition?.privateModeArgs, ["--incognito"])
    }

    func testBrowserWindowTileShowsProfileFromTitle() {
        var chrome = makeBrowser()
        chrome.displayName = "Chrome"
        chrome.appURL = URL(fileURLWithPath: "/Applications/Google Chrome.app")
        chrome.profiles = [
            BrowserProfile(directoryName: "Default", displayName: "Roma", email: nil),
            BrowserProfile(directoryName: "Profile 1", displayName: "Roman (lembergsolutions.com)", email: nil),
        ]
        func item(_ title: String) -> PickerItem {
            PickerItem(browser: chrome, windowTarget: AppWindowTarget(bundleID: chrome.id, title: title, index: 0))
        }

        let work = item("Dropbox - Files - Google Chrome – Roman (lembergsolutions.com)")
        XCTAssertEqual(work.windowProfile?.directoryName, "Profile 1")
        XCTAssertEqual(work.displayName, "Dropbox - Files")
        XCTAssertNil(work.profile)

        XCTAssertEqual(item("New tab - Google Chrome – Roma").windowProfile?.directoryName, "Default")

        let plain = item("Notes from Roma")
        XCTAssertNil(plain.windowProfile)
        XCTAssertEqual(plain.displayName, "Notes from Roma")
    }

    func testWindowFilterRejectsInvalidCoreGraphicsCandidates() {
        let invalidCandidates = [
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "Offscreen",
                index: 0,
                source: .coreGraphics,
                ownerPID: pid_t(123),
                layer: 0,
                alpha: 1,
                isOnscreen: false,
                sharingState: 1,
                bounds: CGSize(width: 640, height: 480)
            ),
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "Overlay",
                index: 1,
                source: .coreGraphics,
                ownerPID: pid_t(123),
                layer: 1,
                alpha: 1,
                isOnscreen: true,
                sharingState: 1,
                bounds: CGSize(width: 640, height: 480)
            ),
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "Transparent",
                index: 2,
                source: .coreGraphics,
                ownerPID: pid_t(123),
                layer: 0,
                alpha: 0,
                isOnscreen: true,
                sharingState: 1,
                bounds: CGSize(width: 640, height: 480)
            ),
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "Tiny",
                index: 3,
                source: .coreGraphics,
                ownerPID: pid_t(123),
                layer: 0,
                alpha: 1,
                isOnscreen: true,
                sharingState: 1,
                bounds: CGSize(width: 80, height: 80)
            ),
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "",
                index: 4,
                source: .coreGraphics,
                ownerPID: pid_t(123),
                layer: 0,
                alpha: 1,
                isOnscreen: true,
                sharingState: 1,
                bounds: CGSize(width: 640, height: 480)
            ),
        ]

        XCTAssertTrue(WindowEnumerator.filteredWindowCandidates(invalidCandidates).isEmpty)
    }

    func testWindowFilterAcceptsStandardAXWindowsAndDedupeTitles() {
        let candidates = [
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: " Project ",
                index: 4,
                source: .ax,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isMinimized: false,
                isModal: false
            ),
            WindowEnumerator.WindowCandidate(
                bundleID: "test.app",
                title: "project",
                index: 5,
                source: .ax,
                role: kAXWindowRole as String,
                subrole: kAXStandardWindowSubrole as String,
                isMinimized: false,
                isModal: false
            ),
        ]

        let targets = WindowEnumerator.windowTargets(from: candidates)

        XCTAssertEqual(targets.map(\.title), ["Project"])
        XCTAssertEqual(targets.map(\.index), [4])
    }

    func testWindowFilterAcceptsValidCoreGraphicsWindow() {
        let candidate = WindowEnumerator.WindowCandidate(
            bundleID: "test.app",
            title: "Visible Document",
            index: 0,
            source: .coreGraphics,
            ownerPID: pid_t(123),
            layer: 0,
            alpha: 1,
            isOnscreen: true,
            sharingState: 1,
            bounds: CGSize(width: 640, height: 480)
        )

        XCTAssertEqual(WindowEnumerator.windowTargets(from: [candidate]).map(\.title), ["Visible Document"])
    }

    func testWindowFilterAcceptsMenuWindowTitlesAndRejectsMenuCommands() {
        let candidates = [
            WindowEnumerator.WindowCandidate(bundleID: "com.microsoft.VSCode", title: "Minimize", index: 0, source: .menu),
            WindowEnumerator.WindowCandidate(bundleID: "com.microsoft.VSCode", title: "alli-e2e-test", index: 1, source: .menu),
            WindowEnumerator.WindowCandidate(bundleID: "com.microsoft.VSCode", title: "apex-design-system", index: 2, source: .menu),
        ]

        XCTAssertEqual(
            WindowEnumerator.windowTargets(from: candidates).map(\.title),
            ["alli-e2e-test", "apex-design-system"]
        )
    }

    func testWindowMenuExtractionMatchesRealVSCodeLayout() {
        // Exact "Window" menu layout captured from a live VS Code with three open windows
        // (separators are empty strings). Only the trailing window group should survive.
        let menuItemTitles = [
            "Minimize", "Minimise All", "Zoom", "Zoom All", "Fill", "Centre",
            "", "Move & Resize", "Full-Screen Tile",
            "", "Remove Window from Set",
            "", "Switch Window…",
            "", "Bring All to Front", "Arrange in Front",
            "", "AlliChatSelection.test.ts — alli-e2e-test", "apex-design-system", "settings.test.ts — ofa",
        ]

        let windowTitles = WindowEnumerator.windowListTitles(fromMenuItemTitles: menuItemTitles)
        XCTAssertEqual(
            windowTitles,
            ["AlliChatSelection.test.ts — alli-e2e-test", "apex-design-system", "settings.test.ts — ofa"]
        )

        // Full pipeline: menu candidates → filtered targets.
        let candidates = windowTitles.enumerated().map { index, title in
            WindowEnumerator.WindowCandidate(bundleID: "com.microsoft.VSCode", title: title, index: index, source: .menu)
        }
        XCTAssertEqual(WindowEnumerator.windowTargets(from: candidates).count, 3)
    }

    func testMergeWindowTargetsPrefersPrimaryOrderAndDedupesByTitle() {
        // VS Code repro: the Window menu lists all three windows; AX surfaces only the focused one.
        let menuTargets = [
            AppWindowTarget(bundleID: "com.microsoft.VSCode", title: "alli-e2e-test", index: 0),
            AppWindowTarget(bundleID: "com.microsoft.VSCode", title: "apex-design-system", index: 1),
            AppWindowTarget(bundleID: "com.microsoft.VSCode", title: "ofa", index: 2),
        ]
        let axTargets = [
            AppWindowTarget(bundleID: "com.microsoft.VSCode", title: "Apex-Design-System", index: 1),
        ]

        let merged = WindowEnumerator.mergeWindowTargets(menuTargets, axTargets)

        XCTAssertEqual(merged.map(\.title), ["alli-e2e-test", "apex-design-system", "ofa"])
    }

    func testShouldMergeWindowMenuTriggersWhenAXReturnsNothing() {
        // AX==0 means the app's windows are all off-Space/empty-titled: consult the Window menu (and
        // there's no AX window to accidentally duplicate against), regardless of bundle type.
        XCTAssertTrue(WindowEnumerator.shouldMergeWindowMenu(axWindowCount: 0, isWebContentApp: false))
    }

    func testShouldMergeWindowMenuTrustsAppsThatReportAtLeastOneAXWindow() {
        // A normal app reporting ≥1 window via AX is trusted verbatim — no menu read, so Chrome/Edge
        // can't gain a phantom tile from a menu entry whose title differs from the AX window's.
        XCTAssertFalse(WindowEnumerator.shouldMergeWindowMenu(axWindowCount: 1, isWebContentApp: false))
        XCTAssertFalse(WindowEnumerator.shouldMergeWindowMenu(axWindowCount: 5, isWebContentApp: false))
    }

    func testShouldMergeWindowMenuAlwaysMergesElectronEvenWithManyAXWindows() {
        // Electron/CEF bundles under-report off-Space windows even when ≥1 shows on the current Space,
        // so always cross-check their Window menu.
        XCTAssertTrue(WindowEnumerator.shouldMergeWindowMenu(axWindowCount: 3, isWebContentApp: true))
    }

    func testShouldMergeWindowMenuSkipsBundleInspectionWhenAXReturnsNothing() {
        // The autoclosure must NOT be evaluated on the AX==0 fast path — it short-circuits to true
        // before the filesystem bundle probe.
        var probed = false
        let result = WindowEnumerator.shouldMergeWindowMenu(
            axWindowCount: 0,
            isWebContentApp: { probed = true; return false }()
        )
        XCTAssertTrue(result)
        XCTAssertFalse(probed, "bundle inspection should be skipped on the AX==0 fast path")
    }

    func testShouldMergeWindowMenuProbesBundleWhenAXReportsWindows() {
        // With ≥1 AX window the symptom path is false, so the bundle type decides — the probe runs.
        var probed = false
        let result = WindowEnumerator.shouldMergeWindowMenu(
            axWindowCount: 2,
            isWebContentApp: { probed = true; return true }()
        )
        XCTAssertTrue(result)
        XCTAssertTrue(probed, "bundle inspection must run when AX already reports windows")
    }

    func testBundleContainsWebContentFrameworkDetectsElectronAndChromium() throws {
        let electron = try makeAppBundle(named: "Electronic", frameworks: ["Electron Framework.framework"])
        let cef = try makeAppBundle(named: "Embedded", frameworks: ["Chromium Embedded Framework.framework"])
        let native = try makeAppBundle(named: "Cocoa", frameworks: ["Sparkle.framework"])

        XCTAssertTrue(WindowEnumerator.bundleContainsWebContentFramework(in: electron))
        XCTAssertTrue(WindowEnumerator.bundleContainsWebContentFramework(in: cef))
        XCTAssertFalse(WindowEnumerator.bundleContainsWebContentFramework(in: native))
    }

    func testPickerBrowserProfileDisplayNameIncludesBrowserAndProfile() {
        let profile = BrowserProfile(directoryName: "Default", displayName: "Work", email: nil)
        let item = PickerItem(browser: makeBrowser(profiles: [profile]), profile: profile)

        XCTAssertEqual(item.displayName, "Chrome - Work")
    }

    @MainActor
    func testManualPickerShowsRunningBrowserAsAppTileInsteadOfProfileAction() {
        let profile = BrowserProfile(directoryName: "Default", displayName: "Work", email: nil)
        var browser = makeBrowser(profiles: [profile], profileType: .chromium)
        browser.isVisible = false

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [browser],
            allBrowsers: [browser],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [browser.id],
            windowsByAppID: [:],
            regularBundleIDs: [browser.id]
        )

        XCTAssertEqual(items.map(\.id), [browser.id])
        XCTAssertNil(items[0].profile)
    }

    func testWebFilesPutBrowsersBeforeAppsInPickerOrder() throws {
        let htmlURL = try makeTempFile(named: "index.html")
        let yamlURL = try makeTempFile(named: "config.yaml")
        let app = makeApp(id: "test.editor.html", customFormats: ["html"])
        let browser = makeBrowser()

        XCTAssertTrue(PickerItem.shouldShowBrowsersFirst(for: htmlURL))
        XCTAssertFalse(PickerItem.shouldShowBrowsersFirst(for: yamlURL))

        let items = PickerItem.buildItems(
            browsers: [browser],
            apps: [app],
            browsersFirst: PickerItem.shouldShowBrowsersFirst(for: htmlURL)
        )

        XCTAssertEqual(items.map(\.id), ["com.google.Chrome", "app:test.editor.html"])
    }

    @MainActor
    func testPickerItemsRankMatchingAppsByRecentUseThenFrequency() throws {
        let url = try XCTUnwrap(URL(string: "https://app.slack.com/client"))
        let rarelyUsed = makeApp(
            id: "test.app.rare",
            displayName: "Recent",
            hostPatterns: ["slack.com", "app.slack.com"],
            sortOrder: 0
        )
        let frequentlyUsed = makeApp(
            id: "test.app.frequent",
            displayName: "Frequent",
            hostPatterns: ["slack.com", "app.slack.com"],
            sortOrder: 1
        )

        let items = PickerItem.items(
            for: url,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [rarelyUsed, frequentlyUsed],
            appUsage: [
                frequentlyUsed.id: AppUsage(count: 10, lastUsed: Date(timeIntervalSince1970: 1000)),
                rarelyUsed.id: AppUsage(count: 1, lastUsed: Date(timeIntervalSince1970: 2000)),
            ]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.app.rare", "app:test.app.frequent"])
    }

    @MainActor
    func testManualPickerIncludesRunningAppsWithoutPendingURL() throws {
        let bundleID = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let runningApp = makeApp(id: bundleID, displayName: "AppCat Tests")
        let stoppedApp = makeApp(id: "test.not.running", displayName: "Not Running")

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [stoppedApp, runningApp],
            appUsage: [:],
            runningBundleIDs: [bundleID],
            windowsByAppID: [:]
        )

        XCTAssertEqual(items.map(\.id), ["app:\(bundleID)"])
    }

    @MainActor
    func testManualPickerListsExtraProcessOfSameAppSeparately() {
        let chrome = makeBrowser()
        let agentPID: pid_t = 4242
        let agentKey = WindowEnumerator.extraInstanceKey(bundleID: chrome.id, pid: agentPID)

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [chrome],
            allBrowsers: [chrome],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [chrome.id],
            windowsByAppID: [
                chrome.id: [AppWindowTarget(bundleID: chrome.id, title: "Inbox", index: 0)],
                agentKey: [AppWindowTarget(bundleID: chrome.id, title: "localhost:3000", index: 0, pid: agentPID)],
            ]
        )

        let agentTile = items.first { $0.windowTarget?.pid == agentPID }
        XCTAssertEqual(Set(items.map(\.displayName)), ["localhost:3000", "Chrome"])
        XCTAssertEqual(agentTile?.windowTarget?.instanceTrackingID, "com.google.Chrome#instance")
        XCTAssertNotEqual(agentTile?.secondaryDisplayName, "Chrome")
    }

    @MainActor
    func testManualPickerIncludesOnlyRunningBrowsersWithoutPendingURL() {
        let runningBrowser = makeBrowser()
        let stoppedBrowser = InstalledBrowser(
            id: "test.browser.stopped",
            displayName: "Stopped",
            appURL: URL(fileURLWithPath: "/Applications/Stopped.app"),
            isVisible: true,
            sortOrder: 1,
            supportsPrivateMode: false
        )

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [stoppedBrowser, runningBrowser],
            allBrowsers: [stoppedBrowser, runningBrowser],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [runningBrowser.id],
            windowsByAppID: [:]
        )

        XCTAssertEqual(items.map { $0.id }, [runningBrowser.id])
    }

    @MainActor
    func testManualPickerKeepsSingleRunningAppWindowAsAppTile() {
        let app = makeApp(id: "test.cursor", displayName: "Cursor")
        let windows = [
            AppWindowTarget(bundleID: app.id, title: "AppCat", index: 0),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [app],
            appUsage: [:],
            runningBundleIDs: [app.id],
            windowsByAppID: [app.id: windows]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.cursor"])
        XCTAssertEqual(items.map(\.displayName), ["Cursor"])
        XCTAssertTrue(items.allSatisfy { $0.windowTarget == nil })
    }

    @MainActor
    func testManualPickerKeepsSingleRunningBrowserWindowAsBrowserTile() {
        let browser = makeBrowser()
        let windows = [
            AppWindowTarget(bundleID: browser.id, title: "Chrome", index: 0),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [browser],
            allBrowsers: [browser],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [browser.id],
            windowsByAppID: [browser.id: windows]
        )

        XCTAssertEqual(items.map(\.id), [browser.id])
        XCTAssertEqual(items.map(\.displayName), [browser.displayName])
        XCTAssertTrue(items.allSatisfy { $0.windowTarget == nil })
    }

    @MainActor
    func testManualPickerExpandsRunningBrowserWindowsWithoutPendingURL() {
        let browser = makeBrowser()
        let windows = [
            AppWindowTarget(bundleID: browser.id, title: "Client Portal", index: 0),
            AppWindowTarget(bundleID: browser.id, title: "AppCat", index: 1),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [browser],
            allBrowsers: [browser],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [browser.id],
            windowsByAppID: [browser.id: windows]
        )

        XCTAssertEqual(items.map(\.id), [
            "window:\(browser.id):0:Client Portal",
            "window:\(browser.id):1:AppCat",
        ])
        XCTAssertEqual(items.map(\.displayName), ["Client Portal", "AppCat"])
        XCTAssertEqual(items.compactMap(\.secondaryDisplayName), [browser.displayName, browser.displayName])
    }

    @MainActor
    func testManualPickerExpandsRunningAppWindowsWithoutPendingURL() {
        let app = makeApp(id: "test.cursor", displayName: "Cursor")
        let windows = [
            AppWindowTarget(bundleID: app.id, title: "AppCat", index: 0),
            AppWindowTarget(bundleID: app.id, title: "mac apps", index: 1),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [app],
            appUsage: [:],
            runningBundleIDs: [app.id],
            windowsByAppID: [app.id: windows]
        )

        XCTAssertEqual(items.map(\.id), [
            "window:test.cursor:0:AppCat",
            "window:test.cursor:1:mac apps",
        ])
        XCTAssertEqual(items.map(\.displayName), ["AppCat", "mac apps"])
        XCTAssertEqual(items.compactMap(\.secondaryDisplayName), ["Cursor", "Cursor"])
    }

    @MainActor
    func testManualPickerHidesBackgroundAppsByDefault() {
        let regularApp = makeApp(id: "test.regular", displayName: "Regular")
        let menuBarApp = makeApp(id: "test.menubar", displayName: "Brightness")

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [regularApp, menuBarApp],
            appUsage: [:],
            runningBundleIDs: [regularApp.id, menuBarApp.id],
            windowsByAppID: [:],
            regularBundleIDs: [regularApp.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.regular"])
    }

    @MainActor
    func testManualPickerShowsBackgroundAppsWhenEnabled() {
        let regularApp = makeApp(id: "test.regular", displayName: "Regular")
        let menuBarApp = makeApp(id: "test.menubar", displayName: "Brightness")

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [regularApp, menuBarApp],
            appUsage: [:],
            runningBundleIDs: [regularApp.id, menuBarApp.id],
            windowsByAppID: [:],
            regularBundleIDs: [regularApp.id],
            showBackgroundApps: true
        )

        XCTAssertEqual(Set(items.map(\.id)), ["app:test.regular", "app:test.menubar"])
    }

    @MainActor
    func testPickerHiddenAppsAreExcludedFromURLPicker() throws {
        let hiddenApp = makeApp(id: "test.hidden", displayName: "Hidden", hostPatterns: ["example.com"])
        let shownApp = makeApp(id: "test.shown", displayName: "Shown", hostPatterns: ["example.com"])
        let url = try XCTUnwrap(URL(string: "https://example.com/path"))

        let items = PickerItem.items(
            for: url,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [hiddenApp, shownApp],
            appUsage: [:],
            hiddenAppIDs: [hiddenApp.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.shown"])
    }

    @MainActor
    func testPickerHiddenAppsAreExcludedFromManualSwitcher() {
        let hiddenApp = makeApp(id: "test.hidden", displayName: "Hidden")
        let shownApp = makeApp(id: "test.shown", displayName: "Shown")

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [hiddenApp, shownApp],
            appUsage: [:],
            runningBundleIDs: [hiddenApp.id, shownApp.id],
            windowsByAppID: [:],
            regularBundleIDs: [hiddenApp.id, shownApp.id],
            hiddenAppIDs: [hiddenApp.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.shown"])
    }

    @MainActor
    func testManualPickerIntermixesWindowlessAppsByFrequencyAndTagsThem() {
        let windowedApp = makeApp(id: "test.win", displayName: "Windowed")
        let idleApp = makeApp(id: "test.idle", displayName: "Idle")
        let windows = [AppWindowTarget(bundleID: windowedApp.id, title: "Project", index: 0)]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [idleApp, windowedApp],
            appUsage: [:],
            runningBundleIDs: [windowedApp.id, idleApp.id],
            windowsByAppID: [windowedApp.id: windows],
            manualPickerTargetCounts: [idleApp.id: 10, windowedApp.id: 1],
            regularBundleIDs: [windowedApp.id, idleApp.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.idle", "app:test.win"])
        XCTAssertFalse(items[0].hasOpenWindows)
        XCTAssertTrue(items[0].isBackgroundRunning)
        XCTAssertTrue(items[1].hasOpenWindows)
        XCTAssertFalse(items[1].isBackgroundRunning)
    }

    @MainActor
    func testManualPickerHidesWindowlessAppsWhenDisabled() {
        let windowedApp = makeApp(id: "test.win", displayName: "Windowed")
        let idleApp = makeApp(id: "test.idle", displayName: "Idle")
        let windows = [AppWindowTarget(bundleID: windowedApp.id, title: "Project", index: 0)]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [idleApp, windowedApp],
            appUsage: [:],
            runningBundleIDs: [windowedApp.id, idleApp.id],
            windowsByAppID: [windowedApp.id: windows],
            regularBundleIDs: [windowedApp.id, idleApp.id],
            showWindowlessApps: false
        )

        XCTAssertEqual(items.map(\.id), ["app:test.win"])
    }

    @MainActor
    func testManualPickerSortsByRecentPickerFrequencyThenNameWhenNoRecencyIsKnown() {
        let a = makeApp(id: "test.a", displayName: "A")
        let b = makeApp(id: "test.b", displayName: "B")
        let c = makeApp(id: "test.c", displayName: "C")
        func window(_ id: String) -> [AppWindowTarget] {
            [AppWindowTarget(bundleID: id, title: "w", index: 0)]
        }

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [a, b, c],
            appUsage: [:],
            runningBundleIDs: [a.id, b.id, c.id],
            windowsByAppID: [a.id: window(a.id), b.id: window(b.id), c.id: window(c.id)],
            manualPickerTargetCounts: [a.id: 5, b.id: 10, c.id: 10],
            regularBundleIDs: [a.id, b.id, c.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.b", "app:test.c", "app:test.a"])
    }

    @MainActor
    func testManualPickerKeepsWindowsOfRankedAppTogetherWhenNoRecencyIsKnown() {
        let editor = makeApp(id: "test.editor", displayName: "Editor")
        let browser = makeApp(id: "test.browser", displayName: "Browser")
        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [browser, editor],
            appUsage: [:],
            runningBundleIDs: [browser.id, editor.id],
            windowsByAppID: [
                editor.id: [
                    AppWindowTarget(bundleID: editor.id, title: "Editor One", index: 0),
                    AppWindowTarget(bundleID: editor.id, title: "Editor Two", index: 1),
                ],
                browser.id: [AppWindowTarget(bundleID: browser.id, title: "Browser", index: 0)],
            ],
            manualPickerTargetCounts: [editor.id: 5, browser.id: 2],
            regularBundleIDs: [browser.id, editor.id]
        )

        XCTAssertEqual(items.map(\.displayName), ["Editor One", "Editor Two", "Browser"])
    }

    // MARK: - Switcher most-recently-used ordering

    @MainActor
    private func makeSwitcherItems(
        apps: [InstalledApp],
        windowsByAppID: [String: [AppWindowTarget]],
        manualPickerTargetCounts: [String: Int] = [:],
        windowActivationRanks: [String: Int] = [:]
    ) -> [PickerItem] {
        PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: apps,
            appUsage: [:],
            runningBundleIDs: Set(apps.map(\.id)),
            windowsByAppID: windowsByAppID,
            manualPickerTargetCounts: manualPickerTargetCounts,
            windowActivationRanks: windowActivationRanks,
            regularBundleIDs: Set(apps.map(\.id))
        )
    }

    /// The point of window-level recency: two windows of one app land wherever their own recency
    /// puts them, so the tile after the one you are in is the exact window you were in before.
    @MainActor
    func testManualPickerOrdersWindowsByRecencyAcrossApps() {
        let editor = makeApp(id: "test.editor", displayName: "Editor")
        let chat = makeApp(id: "test.chat", displayName: "Chat")

        let items = makeSwitcherItems(
            apps: [editor, chat],
            windowsByAppID: [
                editor.id: [
                    AppWindowTarget(bundleID: editor.id, title: "Editor One", index: 0),
                    AppWindowTarget(bundleID: editor.id, title: "Editor Two", index: 1),
                ],
                chat.id: [
                    AppWindowTarget(bundleID: chat.id, title: "Chat One", index: 0),
                    AppWindowTarget(bundleID: chat.id, title: "Chat Two", index: 1),
                ],
            ],
            windowActivationRanks: [
                WindowActivationKey.window(bundleID: editor.id, title: "Editor One"): 40,
                WindowActivationKey.window(bundleID: chat.id, title: "Chat One"): 30,
                WindowActivationKey.window(bundleID: editor.id, title: "Editor Two"): 20,
                WindowActivationKey.window(bundleID: chat.id, title: "Chat Two"): 10,
            ]
        )

        XCTAssertEqual(
            items.map(\.displayName),
            ["Editor One", "Chat One", "Editor Two", "Chat Two"],
            "Windows must interleave by recency rather than staying grouped by app"
        )
    }

    @MainActor
    func testManualPickerFallsBackToFrequencyForTargetsWithoutRecency() {
        let recent = makeApp(id: "test.recent", displayName: "Zeta")
        let frequent = makeApp(id: "test.frequent", displayName: "Alpha")
        let rare = makeApp(id: "test.rare", displayName: "Beta")

        let items = makeSwitcherItems(
            apps: [recent, frequent, rare],
            windowsByAppID: [
                recent.id: [AppWindowTarget(bundleID: recent.id, title: "w", index: 0)],
                frequent.id: [AppWindowTarget(bundleID: frequent.id, title: "w", index: 0)],
                rare.id: [AppWindowTarget(bundleID: rare.id, title: "w", index: 0)],
            ],
            manualPickerTargetCounts: [frequent.id: 20, rare.id: 1],
            windowActivationRanks: [WindowActivationKey.app(recent.id): 5]
        )

        XCTAssertEqual(
            items.map(\.id),
            ["app:test.recent", "app:test.frequent", "app:test.rare"],
            "Any recency outranks all frequency; frequency then orders the unranked remainder"
        )
    }

    /// A window whose title was actually resolved must beat siblings that only inherit the app's
    /// tick — otherwise ⌥Tab would land on an arbitrary window of the right app.
    @MainActor
    func testManualPickerPrefersExactWindowOverAppLevelRecency() {
        let editor = makeApp(id: "test.editor", displayName: "Editor")

        let items = makeSwitcherItems(
            apps: [editor],
            windowsByAppID: [
                editor.id: [
                    AppWindowTarget(bundleID: editor.id, title: "First", index: 0),
                    AppWindowTarget(bundleID: editor.id, title: "Second", index: 1),
                ],
            ],
            windowActivationRanks: [
                WindowActivationKey.app(editor.id): 7,
                WindowActivationKey.window(bundleID: editor.id, title: "Second"): 7,
            ]
        )

        XCTAssertEqual(items.map(\.displayName), ["Second", "First"])
    }

    @MainActor
    func testManualPickerWindowRanksDoNotCreateOrRestoreItems() {
        let running = makeApp(id: "test.running", displayName: "Running")

        let items = makeSwitcherItems(
            apps: [running],
            windowsByAppID: [running.id: [AppWindowTarget(bundleID: running.id, title: "w", index: 0)]],
            windowActivationRanks: [
                WindowActivationKey.app("test.quit"): 99,
                WindowActivationKey.window(bundleID: "test.quit", title: "Gone"): 98,
            ]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.running"])
    }

    /// The refactor to per-tile ranking must be inert until recency exists — this is what lets the
    /// pre-recency ordering tests above keep passing unchanged.
    @MainActor
    func testManualPickerOrderingIsUnchangedWhenNoRecencyIsKnown() {
        let editor = makeApp(id: "test.editor", displayName: "Editor")
        let browser = makeApp(id: "test.browser", displayName: "Browser")
        let windows: [String: [AppWindowTarget]] = [
            editor.id: [
                AppWindowTarget(bundleID: editor.id, title: "Editor One", index: 0),
                AppWindowTarget(bundleID: editor.id, title: "Editor Two", index: 1),
            ],
            browser.id: [AppWindowTarget(bundleID: browser.id, title: "Browser", index: 0)],
        ]
        let counts = [editor.id: 5, browser.id: 2]

        let withEmptyRanks = makeSwitcherItems(
            apps: [browser, editor],
            windowsByAppID: windows,
            manualPickerTargetCounts: counts,
            windowActivationRanks: [:]
        )

        XCTAssertEqual(withEmptyRanks.map(\.displayName), ["Editor One", "Editor Two", "Browser"])
    }

    @MainActor
    func testHistoricalTargetsDoNotCreateOrRestorePickerItems() {
        let shown = makeApp(id: "test.shown", displayName: "Shown")
        let hidden = makeApp(id: "test.hidden", displayName: "Hidden")
        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [shown, hidden],
            appUsage: [:],
            runningBundleIDs: [shown.id, hidden.id],
            windowsByAppID: [:],
            manualPickerTargetCounts: ["test.stopped": 100, hidden.id: 90, shown.id: 1],
            regularBundleIDs: [shown.id, hidden.id],
            hiddenAppIDs: [hidden.id]
        )

        XCTAssertEqual(items.map(\.id), ["app:test.shown"])
    }

    @MainActor
    func testManualPickerCollapsesIdenticallyTitledWindowsOfSameApp() {
        // Defense-in-depth: even if two windows of one app carry the same title, the switcher renders
        // one tile (they'd be indistinguishable in the row anyway).
        let app = makeApp(id: "test.cursor", displayName: "Cursor")
        let windows = [
            AppWindowTarget(bundleID: app.id, title: "Project", index: 0),
            AppWindowTarget(bundleID: app.id, title: "Project", index: 1),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [app],
            appUsage: [:],
            runningBundleIDs: [app.id],
            windowsByAppID: [app.id: windows],
            regularBundleIDs: [app.id]
        )

        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.displayName, "Project")
    }

    @MainActor
    func testManualPickerKeepsDistinctlyTitledWindowsOfSameApp() {
        // The net must not over-collapse: different titles stay as separate per-window tiles.
        let app = makeApp(id: "test.cursor", displayName: "Cursor")
        let windows = [
            AppWindowTarget(bundleID: app.id, title: "Project A", index: 0),
            AppWindowTarget(bundleID: app.id, title: "Project B", index: 1),
        ]

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [],
            apps: [app],
            appUsage: [:],
            runningBundleIDs: [app.id],
            windowsByAppID: [app.id: windows],
            regularBundleIDs: [app.id]
        )

        XCTAssertEqual(items.map(\.displayName), ["Project A", "Project B"])
    }

    @MainActor
    func testManualPickerSurfacesRunningHiddenBrowserAsAppTile() {
        // Apps like cmux register an http handler, get classified as a browser, and are hidden from
        // the routing picker (isVisible == false). They should still appear in the app switcher.
        let app = makeApp(id: "test.editor", displayName: "Editor")
        let hiddenBrowserApp = InstalledBrowser(
            id: "com.cmuxterm.app",
            displayName: "cmux",
            appURL: URL(fileURLWithPath: "/Applications/cmux.app"),
            isVisible: false,
            sortOrder: 5,
            supportsPrivateMode: false
        )

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [hiddenBrowserApp],
            apps: [app],
            appUsage: [:],
            runningBundleIDs: [app.id, hiddenBrowserApp.id],
            windowsByAppID: [app.id: [AppWindowTarget(bundleID: app.id, title: "w", index: 0)]],
            regularBundleIDs: [app.id, hiddenBrowserApp.id]
        )

        XCTAssertTrue(items.map(\.id).contains("com.cmuxterm.app"))
        XCTAssertEqual(items.first { $0.id == "com.cmuxterm.app" }?.displayName, "cmux")
    }

    @MainActor
    func testPickerHiddenAppsExcludeBrowserFallbackTiles() {
        let hiddenBrowserApp = InstalledBrowser(
            id: "com.cmuxterm.app",
            displayName: "cmux",
            appURL: URL(fileURLWithPath: "/Applications/cmux.app"),
            isVisible: false,
            sortOrder: 5,
            supportsPrivateMode: false
        )

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [hiddenBrowserApp],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [hiddenBrowserApp.id],
            windowsByAppID: [:],
            regularBundleIDs: [hiddenBrowserApp.id],
            hiddenAppIDs: [hiddenBrowserApp.id]
        )

        XCTAssertFalse(items.map(\.id).contains("com.cmuxterm.app"))
    }

    @MainActor
    func testManualPickerExcludesIgnoredHiddenBrowser() {
        let ignoredBrowserApp = InstalledBrowser(
            id: "com.cmuxterm.app",
            displayName: "cmux",
            appURL: URL(fileURLWithPath: "/Applications/cmux.app"),
            isVisible: false,
            isIgnored: true,
            sortOrder: 5,
            supportsPrivateMode: false
        )

        let items = PickerItem.items(
            for: nil,
            pickerBrowsers: [],
            allBrowsers: [ignoredBrowserApp],
            apps: [],
            appUsage: [:],
            runningBundleIDs: [ignoredBrowserApp.id],
            windowsByAppID: [:],
            regularBundleIDs: [ignoredBrowserApp.id]
        )

        XCTAssertFalse(items.map(\.id).contains("com.cmuxterm.app"))
    }

    @MainActor
    func testSingleDetectedBrowserProfileIsShownAsProfileSupport() {
        let browser = makeBrowser(profiles: [
            BrowserProfile(directoryName: "Default", displayName: "Personal", email: nil),
        ])

        XCTAssertTrue(browser.hasProfiles)
    }

    @MainActor
    func testProfileDetectorParsesChromiumLocalState() throws {
        let appSupport = try makeTempDirectory()
        let chromeDir = appSupport.appendingPathComponent("Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: chromeDir, withIntermediateDirectories: true)
        let localState = """
        {
          "profile": {
            "info_cache": {
              "Profile 1": {
                "name": "Work",
                "user_name": "work@example.com",
                "gaia_picture_file_name": "Google Profile Picture.png"
              },
              "Default": {
                "name": "Personal",
                "user_name": ""
              },
              "System Profile": {
                "name": "System",
                "is_omitted_from_profile_list": true
              }
            }
          }
        }
        """
        let avatarDirectory = chromeDir.appendingPathComponent("Profile 1", isDirectory: true)
        try FileManager.default.createDirectory(at: avatarDirectory, withIntermediateDirectories: true)
        let avatarPath = avatarDirectory.appendingPathComponent("Google Profile Picture.png")
        try Data("fake-png".utf8).write(to: avatarPath)
        try Data(localState.utf8).write(to: chromeDir.appendingPathComponent("Local State"))

        let detector = ProfileDetector(applicationSupportDirectory: appSupport)
        let profiles = detector.detectProfiles(for: makeBrowser(
            profileDataPath: "Google/Chrome",
            profileType: .chromium
        )).profiles

        XCTAssertEqual(profiles.map(\.directoryName), ["Default", "Profile 1"])
        XCTAssertEqual(profiles.map(\.displayName), ["Personal", "Work"])
        XCTAssertNil(profiles[0].email)
        XCTAssertEqual(profiles[1].email, "work@example.com")
        XCTAssertNil(profiles[0].avatarPath)
        XCTAssertEqual(profiles[1].avatarPath, avatarPath.path)
    }

    @MainActor
    func testProfileDetectorReportsDeniedAccessInsteadOfNoProfiles() throws {
        let appSupport = try makeTempDirectory()
        let chromeDir = appSupport.appendingPathComponent("Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: chromeDir, withIntermediateDirectories: true)
        let localState = chromeDir.appendingPathComponent("Local State")
        try Data("{}".utf8).write(to: localState)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: localState.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: localState.path) }

        let detector = ProfileDetector(applicationSupportDirectory: appSupport)
        let chrome = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        let missing = makeBrowser(profileDataPath: "Google/Chrome Canary", profileType: .chromium)

        XCTAssertEqual(detector.detectProfiles(for: chrome), ProfileDetection(failure: .filePermissions))
        XCTAssertEqual(detector.detectProfiles(for: missing), ProfileDetection())
    }

    func testProfileReadFailureTellsPrivacyFromFilePermissions() {
        func cocoa(_ code: Int32) -> NSError {
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError, userInfo: [
                NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code)),
            ])
        }
        XCTAssertEqual(ProfileDetector.readFailure(for: cocoa(EPERM)), .privacyBlocked)
        XCTAssertEqual(ProfileDetector.readFailure(for: cocoa(EACCES)), .filePermissions)
        XCTAssertNil(ProfileDetector.readFailure(for: cocoa(ENOENT)))
    }

    @MainActor
    func testUnparseableLocalStateIsAFailureNotAnEmptyList() throws {
        let appSupport = try makeTempDirectory()
        let chromeDir = appSupport.appendingPathComponent("Google/Chrome", isDirectory: true)
        try FileManager.default.createDirectory(at: chromeDir, withIntermediateDirectories: true)
        try Data("{\"profile\": {\"info_ca".utf8).write(to: chromeDir.appendingPathComponent("Local State"))

        let detector = ProfileDetector(applicationSupportDirectory: appSupport)
        let chrome = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)

        XCTAssertEqual(detector.detectProfiles(for: chrome), ProfileDetection(failure: .unreadable))
    }

    /// An upgrade from a build that saved no profile snapshot, first run while access is blocked:
    /// the saved hotkeys and visibility must survive being written back.
    @MainActor
    func testBlockedAccessWithoutSnapshotKeepsLegacyProfileSettings() throws {
        let legacy = try JSONDecoder().decode(BrowserConfig.self, from: Data("""
        {"id": "test.browser", "displayName": "Test", "isVisible": true, "sortOrder": 0,
         "profileHotkeys": {"Profile 1": "w"}, "profileHotkeyKeyCodes": {"Profile 1": 13},
         "profileVisibility": {"Default": true, "Profile 1": false}}
        """.utf8))

        var denied = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        BrowserManager.applyProfiles(ProfileDetection(failure: .privacyBlocked), savedConfig: legacy, to: &denied)
        let written = BrowserConfig(from: denied)

        XCTAssertTrue(denied.profiles.isEmpty)
        XCTAssertEqual(written.profileHotkeys, ["Profile 1": "w"])
        XCTAssertEqual(written.profileHotkeyKeyCodes, ["Profile 1": 13])
        XCTAssertEqual(written.profileVisibility, ["Default": true, "Profile 1": false])

        var granted = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        BrowserManager.applyProfiles(
            ProfileDetection(profiles: [BrowserProfile(directoryName: "Profile 1", displayName: "Work", email: nil)]),
            savedConfig: written,
            to: &granted
        )
        XCTAssertEqual(granted.profiles.first?.hotkey, "w")
        XCTAssertEqual(granted.profiles.first?.isVisible, false)
        XCTAssertNil(granted.pendingProfileSettings)
    }

    @MainActor
    func testBlockedAccessWithUnreadableConfigKeepsProfilesOnScreen() {
        var current = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        current.profiles = [BrowserProfile(directoryName: "Default", displayName: "Roma", email: nil, hotkey: "r")]

        var refreshed = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        BrowserManager.applyProfiles(
            ProfileDetection(failure: .privacyBlocked),
            savedConfig: nil,
            current: current,
            to: &refreshed
        )

        XCTAssertEqual(refreshed.profiles, current.profiles)
    }

    /// A refresh that finds nothing new must still write the config when the file on disk is
    /// behind, e.g. after an earlier write failed.
    @MainActor
    func testRefreshRewritesAStaleConfigEvenWhenStateIsUnchanged() throws {
        let fileURL = try makeTempDirectory().appendingPathComponent("browsers.json")
        let manager = BrowserManager(configStorage: BrowserConfigStorage(fileURL: fileURL))
        let state = AppState()
        manager.refreshBrowsers(into: state)
        XCTAssertFalse(state.browsers.isEmpty)

        try Data("[]".utf8).write(to: fileURL)
        manager.refreshBrowsers(into: state)

        guard case let .loaded(configs) = BrowserConfigStorage(fileURL: fileURL).load() else {
            return XCTFail("config should load")
        }
        XCTAssertEqual(Set(configs.map(\.id)), Set(state.browsers.map(\.id)))
    }

    @MainActor
    func testDeniedProfileAccessKeepsSavedProfilesAndTheirSettings() throws {
        var browser = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        browser.profiles = [
            BrowserProfile(directoryName: "Default", displayName: "Personal", email: nil),
            BrowserProfile(
                directoryName: "Profile 1", displayName: "Work", email: nil,
                hotkey: "w", hotkeyKeyCode: 13, isVisible: false
            ),
        ]
        let saved = try JSONDecoder().decode(
            BrowserConfig.self,
            from: JSONEncoder().encode(BrowserConfig(from: browser))
        )

        var denied = makeBrowser(profileDataPath: "Google/Chrome", profileType: .chromium)
        BrowserManager.applyProfiles(ProfileDetection(failure: .privacyBlocked), savedConfig: saved, to: &denied)

        XCTAssertEqual(denied.profilesReadFailure, .privacyBlocked)
        XCTAssertEqual(denied.profiles.map(\.directoryName), ["Default", "Profile 1"])
        XCTAssertEqual(denied.profiles[1].hotkey, "w")
        XCTAssertFalse(denied.profiles[1].isVisible)
        // Saving in the denied state must not wipe the profile settings.
        XCTAssertEqual(BrowserConfig(from: denied).profileVisibility, ["Default": true, "Profile 1": false])
        XCTAssertEqual(BrowserConfig(from: denied).profileHotkeys, ["Profile 1": "w"])
    }

    @MainActor
    func testProfileDetectorParsesFirefoxProfilesIni() throws {
        let appSupport = try makeTempDirectory()
        let zenDir = appSupport.appendingPathComponent("zen", isDirectory: true)
        try FileManager.default.createDirectory(at: zenDir, withIntermediateDirectories: true)
        let profilesIni = """
        [Install308046B0AF4A39CB]
        Default=Profiles/ignored.default

        [Profile1]
        Name=Work
        IsRelative=1
        Path=Profiles/gwcmmal6.Default Profile

        [General]
        StartWithLastProfile=1
        Version=2

        [Profile0]
        Name=Personal
        IsRelative=1
        Path=Profiles/zmom57wf.Default (release)
        """
        try Data(profilesIni.utf8).write(to: zenDir.appendingPathComponent("profiles.ini"))

        let detector = ProfileDetector(applicationSupportDirectory: appSupport)
        let profiles = detector.detectProfiles(for: makeBrowser(
            profileDataPath: "zen",
            profileType: .firefox
        )).profiles

        XCTAssertEqual(profiles.map(\.directoryName), ["zmom57wf.Default (release)", "gwcmmal6.Default Profile"])
        XCTAssertEqual(profiles.map(\.displayName), ["Personal", "Work"])
    }

    @MainActor
    func testBackgroundPollCannotStrandPickerSnapshotCompletion() async {
        let firstEnumerationStarted = expectation(description: "picker enumeration started")
        let pickerCompletion = expectation(description: "picker completion delivered")
        let releaseFirstEnumeration = DispatchSemaphore(value: 0)
        let enumerationCount = LockedCounter()

        let state = AppState()
        let monitor = AppActivityMonitor(
            appState: state,
            windowPollInterval: 1_000_000,
            enumerateWindows: {
                let current = enumerationCount.increment()
                if current == 1 {
                    firstEnumerationStarted.fulfill()
                    releaseFirstEnumeration.wait()
                }
                return [:]
            }
        )
        monitor.start()
        monitor.refreshWindowsForPickerPresentation {
            pickerCompletion.fulfill()
        }

        await fulfillment(of: [firstEnumerationStarted], timeout: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(enumerationCount.value, 1)
        releaseFirstEnumeration.signal()
        await fulfillment(of: [pickerCompletion], timeout: 1)
        monitor.stop()

        XCTAssertNotNil(state.appWindowActivityUpdatedAt)
    }

    @MainActor
    func testStopPreventsInFlightSnapshotPublication() async {
        let enumerationStarted = expectation(description: "enumeration started")
        let releaseEnumeration = DispatchSemaphore(value: 0)
        let state = AppState()
        let monitor = AppActivityMonitor(
            appState: state,
            enumerateWindows: {
                enumerationStarted.fulfill()
                releaseEnumeration.wait()
                return [:]
            }
        )

        monitor.refreshWindowsForPickerPresentation {}
        await fulfillment(of: [enumerationStarted], timeout: 1)
        monitor.stop()
        releaseEnumeration.signal()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertNil(state.appWindowActivityUpdatedAt)
    }

    @MainActor
    func testRestartRejectsSnapshotFromPreviousMonitorLifecycle() async {
        let firstEnumerationStarted = expectation(description: "first enumeration started")
        let firstEnumerationReturned = expectation(description: "first enumeration returned")
        let secondEnumerationCompleted = expectation(description: "second enumeration completed")
        let releaseFirstEnumeration = DispatchSemaphore(value: 0)
        let enumerationCount = LockedCounter()
        let oldWindows = [
            "test.old": [AppWindowTarget(bundleID: "test.old", title: "Old", index: 0)],
        ]
        let newWindows = [
            "test.new": [AppWindowTarget(bundleID: "test.new", title: "New", index: 0)],
        ]
        let state = AppState()
        let monitor = AppActivityMonitor(
            appState: state,
            enumerateWindows: {
                if enumerationCount.increment() == 1 {
                    firstEnumerationStarted.fulfill()
                    releaseFirstEnumeration.wait()
                    firstEnumerationReturned.fulfill()
                    return oldWindows
                }
                return newWindows
            }
        )

        monitor.start()
        monitor.refreshWindowsForPickerPresentation {}
        await fulfillment(of: [firstEnumerationStarted], timeout: 1)
        monitor.stop()

        monitor.start()
        monitor.refreshWindowsForPickerPresentation {
            secondEnumerationCompleted.fulfill()
        }
        await fulfillment(of: [secondEnumerationCompleted], timeout: 1)
        XCTAssertEqual(state.runningWindowsByAppID, newWindows)

        releaseFirstEnumeration.signal()
        await fulfillment(of: [firstEnumerationReturned], timeout: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        monitor.stop()

        XCTAssertEqual(state.runningWindowsByAppID, newWindows)
    }

    func testUnchangedRunningAppReusesCachedIconWithoutReloading() {
        let cachedIcon = NSImage(size: NSSize(width: 16, height: 16))
        var app = makeApp(id: "test.running")
        app.icon = cachedIcon
        var reloadCount = 0

        let icon = RunningAppIconPolicy.icon(
            previous: app,
            appURL: app.appURL,
            reload: {
                reloadCount += 1
                return NSImage(size: NSSize(width: 32, height: 32))
            }
        )

        XCTAssertTrue(icon === cachedIcon)
        XCTAssertEqual(reloadCount, 0)
    }

    func testFaviconDomainUsesURLHostWithoutDereferencingDestination() {
        XCTAssertEqual(
            FaviconManager.domain(
                forURLString: "https://one-time.example.test/consume-token",
                fallbackDomain: "fallback.example.test"
            ),
            "one-time.example.test"
        )
    }

    private func assertOpenMode(
        _ expected: BrowserLauncher.OpenMode,
        modifiers: NSEvent.ModifierFlags,
        source: PickerInvocationSource,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actual = PickerShortcutOpenPolicy.mode(for: modifiers, invocationSource: source)
        switch (expected, actual) {
        case (.normal, .normal), (.background, .background), (.privateMode, .privateMode):
            break
        default:
            XCTFail("Expected \(expected), got \(actual)", file: file, line: line)
        }
    }

    private func makeApp(
        id: String,
        displayName: String? = nil,
        urlSchemes: [String] = [],
        hostPatterns: [String] = [],
        sortOrder: Int = 0,
        hotkey: Character? = nil,
        hotkeyKeyCode: UInt16? = nil,
        customFormats: [String]? = nil,
        handlesAllFiles: Bool = false,
        detectedFormats: [String] = []
    ) -> InstalledApp {
        InstalledApp(
            id: id,
            displayName: displayName ?? id,
            appURL: URL(fileURLWithPath: "/Applications/\(id).app"),
            urlSchemes: urlSchemes,
            hostPatterns: hostPatterns,
            isVisible: true,
            sortOrder: sortOrder,
            hotkey: hotkey,
            hotkeyKeyCode: hotkeyKeyCode,
            customFormats: customFormats,
            handlesAllFiles: handlesAllFiles,
            detectedFormats: detectedFormats
        )
    }

    private func makeBrowser(
        profiles: [BrowserProfile] = [],
        profileDataPath: String? = nil,
        profileType: ProfileType? = nil
    ) -> InstalledBrowser {
        InstalledBrowser(
            id: "com.google.Chrome",
            displayName: "Chrome",
            appURL: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
            isVisible: true,
            sortOrder: 0,
            supportsPrivateMode: true,
            privateModeArgs: ["--incognito"],
            profileDataPath: profileDataPath,
            profileType: profileType,
            profiles: profiles
        )
    }

    /// Build a throwaway `.app` bundle with the given frameworks under `Contents/Frameworks` so
    /// bundle-shape detection can be tested without a real installed app.
    private func makeAppBundle(named name: String, frameworks: [String]) throws -> URL {
        let root = try makeTempDirectory().appendingPathComponent("\(name).app", isDirectory: true)
        let frameworksDir = root.appendingPathComponent("Contents/Frameworks", isDirectory: true)
        try FileManager.default.createDirectory(at: frameworksDir, withIntermediateDirectories: true)
        for framework in frameworks {
            try FileManager.default.createDirectory(
                at: frameworksDir.appendingPathComponent(framework, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        return root
    }

    private func makeTempFile(named name: String) throws -> URL {
        let directory = try makeTempDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data("test".utf8).write(to: url)
        return url
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppCatTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.withLock { storage }
    }

    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}
