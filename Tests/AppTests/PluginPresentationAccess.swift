@testable import LiteEditApp
import LiteEditPluginMediaPreview

extension WindowCoordinator {
    var activeMediaPreview: MediaPreviewController? { focusedPane.mediaPreview as? MediaPreviewController }
}
