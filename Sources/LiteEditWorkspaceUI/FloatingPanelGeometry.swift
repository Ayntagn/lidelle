import AppKit

package enum FloatingPanelGeometry {
    @MainActor
    package static func visibleFrame(for anchor: NSRect, fallback window: NSWindow? = nil) -> NSRect? {
        let screens = NSScreen.screens
        return screenIndex(for: anchor, screens: screens.map(\.frame)).map { screens[$0].visibleFrame }
            ?? window?.screen?.visibleFrame
    }

    package static func screenIndex(for anchor: NSRect, screens: [NSRect]) -> Int? {
        let point = NSPoint(x: anchor.midX, y: anchor.midY)
        if let index = screens.firstIndex(where: { $0.contains(point) }) { return index }
        return screens.indices.min { distance(from: point, to: screens[$0]) < distance(from: point, to: screens[$1]) }
    }

    private static func distance(from point: NSPoint, to frame: NSRect) -> CGFloat {
        let x = max(frame.minX - point.x, point.x - frame.maxX, 0)
        let y = max(frame.minY - point.y, point.y - frame.maxY, 0)
        return x * x + y * y
    }

    package static func clamp(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        let width = min(max(0, frame.size.width), visibleFrame.width)
        let height = min(max(0, frame.size.height), visibleFrame.height)
        return NSRect(x: min(max(frame.origin.x, visibleFrame.minX), visibleFrame.maxX - width),
                      y: min(max(frame.origin.y, visibleFrame.minY), visibleFrame.maxY - height),
                      width: width, height: height)
    }

    @MainActor
    package static func clamp(_ frame: NSRect, anchoredAt anchor: NSRect, fallback window: NSWindow) -> NSRect {
        visibleFrame(for: anchor, fallback: window).map { clamp(frame, to: $0) } ?? frame
    }
}
