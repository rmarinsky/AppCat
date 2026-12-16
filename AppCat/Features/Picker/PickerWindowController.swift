import AppKit
import KeyboardShortcuts
import SwiftUI

private enum PickerPanelViewID {
    static let surface = NSUserInterfaceItemIdentifier("PickerPanelSurface")
    static let glass = NSUserInterfaceItemIdentifier("PickerPanelGlass")
    static let hosting = NSUserInterfaceItemIdentifier("PickerPanelHosting")
}

enum PickerSurfaceAppearance {
    static func adaptiveTint(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.04)
    }
}

/// Borderless NSPanel returns false for canBecomeKey by default,
/// which prevents keyboard and mouse input. Override to allow it.
private class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool {
        true
    }

    #if DEV_BUILD
        // Temporary ordering probe for the macOS 27 panel-after-dismissal reproduction.
        // Only lifecycle metadata is recorded: no titles, URLs, item names, or typed text.
        var diagnosticContext: (() -> String)?
        var diagnosticOrdering: ((String, Bool) -> Void)?

        override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
            traceOrdering("order.before mode=\(place.rawValue)", ordersWindowIn: place != .out)
            super.order(place, relativeTo: otherWin)
            traceOrdering("order.after mode=\(place.rawValue)")
        }

        override func orderFrontRegardless() {
            traceOrdering("orderFrontRegardless.before", ordersWindowIn: true)
            super.orderFrontRegardless()
            traceOrdering("orderFrontRegardless.after")
        }

        private func traceOrdering(_ operation: String, ordersWindowIn: Bool = false) {
            guard let diagnosticContext else { return }
            let context = diagnosticContext()
            diagnosticOrdering?(operation, ordersWindowIn)
            let eventType = NSApp.currentEvent.map { Int($0.type.rawValue) } ?? -1
            Log.picker.notice(
                "[DEBUG-picker-ordering] \(operation, privacy: .public) window=\(self.windowNumber) visible=\(self.isVisible) key=\(self.isKeyWindow) appActive=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue) eventType=\(eventType) \(context, privacy: .public)"
            )
        }
    #endif
}

final class PickerHostingView<Content: View>: NSHostingView<Content> {
    override var acceptsFirstResponder: Bool {
        true
    }

    override var needsPanelToBecomeKey: Bool {
        true
    }

    /// The picker floats over another app as a nonactivating panel, so at click time AppCat is
    /// often not the active application and the panel is not key. Without this, AppKit treats the
    /// first click as a window-activation click and swallows it (or lets it fall through to the
    /// app underneath) instead of delivering a usable mouse-down. Accepting first mouse makes the
    /// click land on the picker on the very first press, matching keyboard/global-click handling.
    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }
}

enum PickerPanelKeyResignAction: Equatable {
    case ignore
    case refocus
    case dismiss
}

enum PickerGlobalMouseDownAction: Equatable {
    case ignore
    case refocus
    case dismiss
}

struct PickerGlobalMouseDownObservation: Equatable {
    let screenLocation: NSPoint
    let sessionID: UUID
}

enum PickerPanelInteractionPolicy {
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .canJoinAllApplications,
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle,
    ]
    // `.screenSaver` itself is non-interactive (click-through), but the level right under it keeps
    // the picker above fullscreen/overlay content while remaining interactive.
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
    static let presentationActivationPolicy = NSApplication.ActivationPolicy.accessory
    static let styleMask: NSWindow.StyleMask = [
        .fullSizeContentView,
        .borderless,
        .nonactivatingPanel,
    ]

    static func dismissalActivationPolicy(
        isApplicationActive: Bool,
        isMainWindowVisibleOnActiveSpace: Bool
    ) -> NSApplication.ActivationPolicy {
        guard isApplicationActive else { return .accessory }
        return isMainWindowVisibleOnActiveSpace ? .regular : .accessory
    }

    static func shouldRestoreRegularPolicy(
        isPickerVisible: Bool,
        isMainWindowVisibleOnActiveSpace: Bool
    ) -> Bool {
        !isPickerVisible && isMainWindowVisibleOnActiveSpace
    }

    static func shouldWaitForApplicationDeactivation(
        isApplicationActive: Bool,
        wasWaitingForDeactivation: Bool
    ) -> Bool {
        isApplicationActive || wasWaitingForDeactivation
    }

    /// Making the panel key activates AppCat (needed for the local key/mouse monitors). AppCat is
    /// only an accessory app, so it readily loses active status again — LaunchServices settling,
    /// the previous app reclaiming focus, Mission Control, etc. When that happens the panel resigns
    /// key even though the user never dismissed it. Tearing the picker down then is exactly what
    /// drops it out from under an in-flight click and lets that click (and hover) reach the window
    /// beneath. So only dismiss on a resignation that looks like a genuine click-away — the pointer
    /// is outside the panel. While the pointer is over the panel (or during the presentation grace
    /// period) refocus instead, which reclaims key + active so mouse events keep hitting the picker.
    static func keyResignAction(
        requiresKeyboardFocus: Bool,
        isInDismissGracePeriod: Bool,
        isPointerInsidePanel: Bool,
        isPanelKey: Bool = false,
        observedSessionID: UUID?,
        activeSessionID: UUID?
    ) -> PickerPanelKeyResignAction {
        guard !isPanelKey else { return .ignore }
        guard let observedSessionID, observedSessionID == activeSessionID else { return .ignore }
        guard requiresKeyboardFocus else { return .ignore }
        return (isInDismissGracePeriod || isPointerInsidePanel) ? .refocus : .dismiss
    }

    static func apply(to panel: NSPanel) {
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = false
        panel.level = windowLevel
        panel.collectionBehavior = collectionBehavior
    }
}

enum PickerPanelPositioning {
    static func centeredOrigin(panelSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        NSPoint(
            x: visibleFrame.midX - panelSize.width / 2,
            y: visibleFrame.midY - panelSize.height / 2
        )
    }

    static func nearCursorOrigin(
        mouseLocation: NSPoint,
        panelSize: NSSize,
        visibleFrame: NSRect,
        scale: CGFloat
    ) -> NSPoint {
        let scale = PickerMetrics.clampedScale(scale)
        var origin = NSPoint(
            x: mouseLocation.x - panelSize.width / 2,
            y: mouseLocation.y - panelSize.height / 2 + 40 * scale
        )
        let margin = PickerMetrics.screenMargin
        origin.x = max(visibleFrame.minX + margin, min(origin.x, visibleFrame.maxX - panelSize.width - margin))
        origin.y = max(visibleFrame.minY + margin, min(origin.y, visibleFrame.maxY - panelSize.height - margin))
        return origin
    }
}

@MainActor
final class PickerWindowController: NSObject {
    private var panel: NSPanel?
    private let appState: AppState
    private unowned let coordinator: PickerCoordinator
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var mouseSelection = PickerMouseSelection()
    var allowsModifierCommit: Bool { mouseSelection.allowsModifierCommit }
    private var keyMonitor: Any?
    private var ignoreDismissUntil: Date = .distantPast
    private var isClosing = false
    private var holdRevealWorkItem: DispatchWorkItem?
    /// Hold-⌥Tab taps shorter than this switch without showing the picker.
    static let holdRevealDelay: TimeInterval = 0.12
    private var activeSessionID: UUID?
    private var keyedSessionID: UUID?
    private var presentationDeactivationObserver: NSObjectProtocol?
    private var presentationWorkItem: DispatchWorkItem?
    private let dismissGraceInterval: TimeInterval = 0.12
    private let deactivationResignGraceInterval: TimeInterval = 0.5
    private var typeAheadBuffer = ""
    private var typeAheadResetTask: Task<Void, Never>?
    private let typeAheadResetDelay: UInt64 = 900_000_000

    #if DEV_BUILD
        var diagnostics = PickerDiagnostics()

        private func diagnosticSnapshot() -> PickerDiagnosticSnapshot {
            var state = PickerDiagnosticSnapshot()
            state.window = panel?.windowNumber ?? 0
            state.activeSession = activeSessionID
            state.sessionActive = appState.isPickerSessionActive
            state.stateVisible = appState.isPickerVisible
            state.pending = appState.isPickerPresentationPending
            state.closing = isClosing
            state.panelVisible = panel?.isVisible == true
            state.panelKey = panel?.isKeyWindow == true
            state.onActiveSpace = panel?.isOnActiveSpace == true
            state.occlusionVisible = panel?.occlusionState.contains(.visible) == true
            state.appActive = NSApp.isActive
            state.activationPolicy = NSApp.activationPolicy().rawValue
            state.source = String(describing: appState.pickerInvocationSource)
            state.hasURL = appState.pendingURL != nil
            state.itemCount = appState.pickerItemsSnapshot.count
            state.focusedIndex = appState.focusedBrowserIndex
            state.optionDown = NSEvent.modifierFlags.contains(.option)
            state.mouseButtons = NSEvent.pressedMouseButtons
            state.windowLevel = panel?.level.rawValue ?? 0
            state.ignoresMouseEvents = panel?.ignoresMouseEvents == true
            if let frame = panel?.frame {
                state.frame = [frame.origin.x, frame.origin.y, frame.width, frame.height]
            }
            return state
        }

        private var diagnosticContext: String {
            "session=\(activeSessionID?.uuidString ?? "none") source=\(String(describing: appState.pickerInvocationSource)) closing=\(isClosing) sessionActive=\(appState.isPickerSessionActive) stateVisible=\(appState.isPickerVisible) pending=\(appState.isPickerPresentationPending) hasURL=\(appState.pendingURL != nil)"
        }

        private func traceLifecycle(_ operation: String) {
            diagnostics.record(operation)
            Log.picker.notice(
                "[DEBUG-picker-ordering] \(operation, privacy: .public) window=\(self.panel?.windowNumber ?? -1) panelVisible=\(self.panel?.isVisible == true) appActive=\(NSApp.isActive) policy=\(NSApp.activationPolicy().rawValue) \(self.diagnosticContext, privacy: .public)"
            )
        }
    #endif

    init(appState: AppState, coordinator: PickerCoordinator, panel: NSPanel? = nil) {
        self.appState = appState
        self.coordinator = coordinator
        self.panel = panel
    }

    /// Build the panel + SwiftUI hosting view without presenting — the first real show() then
    /// skips window/view-graph construction. Safe to call once at launch; no-op if built.
    func prewarm() {
        guard panel == nil else { return }
        let screen = screenNearCursor()
        buildPanelIfNeeded(size: panelSize(for: screen))
        panel?.layoutIfNeeded()
        Log.picker.debug("Picker panel pre-warmed")
    }

    private func buildPanelIfNeeded(size: NSSize) {
        guard panel == nil else { return }
        let newPanel = makePanel(size: size)
        panel = newPanel

        let hostingView = PickerHostingView(
            rootView: PickerView()
                .environment(appState)
                .environment(\.pickerCoordinator, WeakPickerCoordinatorReference(coordinator))
        )
        hostingView.identifier = PickerPanelViewID.hosting
        hostingView.autoresizingMask = [.width, .height]
        let container = pickerContentContainer(in: newPanel) ?? newPanel.contentView!
        hostingView.frame = container.bounds
        // Keep hosting view background transparent so vibrancy shows through
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear
        hostingView.layer?.isOpaque = false
        installHostingView(hostingView, in: newPanel, fallbackContainer: container)
    }

    private var dismissalGhostPanel: NSPanel?

    func show() {
        #if DEV_BUILD
            traceLifecycle("show.request")
        #endif
        let wasWaitingForDeactivation = presentationDeactivationObserver != nil || presentationWorkItem != nil
        let sessionID = prepareSession()
        #if DEV_BUILD
            diagnostics.snapshot = { [weak self] in self?.diagnosticSnapshot() ?? PickerDiagnosticSnapshot() }
            diagnostics.begin(sessionID)
        #endif
        presentPreparedSession(sessionID, wasWaitingForDeactivation: wasWaitingForDeactivation)
    }

    /// Establish session identity and its item snapshot before any AppKit presentation work.
    @discardableResult
    func prepareSession() -> UUID {
        mouseSelection.cancel()
        isClosing = false
        let sessionID = UUID()
        activeSessionID = sessionID
        cancelPendingPresentation()
        removePresentationDeactivationObserver()
        // Every show() starts a fresh session: a second link can arrive while the picker is
        // already open (no close in between), and reusing the previous session's snapshot would
        // render stale items in a panel sized and positioned for the wrong list.
        appState.pickerItemsSnapshot = []
        seedPickerSnapshotIfPossible()
        // Reset focus here, not only in the view's onAppear — after a pre-warm the hidden view
        // has already "appeared" once and onAppear may not fire again for the real presentation.
        // `seedPickerSnapshotIfPossible` ran just above, so a manual session already has its items;
        // if it could not seed, this lands on 0 and `prepareInitialFocus` corrects it on appear.
        appState.focusedBrowserIndex = PickerInitialFocusPolicy.initialIndex(
            items: appState.pickerItemsSnapshot,
            frontmostRankKey: appState.manualPickerFrontmostKey,
            invocationSource: appState.pickerInvocationSource
        )
        return sessionID
    }

    private func presentPreparedSession(_ sessionID: UUID, wasWaitingForDeactivation: Bool) {
        let screen = screenNearCursor()
        let targetSize = panelSize(for: screen)

        buildPanelIfNeeded(size: targetSize)

        guard let panel else {
            appState.isPickerPresentationPending = false
            return
        }
        PickerPanelInteractionPolicy.apply(to: panel)
        resizePanelIfNeeded(panel, to: targetSize)
        // A pre-warmed or reused panel may carry stale layer state, so re-apply on every show.
        if let surfaceView = surfaceView(in: panel) {
            applyPanelSurfaceAppearance(to: surfaceView)
        }
        if let visualEffect = materialView(in: panel) {
            applyVisualEffectFallbackAppearance(to: visualEffect)
        }

        positionPanel(panel, on: screen)

        // A nonactivating accessory panel can join another app's fullscreen Space without
        // switching Spaces. If LaunchServices activated AppCat first, wait until deactivation is
        // complete before making the panel key; otherwise the delayed resign would immediately
        // dismiss the picker or leave it visible without keyboard input.
        let shouldWaitForDeactivation = PickerPanelInteractionPolicy.shouldWaitForApplicationDeactivation(
            isApplicationActive: NSApp.isActive,
            wasWaitingForDeactivation: wasWaitingForDeactivation
        )
        NSApp.setActivationPolicy(PickerPanelInteractionPolicy.presentationActivationPolicy)
        if shouldWaitForDeactivation {
            waitForApplicationDeactivationBeforePresenting(sessionID: sessionID)
        } else {
            presentPanelAfterDeactivation(sessionID: sessionID)
        }
    }

    /// The panel pops out of the cursor with a small bounce. Render-server only: one spring on the
    /// content layer's transform plus a short fade, so it never delays input or the first frame.
    private func playPresentationPop(on panel: NSPanel) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let contentView = panel.contentView
        else { return }
        contentView.wantsLayer = true
        guard let layer = contentView.layer else { return }

        let start = Self.cursorAnchoredScale(0.94, layer: layer, panelFrame: panel.frame)

        let pop = CASpringAnimation(keyPath: "transform")
        pop.fromValue = start
        pop.toValue = CATransform3DIdentity
        pop.mass = 1
        pop.stiffness = 4000
        pop.damping = 82
        pop.duration = pop.settlingDuration

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.03
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)

        layer.add(pop, forKey: "pickerPresentationPop")
        layer.add(fade, forKey: "pickerPresentationFade")
    }

    /// A scale transform around the cursor when it is over the panel, else around the panel's centre.
    private static func cursorAnchoredScale(_ scale: CGFloat, layer: CALayer, panelFrame: NSRect) -> CATransform3D {
        let mouse = NSEvent.mouseLocation
        let bounds = layer.bounds
        var origin = CGPoint(x: mouse.x - panelFrame.minX, y: mouse.y - panelFrame.minY)
        if !bounds.contains(origin) { origin = CGPoint(x: bounds.midX, y: bounds.midY) }
        // Layer transforms are applied about the anchor point, so express the origin relative to it.
        let pivot = CGPoint(
            x: origin.x - bounds.width * layer.anchorPoint.x,
            y: origin.y - bounds.height * layer.anchorPoint.y
        )
        return CATransform3DMakeAffineTransform(
            CGAffineTransform(translationX: pivot.x, y: pivot.y)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -pivot.x, y: -pivot.y)
        )
    }

    /// Plays a 0.1 s shrink-and-fade of the picker's last frame in a separate click-through panel.
    /// The real panel still leaves in the same instant, so the close and focus hand-off paths are
    /// untouched; only a picture of the picker lingers.
    private func playDismissalGhost(of panel: NSPanel) {
        guard panel.isVisible, appState.isPickerVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let hosting = hostingView(in: panel), hosting.bounds.width > 0, hosting.bounds.height > 0,
              let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)
        else { return }
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let image = NSImage(size: hosting.bounds.size)
        image.addRepresentation(bitmap)

        let ghost = dismissalGhostPanel ?? {
            let ghost = NSPanel(
                contentRect: panel.frame,
                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            ghost.isOpaque = false
            ghost.backgroundColor = .clear
            ghost.hasShadow = false
            ghost.ignoresMouseEvents = true
            ghost.hidesOnDeactivate = false
            ghost.animationBehavior = .none
            dismissalGhostPanel = ghost
            return ghost
        }()
        ghost.level = panel.level
        ghost.collectionBehavior = panel.collectionBehavior
        ghost.setFrame(panel.frame, display: false)

        let surface = makePanelSurfaceView(frame: NSRect(origin: .zero, size: panel.frame.size))
        let imageView = NSImageView(frame: surface.bounds)
        imageView.image = image
        imageView.imageScaling = .scaleNone
        imageView.autoresizingMask = [.width, .height]
        if #available(macOS 26.0, *), let glassView = glassEffectView(in: surface) {
            glassView.contentView = imageView
        } else {
            surface.addSubview(imageView)
        }
        ghost.contentView = surface
        surface.wantsLayer = true
        ghost.orderFrontRegardless()
        guard let layer = surface.layer else {
            ghost.orderOut(nil)
            return
        }

        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = CATransform3DIdentity
        shrink.toValue = Self.cursorAnchoredScale(0.94, layer: layer, panelFrame: panel.frame)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [shrink, fade]
        group.duration = 0.1
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)

        layer.opacity = 0 // model value is the end state
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak ghost, weak surface] in
            // A newer dismissal may already own the ghost panel.
            guard let ghost, let surface, ghost.contentView === surface else { return }
            ghost.orderOut(nil)
            ghost.contentView = nil
        }
        layer.add(group, forKey: "pickerDismissal")
        CATransaction.commit()
    }

    /// Re-assert fullscreen-safe policy, position under the cursor, and z-order (hold-⌥Tab steps).
    func reassertVisibility() {
        guard !isClosing, appState.isPickerSessionActive, let panel else { return }
        #if DEV_BUILD
            traceLifecycle("hold.reassert")
        #endif
        // A second Tab during the reveal delay means the user is browsing: show the panel now.
        if let holdRevealWorkItem {
            holdRevealWorkItem.perform()
            holdRevealWorkItem.cancel()
            return
        }
        PickerPanelInteractionPolicy.apply(to: panel)
        let screen = screenNearCursor()
        resizePanelIfNeeded(panel, to: panelSize(for: screen))
        positionPanel(panel, on: screen)
        panel.orderFrontRegardless()
    }

    private func presentPanelAfterDeactivation(sessionID: UUID) {
        guard sessionID == activeSessionID,
              !isClosing,
              appState.isPickerSessionActive,
              let panel
        else { return }
        guard !NSApp.isActive else {
            // LaunchServices can briefly reactivate AppCat during the settling interval. Re-arm
            // the deactivation wait instead of abandoning a visible picker session with no panel.
            waitForApplicationDeactivationBeforePresenting(sessionID: sessionID)
            return
        }
        removePresentationDeactivationObserver()

        // A quick ⌥Tab tap (released within the reveal delay) switches without ever showing the
        // panel, like ⌘Tab. Option release commits through the pending session; close() cancels this.
        if appState.pickerInvocationSource == .holdOptionTab, !panel.isVisible, holdRevealWorkItem == nil {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self, sessionID == self.activeSessionID else { return }
                self.presentPanelAfterDeactivation(sessionID: sessionID)
            }
            holdRevealWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdRevealDelay, execute: workItem)
            return
        }
        holdRevealWorkItem = nil

        ignoreDismissUntil = Date().addingTimeInterval(dismissGraceInterval)
        panel.orderFrontRegardless()
        playPresentationPop(on: panel)
        appState.isPickerVisible = true
        appState.isPickerPresentationPending = false
        if appState.pickerInvocationSource.requiresKeyboardFocus {
            focusPanel(panel)
        } else {
            panel.resignKey()
        }

        installMonitors()

        Log.picker.debug("Picker shown")
    }

    private func waitForApplicationDeactivationBeforePresenting(sessionID: UUID) {
        guard sessionID == activeSessionID, !isClosing, appState.isPickerSessionActive else { return }
        installPresentationDeactivationObserver(sessionID: sessionID)
        NSApp.deactivate()
        if !NSApp.isActive {
            schedulePresentationAfterDeactivation(sessionID: sessionID)
        }
    }

    private func installPresentationDeactivationObserver(sessionID: UUID) {
        guard sessionID == activeSessionID else { return }
        guard presentationDeactivationObserver == nil else { return }
        presentationDeactivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.schedulePresentationAfterDeactivation(sessionID: sessionID)
            }
        }
    }

    private func schedulePresentationAfterDeactivation(sessionID: UUID) {
        guard sessionID == activeSessionID, !isClosing, appState.isPickerSessionActive else { return }
        guard presentationWorkItem == nil else { return }
        removePresentationDeactivationObserver()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, sessionID == self.activeSessionID else { return }
            self.presentationWorkItem = nil
            self.presentPanelAfterDeactivation(sessionID: sessionID)
            // The deactivation can still deliver a key resignation about 0.3 s after the panel
            // shows. A longer grace turns it into a refocus instead of a dismissal.
            if self.appState.isPickerVisible {
                self.ignoreDismissUntil = Date().addingTimeInterval(self.deactivationResignGraceInterval)
            }
        }
        presentationWorkItem = workItem
        // No settling pause: a late reactivation re-arms the wait in `presentPanelAfterDeactivation`,
        // and a late key resignation refocuses during the grace period set above.
        DispatchQueue.main.async(execute: workItem)
    }

    private func cancelPendingPresentation() {
        presentationWorkItem?.cancel()
        presentationWorkItem = nil
        holdRevealWorkItem?.cancel()
        holdRevealWorkItem = nil
    }

    private func removePresentationDeactivationObserver() {
        if let presentationDeactivationObserver {
            NotificationCenter.default.removeObserver(presentationDeactivationObserver)
            self.presentationDeactivationObserver = nil
        }
    }

    func close(animated: Bool = true) {
        mouseSelection.cancel()
        #if DEV_BUILD
            traceLifecycle("close.begin")
        #endif
        if animated, let panel { playDismissalGhost(of: panel) }
        isClosing = true
        activeSessionID = nil
        keyedSessionID = nil
        cancelPendingPresentation()
        removePresentationDeactivationObserver()
        ignoreDismissUntil = .distantPast
        clearTypeAheadBuffer()
        appState.isPickerVisible = false
        appState.isPickerPresentationPending = false
        appState.clearPendingOpen()
        appState.pickerInvocationSource = .linkRouting
        appState.pickerItemsSnapshot = []
        appState.manualPickerWindowRanks = [:]
        appState.manualPickerFrontmostKey = nil
        removeMonitors()
        panel?.orderOut(nil)
        #if DEV_BUILD
            traceLifecycle("close.afterOrderOut")
        #endif
        // Keep an inactive app accessory while the nonactivating panel leaves the screen. The
        // visible main window can restore regular policy from applicationDidBecomeActive later.
        NSApp.setActivationPolicy(PickerPanelInteractionPolicy.dismissalActivationPolicy(
            isApplicationActive: NSApp.isActive,
            isMainWindowVisibleOnActiveSpace: MainWindowActivation.isMainWindowVisibleOnActiveSpace
        ))
        DispatchQueue.main.async { [weak self] in
            self?.isClosing = false
            #if DEV_BUILD
                self?.traceLifecycle("close.nextRunLoop")
            #endif
        }
        #if DEV_BUILD
            traceLifecycle("close.afterActivationPolicy")
            diagnostics.closed()
        #endif
        Log.picker.debug("Picker dismissed")
    }

    private func focusPanel(_ panel: NSPanel) {
        keyedSessionID = activeSessionID
        panel.makeKey()
        panel.makeFirstResponder(hostingView(in: panel))
    }

    // MARK: - Monitors

    private func installMonitors() {
        removeMonitors()

        // Dismiss on click outside
        guard let observedSessionID = activeSessionID else { return }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp]) { [weak self] event in
            let isMouseUp = event.type == .leftMouseUp
            let eventNumber = event.eventNumber
            Self.deferGlobalMouseDownObservation(event: event, sessionID: observedSessionID) { [weak self] observation in
                guard let self else { return }
                if isMouseUp {
                    guard observation.sessionID == self.activeSessionID else { return }
                    // A release delivered to another app cannot select a picker tile.
                    if self.mouseSelection.mouseUp(session: observation.sessionID, item: nil, eventNumber: eventNumber) == .cancel {
                        self.close()
                    }
                    return
                }
                switch Self.globalMouseDownAction(
                    at: observation.screenLocation,
                    panelFrame: self.panel?.frame,
                    observedSessionID: observation.sessionID,
                    activeSessionID: self.activeSessionID,
                    isClosing: self.isClosing,
                    isPickerSessionActive: self.appState.isPickerSessionActive,
                    isPickerVisible: self.appState.isPickerVisible,
                    isPanelVisible: self.panel?.isVisible == true,
                    requiresKeyboardFocus: self.appState.pickerInvocationSource.requiresKeyboardFocus
                ) {
                case .ignore:
                    break
                case .refocus:
                    guard !self.isInDismissGracePeriod, let panel = self.panel else { return }
                    #if DEV_BUILD
                        self.traceLifecycle("globalMouse.refocus")
                    #endif
                    panel.orderFrontRegardless()
                    self.focusPanel(panel)
                case .dismiss:
                    guard !self.isInDismissGracePeriod else { return }
                    self.close()
                }
            }
        }

        // Own both halves of the click. Keep the panel alive until mouse-up and prevent SwiftUI
        // from running a second Button action. Keyboard/accessibility keep their existing paths.
        localClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp], handler: localMouseHandler(for: observedSessionID)
        )

        // Handle keyboard events via local monitor since SwiftUI's
        // .onKeyPress does not work reliably inside an NSPanel.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyEvent(event) ? nil : event
        }
    }

    func localMouseHandler(for observedSessionID: UUID) -> (NSEvent) -> NSEvent? {
        { [weak self] event in
            guard let self, let panel = self.panel else { return event }
            guard observedSessionID == self.activeSessionID,
                  !self.isClosing, self.appState.isPickerSessionActive,
                  event.type == .leftMouseDown || event.type == .leftMouseUp
            else { return event }
            let eventWindowIsPanel = event.window === panel
            let isDown = event.type == .leftMouseDown
            guard eventWindowIsPanel || (!isDown && self.mouseSelection.isTracking) else { return event }
            #if DEV_BUILD
                self.diagnostics.input(event, origin: "local.selection")
            #endif
            let item = eventWindowIsPanel
                ? self.itemForMouseEvent(at: panel.convertPoint(toScreen: event.locationInWindow)) : nil
            let action = isDown
                ? self.mouseSelection.mouseDown(session: self.activeSessionID, item: item?.id, eventNumber: event.eventNumber)
                : self.mouseSelection.mouseUp(session: self.activeSessionID, item: item?.id, eventNumber: event.eventNumber)
            #if DEV_BUILD
                // Do not stringify .select: its associated item ID can contain private content.
                self.diagnostics.record(isDown ? "mouse.press" : "mouse.release", detail: "tracking=\(self.mouseSelection.isTracking)")
            #endif
            switch action {
            case .passThrough:
                return event
            case .consume:
                if isDown { self.coordinator.onPickerMousePress?() }
                return nil
            case .cancel:
                self.close()
                return nil
            case let .select(id):
                if let item, item.id == id {
                    // Do not move focus on mouse-down: SwiftUI centers the focused tile and
                    // would scroll it away from the pointer before the matching mouse-up.
                    if let index = self.pickerItemsForCurrentSession().firstIndex(where: { $0.id == id }) {
                        self.appState.focusedBrowserIndex = index
                    }
                    self.coordinator.select(item, state: self.appState, source: .pickerClick)
                }
                return nil
            }
        }

    }

    private func removeMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private var isInDismissGracePeriod: Bool {
        Date() < ignoreDismissUntil
    }

    // MARK: - Key Handling

    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard !isClosing, appState.isPickerVisible else { return false }

        switch Int(event.keyCode) {
        case 53: // Escape
            clearTypeAheadBuffer()
            coordinator.dismissPicker(state: appState)
            return true
        case 36, 49: // Return / Space
            confirmFocusedSelection()
            return true
        case 51: // Delete / Backspace
            removeLastTypeAheadCharacter()
            return true
        case 48: // Tab
            // The activation chord itself is claimed by the global hot key, which already steps
            // focus. Handling it here too would advance twice per press if the system ever lets the
            // chord through to the key panel as well.
            if Self.isActivationChordRepeat(event) { return true }
            clearTypeAheadBuffer()
            let itemCount = itemCountForFocusNavigation()
            if event.modifierFlags.contains(.shift) {
                moveFocusWrapping(-1, itemCount: itemCount)
            } else {
                moveFocusWrapping(1, itemCount: itemCount)
            }
            return true
        case 123: // Left arrow
            clearTypeAheadBuffer()
            moveFocus(-1, itemCount: itemCountForFocusNavigation())
            return true
        case 124: // Right arrow
            clearTypeAheadBuffer()
            moveFocus(1, itemCount: itemCountForFocusNavigation())
            return true
        case 125: // Down arrow
            clearTypeAheadBuffer()
            let itemCount = itemCountForFocusNavigation()
            moveFocus(1, itemCount: itemCount)
            return true
        case 126: // Up arrow
            clearTypeAheadBuffer()
            let itemCount = itemCountForFocusNavigation()
            moveFocus(-1, itemCount: itemCount)
            return true
        default:
            let items = pickerItemsForCurrentSession()
            let pressedKeyCode = event.keyCode
            let mode = PickerShortcutOpenPolicy.mode(
                for: event.modifierFlags,
                invocationSource: appState.pickerInvocationSource
            )

            if canHandlePickerShortcut(event),
               let item = PickerShortcutAssigner.item(
                   forKeyCode: pressedKeyCode,
                   in: items,
                   positionalEnabled: appState.selectWithNumberKeys
               )
            {
                guard !event.isARepeat else { return true }
                coordinator.select(item, mode: mode, state: appState, source: .pickerHotkey)
                return true
            }

            if let typed = typeAheadCharacter(from: event) {
                appendTypeAheadCharacter(typed, items: items)
                return true
            }

            return false
        }
    }

    private func confirmFocusedSelection() {
        let items = pickerItemsForCurrentSession()
        switch PickerConfirmPolicy.action(
            itemCount: items.count,
            focusedIndex: appState.focusedBrowserIndex,
            url: appState.pendingURL,
            invocationSource: appState.pickerInvocationSource
        ) {
        case let .openItem(index):
            coordinator.select(items[index], state: appState)
        case .configureApps:
            coordinator.configureAppsForUnmatchedFile(state: appState)
        case .consume:
            break
        }
    }

    private func canHandlePickerShortcut(_ event: NSEvent) -> Bool {
        var blocked: NSEvent.ModifierFlags = [.command, .control]
        if appState.isManualPickerPresentation,
           appState.pickerInvocationSource != .holdOptionTab
        {
            blocked.insert([.shift, .option])
        }
        return event.modifierFlags.intersection(blocked).isEmpty
    }

    private func typeAheadCharacter(from event: NSEvent) -> String? {
        let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(blockedModifiers).isEmpty else { return nil }
        guard let value = event.charactersIgnoringModifiers, value.count == 1 else { return nil }
        guard let scalar = value.unicodeScalars.first, CharacterSet.alphanumerics.contains(scalar) else {
            return nil
        }
        return value
    }

    private func appendTypeAheadCharacter(_ character: String, items: [PickerItem]) {
        typeAheadBuffer += character
        if focusFirstTypeAheadMatch(in: items) == false, typeAheadBuffer.count > 1 {
            typeAheadBuffer = character
            _ = focusFirstTypeAheadMatch(in: items)
        }
        scheduleTypeAheadReset()
    }

    private func removeLastTypeAheadCharacter() {
        guard !typeAheadBuffer.isEmpty else { return }
        typeAheadBuffer.removeLast()
        if typeAheadBuffer.isEmpty {
            clearTypeAheadBuffer()
            return
        }
        _ = focusFirstTypeAheadMatch(in: pickerItemsForCurrentSession())
        scheduleTypeAheadReset()
    }

    @discardableResult
    private func focusFirstTypeAheadMatch(in items: [PickerItem]) -> Bool {
        guard let index = PickerTypeAheadMatcher.firstMatchIndex(in: items, query: typeAheadBuffer) else {
            return false
        }
        appState.focusedBrowserIndex = index
        return true
    }

    private func scheduleTypeAheadReset() {
        typeAheadResetTask?.cancel()
        typeAheadResetTask = Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.typeAheadResetDelay)
            guard !Task.isCancelled else { return }
            self.typeAheadBuffer = ""
            self.typeAheadResetTask = nil
        }
    }

    private func clearTypeAheadBuffer() {
        typeAheadResetTask?.cancel()
        typeAheadResetTask = nil
        typeAheadBuffer = ""
    }

    private func refreshPickerItemsSnapshot() {
        appState.pickerItemsSnapshot = PickerItem.items(
            for: appState.pendingURL,
            pickerBrowsers: appState.pickerBrowsers,
            allBrowsers: appState.browsers,
            apps: appState.routingApps,
            appUsage: appState.appUsage,
            runningBundleIDs: appState.cachedRunningBundleIDs,
            windowsByAppID: appState.cachedWindowsByAppID,
            manualPickerTargetCounts: appState.manualPickerTargetCounts,
            windowActivationRanks: appState.manualPickerWindowRanks,
            regularBundleIDs: appState.regularAppBundleIDs,
            runningAppsByBundleID: appState.runningAppsByBundleID,
            showWindowlessApps: appState.showWindowlessApps,
            showBackgroundApps: appState.showBackgroundApps,
            hiddenAppIDs: appState.hiddenPickerAppIDs
        )
    }

    private func pickerItemsForCurrentSession() -> [PickerItem] {
        guard appState.pickerItemsSnapshot.isEmpty else { return appState.pickerItemsSnapshot }
        refreshPickerItemsSnapshot()
        return appState.pickerItemsSnapshot
    }

    private func itemCountForFocusNavigation() -> Int {
        let cachedCount = appState.pickerItemsSnapshot.count
        guard cachedCount == 0 else { return cachedCount }

        return estimatedPickerItemCount()
    }

    private func estimatedPickerItemCount() -> Int {
        let browserIDs = Set(appState.browsers.map(\.id))

        guard let pendingURL = appState.pendingURL else {
            let runningBundleIDs = appState.cachedRunningBundleIDs
                ?? Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            let windowsByAppID = appState.cachedWindowsByAppID ?? [:]
            let runningBrowsers = PickerItem.matchingBrowsers(for: nil, in: appState.pickerBrowsers)
                .filter { runningBundleIDs.contains($0.id) }
            let browserCount = runningBrowsers.reduce(0) { count, browser in
                count + max(1, windowsByAppID[browser.id]?.count ?? 0)
            }
            let appCount = appState.apps.reduce(0) { count, app in
                app.isVisible && runningBundleIDs.contains(app.id) && !browserIDs.contains(app.id)
                    ? count + max(1, windowsByAppID[app.id]?.count ?? 0)
                    : count
            }
            return browserCount + appCount
        }

        let browserCount = pickerBrowserItemCount(
            PickerItem.matchingBrowsers(for: pendingURL, in: appState.pickerBrowsers)
        )
        let appCount = PickerItem.matchingApps(
            for: pendingURL,
            in: appState.routingApps,
            excludingBundleIDs: browserIDs,
            includingLaunchServicesCandidates: false
        ).count
        return browserCount + appCount
    }

    /// Rebuild the switcher snapshot after a live window-cache refresh landed while the picker
    /// is on screen. Skips churn when the visible list is unchanged; otherwise keeps the user's
    /// focused tile by remapping the focus index by item id, then re-fits the panel.
    func refreshSnapshotForVisibleSession() {
        guard appState.isPickerSessionActive,
              appState.pickerInvocationSource.refreshesLiveSnapshot,
              !isClosing
        else { return }

        let oldItems = appState.pickerItemsSnapshot
        let oldIndex = appState.focusedBrowserIndex
        appState.pickerItemsSnapshot = []
        refreshPickerItemsSnapshot()
        // Tiles already on screen keep their slots; a fresh re-sort mid-open made them slide
        // past each other. The new order shows on the next presentation.
        let newItems = Self.stableOrderedItems(oldItems: oldItems, newItems: appState.pickerItemsSnapshot)
        appState.pickerItemsSnapshot = newItems

        guard newItems.map(\.id) != oldItems.map(\.id) else { return }

        appState.focusedBrowserIndex = Self.remappedFocusIndex(
            oldItems: oldItems,
            newItems: newItems,
            oldIndex: oldIndex
        )
        if let panel {
            let screen = screenNearCursor()
            resizePanelIfNeeded(panel, to: panelSize(for: screen))
            positionPanel(panel, on: screen)
        }
        Log.picker.debug("Picker snapshot refreshed in place (\(oldItems.count) → \(newItems.count) items)")
    }

    func moveFocusForVisibleSession(delta: Int) {
        guard appState.isPickerSessionActive else { return }
        clearTypeAheadBuffer()
        moveFocusWrapping(delta, itemCount: itemCountForFocusNavigation())
    }

    func openFocusedItemForVisibleSession() {
        guard appState.isPickerSessionActive else { return }
        let items = pickerItemsForCurrentSession()
        guard items.indices.contains(appState.focusedBrowserIndex) else {
            // Hold Option-release (and toggle confirm) must not leave an empty/OOB session stuck.
            coordinator.dismissPicker(state: appState)
            return
        }
        coordinator.select(items[appState.focusedBrowserIndex], state: appState, source: .pickerHotkey)
    }

    private func itemForMouseEvent(at screenLocation: NSPoint) -> PickerItem? {
        guard appState.isPickerVisible,
              !isClosing,
              let panel
        else {
            return nil
        }

        let items = pickerItemsForCurrentSession()
        guard let index = Self.itemIndexForManualPickerClick(
            at: screenLocation,
            panelFrame: panel.frame,
            itemCount: items.count,
            scrollOffsetX: pickerScrollOffsetX(in: panel),
            scale: pickerScale,
            showsIncognitoHint: appState.showsPickerIncognitoHint
        ) else {
            return nil
        }

        return items[index]
    }

    /// Whether this Tab event *is* the configured activation chord, which the global hot key has
    /// already acted on. Compared on the exact modifier set, so ⇧⌥Tab (a different set) still
    /// reaches the panel and steps backward.
    static func isActivationChordRepeat(
        _ event: NSEvent,
        shortcut: KeyboardShortcuts.Shortcut? = KeyboardShortcuts.getShortcut(for: .openPickerManually)
    ) -> Bool {
        guard let shortcut, shortcut.key == .tab else { return false }
        let relevant: NSEvent.ModifierFlags = [.option, .command, .control, .shift]
        return event.modifierFlags.intersection(relevant) == shortcut.modifiers.intersection(relevant)
    }

    /// Live refresh merge: items still present keep their on-screen order (with fresh data),
    /// removed items drop out, and new items are appended in their new relative order.
    static func stableOrderedItems(oldItems: [PickerItem], newItems: [PickerItem]) -> [PickerItem] {
        let newByID = Dictionary(newItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let oldIDs = Set(oldItems.map(\.id))
        return oldItems.compactMap { newByID[$0.id] } + newItems.filter { !oldIDs.contains($0.id) }
    }

    /// Where focus should land after the item list is replaced: follow the focused item's id,
    /// fall back to the same position clamped into bounds.
    static func remappedFocusIndex(oldItems: [PickerItem], newItems: [PickerItem], oldIndex: Int) -> Int {
        guard !newItems.isEmpty else { return 0 }
        guard oldItems.indices.contains(oldIndex) else { return 0 }
        let focusedID = oldItems[oldIndex].id
        return newItems.firstIndex { $0.id == focusedID } ?? min(oldIndex, newItems.count - 1)
    }

    static func shouldDismissForGlobalMouseDown(at screenLocation: NSPoint, panelFrame: NSRect?) -> Bool {
        guard let panelFrame else { return true }
        return !panelFrame.contains(screenLocation)
    }

    static func deferGlobalMouseDownObservation(
        event: NSEvent,
        sessionID: UUID,
        action: @escaping @MainActor (PickerGlobalMouseDownObservation) -> Void
    ) {
        // A windowless NSEvent already carries screen coordinates. Convert an associated
        // window's point now, before the window or pointer can move during deferred delivery.
        let screenLocation = event.window?.convertPoint(toScreen: event.locationInWindow) ?? event.locationInWindow
        let observation = PickerGlobalMouseDownObservation(
            screenLocation: screenLocation,
            sessionID: sessionID
        )
        Task { @MainActor in
            action(observation)
        }
    }

    static func globalMouseDownAction(
        at screenLocation: NSPoint,
        panelFrame: NSRect?,
        observedSessionID: UUID,
        activeSessionID: UUID?,
        isClosing: Bool,
        isPickerSessionActive: Bool,
        isPickerVisible: Bool,
        isPanelVisible: Bool,
        requiresKeyboardFocus: Bool
    ) -> PickerGlobalMouseDownAction {
        guard observedSessionID == activeSessionID,
              !isClosing,
              isPickerSessionActive,
              isPickerVisible,
              isPanelVisible,
              let panelFrame
        else {
            return .ignore
        }
        if panelFrame.contains(screenLocation) {
            return requiresKeyboardFocus ? .refocus : .ignore
        }
        return .dismiss
    }

    static func itemIndexForManualPickerClick(
        at screenLocation: NSPoint,
        panelFrame: NSRect?,
        itemCount: Int,
        scrollOffsetX: CGFloat,
        scale: CGFloat,
        showsIncognitoHint: Bool = false
    ) -> Int? {
        guard itemCount > 0,
              let panelFrame,
              panelFrame.contains(screenLocation)
        else {
            return nil
        }

        let scale = PickerMetrics.clampedScale(scale)
        let localX = screenLocation.x - panelFrame.minX
        let localY = screenLocation.y - panelFrame.minY
        let verticalPadding = PickerMetrics.verticalPadding(scale: scale)
        let itemBottom = showsIncognitoHint
            ? PickerMetrics.panelHeight(showsIncognitoHint: true, scale: scale)
                - PickerMetrics.scrollHeight(showsIncognitoHint: true, scale: scale)
            : verticalPadding
        guard localY >= itemBottom,
              localY <= itemBottom + PickerMetrics.itemHeight(scale: scale)
        else {
            return nil
        }

        let itemWidth = PickerMetrics.itemWidth(scale: scale)
        let stride = itemWidth + PickerMetrics.itemSpacing(scale: scale)
        let contentX = localX + scrollOffsetX - PickerMetrics.horizontalPadding(scale: scale)
        guard contentX >= 0 else { return nil }

        let rawIndex = Int(floor(contentX / stride))
        guard rawIndex >= 0, rawIndex < itemCount else { return nil }
        let xWithinSlot = contentX - CGFloat(rawIndex) * stride
        guard xWithinSlot <= itemWidth else { return nil }
        return rawIndex
    }

    private func seedPickerSnapshotIfPossible() {
        guard appState.pickerItemsSnapshot.isEmpty else { return }
        // For the no-URL apps/windows picker we need the running-apps cache to be warm, otherwise
        // refreshPickerItemsSnapshot would trigger a synchronous NSWorkspace + AX window
        // enumeration on the present frame. For the URL case there is no such dependency, so seed
        // eagerly here (before makeKeyAndOrderFront) so the very first body pass renders from a
        // ready snapshot instead of recomputing — and any file-URL LaunchServices lookup happens
        // once, here, rather than repeatedly during body evaluation.
        if appState.pendingURL == nil, appState.cachedRunningBundleIDs == nil { return }
        refreshPickerItemsSnapshot()
    }

    private func pickerBrowserItemCount(_ browsers: [InstalledBrowser]) -> Int {
        browsers.reduce(0) { count, browser in
            let visibleProfiles = browser.profiles.filter(\.isVisible)
            if visibleProfiles.isEmpty, browser.isVisible {
                return count + 1
            }
            return count + visibleProfiles.count
        }
    }

    private func moveFocus(_ delta: Int, itemCount: Int) {
        let newIndex = appState.focusedBrowserIndex + delta
        if newIndex >= 0, newIndex < itemCount {
            appState.focusedBrowserIndex = newIndex
        }
    }

    private func moveFocusWrapping(_ delta: Int, itemCount: Int) {
        guard itemCount > 0 else { return }
        let newIndex = (appState.focusedBrowserIndex + delta + itemCount) % itemCount
        appState.focusedBrowserIndex = newIndex
    }

    // MARK: - Panel

    private func panelSize(for screen: NSScreen) -> NSSize {
        panelSurfaceSize(for: screen)
    }

    private func panelSurfaceSize(for screen: NSScreen) -> NSSize {
        let scale = pickerScale
        let itemCount = itemCountForPanelSizing()
        let showsFileEmptyState = PickerEmptyStatePolicy.action(
            for: appState.pendingURL,
            itemCount: itemCount,
            invocationSource: appState.pickerInvocationSource
        ) == .configureApps
        return NSSize(
            width: PickerMetrics.panelWidth(
                itemCount: itemCount,
                availableWidth: screen.visibleFrame.width,
                showsFileEmptyState: showsFileEmptyState,
                scale: scale
            ),
            height: PickerMetrics.panelHeight(
                showsIncognitoHint: appState.showsPickerIncognitoHint,
                scale: scale
            )
        )
    }

    private func makePanel(size: NSSize) -> NSPanel {
        let panel = KeyablePanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: PickerPanelInteractionPolicy.styleMask,
            backing: .buffered,
            defer: false
        )
        #if DEV_BUILD
            panel.diagnosticContext = { [weak self] in
                self?.diagnosticContext ?? "controller=gone"
            }
            panel.diagnosticOrdering = { [weak self] operation, ordersWindowIn in
                guard let self else { return }
                self.diagnostics.record(operation)
                if ordersWindowIn && self.activeSessionID == nil {
                    // Symbolicate only anomalous front ordering, not the normal click path.
                    for (index, frame) in Thread.callStackSymbols.prefix(18).enumerated() {
                        self.diagnostics.record("unexpectedOrder.stack", detail: "frame=\(index) \(frame)")
                    }
                    self.diagnostics.flush()
                }
            }
        #endif
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.isMovableByWindowBackground = false
        // Deliver hover (mouse-moved) events to the panel so type-to-focus highlighting and the
        // pointing-hand cursor track the pointer instead of leaking to the window underneath.
        panel.acceptsMouseMovedEvents = true
        PickerPanelInteractionPolicy.apply(to: panel)

        let surfaceView = makePanelSurfaceView(frame: panelSurfaceFrame(in: NSRect(origin: .zero, size: size)))
        panel.contentView = surfaceView

        panel.delegate = self

        return panel
    }

    private func makePanelSurfaceView(frame: NSRect) -> NSView {
        if #available(macOS 26.0, *) {
            return makeGlassSurfaceView(frame: frame)
        }

        let surfaceView = NSView(frame: frame)
        surfaceView.identifier = PickerPanelViewID.surface
        surfaceView.wantsLayer = true
        applyPanelSurfaceAppearance(to: surfaceView)

        let visualEffect = NSVisualEffectView(frame: surfaceView.bounds)
        visualEffect.autoresizingMask = [.width, .height]
        visualEffect.wantsLayer = true
        applyVisualEffectFallbackAppearance(to: visualEffect)
        surfaceView.addSubview(visualEffect)
        return surfaceView
    }

    @available(macOS 26.0, *)
    private func makeGlassSurfaceView(frame: NSRect) -> NSGlassEffectContainerView {
        let container = NSGlassEffectContainerView(frame: frame)
        container.identifier = PickerPanelViewID.surface
        container.spacing = 0

        let glassView = NSGlassEffectView(frame: container.bounds)
        glassView.identifier = PickerPanelViewID.glass
        glassView.autoresizingMask = [.width, .height]
        container.contentView = glassView

        applyPanelSurfaceAppearance(to: container)
        return container
    }

    private func applyPanelSurfaceAppearance(to surfaceView: NSView) {
        let radius = PickerMetrics.panelCornerRadius(scale: pickerScale)
        if #available(macOS 26.0, *) {
            if let glassContainer = surfaceView as? NSGlassEffectContainerView {
                glassContainer.spacing = 0
            }
            if let glassView = glassEffectView(in: surfaceView) {
                glassView.style = .regular
                glassView.cornerRadius = radius
                glassView.tintColor = PickerSurfaceAppearance.adaptiveTint(for: glassView.effectiveAppearance)
            }
            return
        }

        surfaceView.wantsLayer = true
        surfaceView.layer?.cornerRadius = radius
        surfaceView.layer?.cornerCurve = .continuous
        surfaceView.layer?.masksToBounds = true
        surfaceView.layer?.backgroundColor = NSColor.clear.cgColor
        surfaceView.layer?.isOpaque = false
        surfaceView.layer?.borderWidth = 0
        surfaceView.layer?.borderColor = nil
    }

    private func applyVisualEffectFallbackAppearance(to visualEffect: NSVisualEffectView) {
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.layer?.cornerRadius = PickerMetrics.panelCornerRadius(scale: pickerScale)
        visualEffect.layer?.cornerCurve = .continuous
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 0
        visualEffect.layer?.borderColor = nil
        visualEffect.layer?.backgroundColor = PickerSurfaceAppearance.adaptiveTint(
            for: visualEffect.effectiveAppearance
        ).cgColor
    }

    private func refreshPanelAppearance() {
        guard let panel else { return }
        if let surfaceView = surfaceView(in: panel) {
            applyPanelSurfaceAppearance(to: surfaceView)
        }
        if let visualEffect = materialView(in: panel) {
            applyVisualEffectFallbackAppearance(to: visualEffect)
        }
    }

    private func materialView(in panel: NSPanel) -> NSVisualEffectView? {
        panel.contentView.flatMap { firstDescendant(of: NSVisualEffectView.self, in: $0) }
    }

    private func surfaceView(in panel: NSPanel) -> NSView? {
        panel.contentView.flatMap { firstDescendant(in: $0, matching: { $0.identifier == PickerPanelViewID.surface }) }
    }

    private func hostingView(in panel: NSPanel) -> NSView? {
        panel.contentView.flatMap { firstDescendant(in: $0, matching: { $0.identifier == PickerPanelViewID.hosting }) }
    }

    private func pickerScrollOffsetX(in panel: NSPanel) -> CGFloat {
        guard let contentView = panel.contentView,
              let scrollView = firstDescendant(of: NSScrollView.self, in: contentView)
        else {
            return 0
        }

        return scrollView.contentView.bounds.minX
    }

    private func pickerContentContainer(in panel: NSPanel) -> NSView? {
        if #available(macOS 26.0, *), let glassView = glassEffectView(in: panel) {
            return glassView.contentView ?? glassView
        }
        guard let surfaceView = surfaceView(in: panel) else { return panel.contentView }
        return surfaceView
    }

    private func installHostingView(_ hostingView: NSView, in panel: NSPanel, fallbackContainer: NSView) {
        if #available(macOS 26.0, *), let glassView = glassEffectView(in: panel) {
            hostingView.frame = glassView.bounds
            glassView.contentView = hostingView
            return
        }
        fallbackContainer.addSubview(hostingView)
    }

    @available(macOS 26.0, *)
    private func glassEffectView(in panel: NSPanel) -> NSGlassEffectView? {
        panel.contentView.flatMap { glassEffectView(in: $0) }
    }

    @available(macOS 26.0, *)
    private func glassEffectView(in root: NSView) -> NSGlassEffectView? {
        firstDescendant(of: NSGlassEffectView.self, in: root)
    }

    private var pickerScale: CGFloat {
        PickerMetrics.clampedScale(CGFloat(appState.pickerScale))
    }

    private func panelSurfaceFrame(in bounds: NSRect) -> NSRect {
        bounds
    }

    private func firstDescendant<T: NSView>(of _: T.Type, in root: NSView) -> T? {
        firstDescendant(in: root, matching: { $0 is T }) as? T
    }

    private func firstDescendant(in root: NSView, matching matches: (NSView) -> Bool) -> NSView? {
        if matches(root) { return root }
        for subview in root.subviews {
            if matches(subview) { return subview }
            if let nested = firstDescendant(in: subview, matching: matches) {
                return nested
            }
        }
        return nil
    }

    private func resizePanelIfNeeded(_ panel: NSPanel, to targetSize: NSSize) {
        if panel.frame.size != targetSize {
            panel.setContentSize(targetSize)
        }
        if let contentView = panel.contentView {
            contentView.frame = NSRect(origin: .zero, size: targetSize)
            if let surfaceView = surfaceView(in: panel) {
                applyPanelSurfaceAppearance(to: surfaceView)
                layoutPanelSurfaceContent(surfaceView)
            }
            if let visualEffect = materialView(in: panel) {
                applyVisualEffectFallbackAppearance(to: visualEffect)
            }
        }
    }

    private func layoutPanelSurfaceContent(_ surfaceView: NSView) {
        if #available(macOS 26.0, *), let glassView = glassEffectView(in: surfaceView) {
            glassView.frame = surfaceView.bounds
            glassView.contentView?.frame = glassView.bounds
            return
        }

        for subview in surfaceView.subviews {
            subview.frame = surfaceView.bounds
        }
    }

    private func screenNearCursor() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation

        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens[0]
    }

    private func positionPanel(_ panel: NSPanel, on screen: NSScreen) {
        if appState.isManualPickerPresentation {
            panel.setFrameOrigin(PickerPanelPositioning.centeredOrigin(
                panelSize: panel.frame.size,
                visibleFrame: screen.visibleFrame
            ))
            return
        }

        positionNearCursor(panel, on: screen)
    }

    private func positionNearCursor(_ panel: NSPanel, on screen: NSScreen) {
        panel.setFrameOrigin(PickerPanelPositioning.nearCursorOrigin(
            mouseLocation: NSEvent.mouseLocation,
            panelSize: panel.frame.size,
            visibleFrame: screen.visibleFrame,
            scale: pickerScale
        ))
    }

    private func itemCountForPanelSizing() -> Int {
        let snapshotCount = appState.pickerItemsSnapshot.count
        return snapshotCount == 0 ? estimatedPickerItemCount() : snapshotCount
    }
}

// MARK: - NSWindowDelegate

extension PickerWindowController: NSWindowDelegate {
    nonisolated func windowDidBecomeKey(_: Notification) {
        Task { @MainActor [weak self] in
            self?.refreshPanelAppearance()
        }
    }

    nonisolated func windowDidBecomeMain(_: Notification) {
        Task { @MainActor [weak self] in
            self?.refreshPanelAppearance()
        }
    }

    nonisolated func windowDidResignKey(_: Notification) {
        let observedSessionID = MainActor.assumeIsolated { keyedSessionID }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.refreshPanelAppearance()
            guard !self.isClosing,
                  self.appState.isPickerVisible,
                  self.panel?.isVisible == true
            else { return }

            let pointerInside = self.panel.map { $0.frame.contains(NSEvent.mouseLocation) } ?? false
            switch PickerPanelInteractionPolicy.keyResignAction(
                requiresKeyboardFocus: self.appState.pickerInvocationSource.requiresKeyboardFocus,
                isInDismissGracePeriod: self.isInDismissGracePeriod,
                isPointerInsidePanel: pointerInside,
                isPanelKey: self.panel?.isKeyWindow == true,
                observedSessionID: observedSessionID,
                activeSessionID: self.activeSessionID
            ) {
            case .ignore:
                break
            case .refocus:
                if let panel = self.panel {
                    #if DEV_BUILD
                        self.traceLifecycle("keyResign.refocus")
                    #endif
                    panel.orderFrontRegardless()
                    self.focusPanel(panel)
                }
            case .dismiss:
                self.close()
            }
        }
    }
}
