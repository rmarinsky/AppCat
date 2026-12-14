import AppKit
import ApplicationServices

/// Reports window opens, closes and focus changes inside running apps. Workspace notifications only
/// cover app-level changes, so without this a new window waited for the next backstop poll.
@MainActor
final class WindowChangeObserver {
    private static let notifications = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
    ]

    private let onChange: @MainActor () -> Void
    private var observers: [pid_t: AXObserver] = [:]

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    /// Observes exactly the given processes: new ones are added, gone ones are dropped.
    func sync(pids: Set<pid_t>) {
        guard AXIsProcessTrusted() else { return }
        for pid in Set(observers.keys).subtracting(pids) {
            remove(pid)
        }
        for pid in pids.subtracting(observers.keys) {
            add(pid)
        }
    }

    func removeAll() {
        for pid in observers.keys {
            remove(pid)
        }
    }

    private func add(_ pid: pid_t) {
        var observer: AXObserver?
        guard AXObserverCreate(pid, windowChangeCallback, &observer) == .success, let observer else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.notifications {
            AXObserverAddNotification(observer, app, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        observers[pid] = observer
    }

    private func remove(_ pid: pid_t) {
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    fileprivate func handleChange() {
        onChange()
    }
}

private func windowChangeCallback(
    _: AXObserver,
    _: AXUIElement,
    _: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let observer = Unmanaged<WindowChangeObserver>.fromOpaque(refcon).takeUnretainedValue()
    // The run loop source is on the main run loop, so this already runs on the main thread.
    MainActor.assumeIsolated {
        observer.handleChange()
    }
}
