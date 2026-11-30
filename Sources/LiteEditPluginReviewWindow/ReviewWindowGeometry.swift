import AppKit

package enum ReviewWindowGeometry {
    package static let initialSize = NSSize(width: 620, height: 420)
    package static let minimumSize = NSSize(width: 360, height: 240)

    package static func minimum(in visibleFrame: NSRect) -> NSSize {
        NSSize(width: min(minimumSize.width, visibleFrame.width), height: min(minimumSize.height, visibleFrame.height))
    }

    package static func screenIndex(for anchor: NSRect, screens: [NSRect]) -> Int? {
        let center = NSPoint(x: anchor.midX, y: anchor.midY)
        if let index = screens.firstIndex(where: { $0.contains(center) }) { return index }
        var closest: Int?
        var best = CGFloat.infinity
        for (index, frame) in screens.enumerated() {
            let dx = max(frame.minX - center.x, center.x - frame.maxX, 0)
            let dy = max(frame.minY - center.y, center.y - frame.maxY, 0)
            let distance = dx * dx + dy * dy
            if distance < best { closest = index; best = distance }
        }
        return closest
    }

    package static func placement(anchor: NSRect, visibleFrame: NSRect, size: NSSize = initialSize) -> NSRect {
        let width = min(size.width, visibleFrame.width)
        let height = min(size.height, visibleFrame.height)
        let right = anchor.maxX + 12
        let left = anchor.minX - width - 12
        let x = right + width <= visibleFrame.maxX ? right : (left >= visibleFrame.minX ? left : anchor.midX - width / 2)
        return clamp(NSRect(x: x, y: anchor.maxY - 16 - height, width: width, height: height), to: visibleFrame)
    }

    package static func clamp(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        let width = min(frame.width, visibleFrame.width)
        let height = min(frame.height, visibleFrame.height)
        return NSRect(x: min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width),
                      y: min(max(frame.minY, visibleFrame.minY), visibleFrame.maxY - height),
                      width: width, height: height)
    }
}
