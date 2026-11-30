@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginAPI
@testable import LiteEditPluginProjectSearch
@testable import LiteEditPluginExplorer
@testable import LiteEditPluginSourceControl
@testable import LiteEditPluginLanguageSupport
import AppKit
@testable import LiteEditApp
import LiteEditCore
import XCTest

final class SidebarClippingTests: XCTestCase {
    @MainActor
    func testSidebarScrollViewsClipContentWithoutAutomaticInsets() {
        _ = NSApplication.shared
        let events = EventBus()
        let explorer = SidebarViewController(workspace: WorkspaceService(events: events))
        let outline = OutlineViewController()
        let sourceControl = SourceControlViewController()
        let inspector = InspectorViewController()
        let search = ProjectSearchViewController(documents: DocumentStore(events: events), applyBuffers: { _ in false },
                                                 openMatch: { _, _, _ in })

        let sidebars: [(NSViewController, Int)] = [
            (explorer, 1), (outline, 1), (sourceControl, 2), (CommitGraphViewController(), 1), (inspector, 2), (search, 1),
        ]
        for (controller, count) in sidebars {
            let name = String(describing: type(of: controller))
            let scrolls = scrollViews(in: controller.view)
            XCTAssertEqual(scrolls.count, count, name)
            for scroll in scrolls {
                XCTAssertTrue(scroll.clipsToBounds, name)
                XCTAssertTrue(scroll.contentView.clipsToBounds, name)
                XCTAssertFalse(scroll.automaticallyAdjustsContentInsets, name)
            }
        }
    }

    @MainActor
    private func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView { return [scroll] }
        return view.subviews.flatMap(scrollViews(in:))
    }
}
