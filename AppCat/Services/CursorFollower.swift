import ApplicationServices
import CoreGraphics
import Foundation

/// After a manual switch to an app on another screen, moves the mouse pointer to where the user
/// will work next: the text caret, else the focused element, else the middle of the focused
/// window. On the same screen the pointer stays where it is.
enum CursorFollower {
    /// Activation re-asserts the window after 0.15 s (see `WindowEnumerator.focusAndActivate`),
    /// so read focus after that has settled.
    private static let settleDelay: TimeInterval = 0.3
    private static let messagingTimeout: Float = 0.25

    static func moveToFocus(ofPID pid: pid_t) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + settleDelay) {
            guard AXIsProcessTrusted(), let point = focusPoint(pid: pid),
                  let pointer = CGEvent(source: nil)?.location,
                  isOnAnotherScreen(point, from: pointer, screens: activeScreens())
            else { return }
            CGWarpMouseCursorPosition(point)
            // Warping detaches the pointer from the mouse until this is called again.
            CGAssociateMouseAndMouseCursorPosition(1)
        }
    }

    static func isOnAnotherScreen(_ target: CGPoint, from pointer: CGPoint, screens: [CGRect]) -> Bool {
        guard let targetScreen = screens.first(where: { $0.contains(target) }),
              let pointerScreen = screens.first(where: { $0.contains(pointer) })
        else { return false }
        return targetScreen != pointerScreen
    }

    private static func activeScreens() -> [CGRect] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).map(CGDisplayBounds)
    }

    /// Global top-left coordinates, the space both AX frames and `CGWarpMouseCursorPosition` use.
    static func focusPoint(pid: pid_t) -> CGPoint? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeout)
        if let focused = element(app, kAXFocusedUIElementAttribute) {
            if let caret = caretFrame(of: focused) { return center(of: caret) }
            if let frame = frame(of: focused) { return center(of: frame) }
        }
        if let window = element(app, kAXFocusedWindowAttribute), let frame = frame(of: window) {
            return center(of: frame)
        }
        return nil
    }

    static func center(of rect: CGRect) -> CGPoint {
        CGPoint(x: rect.midX, y: rect.midY)
    }

    private static func caretFrame(of element: AXUIElement) -> CGRect? {
        var range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let range
        else { return nil }
        var bounds: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, range, &bounds
        ) == .success, let bounds, CFGetTypeID(bounds) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(bounds as! AXValue, .cgRect, &rect), rect.height > 0 else { return nil }
        return rect
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let position, let size
        else { return nil }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent),
              extent.width > 0, extent.height > 0
        else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }
}
