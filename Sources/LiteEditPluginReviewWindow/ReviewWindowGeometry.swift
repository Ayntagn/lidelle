import AppKit
import LiteEditWorkspaceUI

package enum ReviewWindowGeometry {
    package static let initialSize = NSSize(width: 620, height: 420)
    package static let minimumSize = NSSize(width: 360, height: 240)

    package static func minimum(in visibleFrame: NSRect) -> NSSize {
        NSSize(width: min(minimumSize.width, visibleFrame.width), height: min(minimumSize.height, visibleFrame.height))
    }

    package static func screenIndex(for anchor: NSRect, screens: [NSRect]) -> Int? {
        FloatingPanelGeometry.screenIndex(for: anchor, screens: screens)
    }

    package static func placement(anchor: NSRect, visibleFrame: NSRect, size: NSSize = initialSize) -> NSRect {
        let width = min(size.width, visibleFrame.width)
        let height = min(size.height, visibleFrame.height)
        let right = anchor.maxX + 12
        let left = anchor.minX - width - 12
        let x = right + width <= visibleFrame.maxX ? right : (left >= visibleFrame.minX ? left : anchor.midX - width / 2)
        return FloatingPanelGeometry.clamp(NSRect(x: x, y: anchor.maxY - 16 - height, width: width, height: height),
                                           to: visibleFrame)
    }
}
