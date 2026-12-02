import SwiftUI

extension EnvironmentValues {
    // Only the first items near the toolbar need clearance. The page itself fills the window.
    @Entry var windowToolbarClearance: CGFloat = 0
}

enum WindowControlMetrics {
    // Match the glass capsule height of the native Favorites toolbar action group.
    static let toolbarButtonSide: CGFloat = 36
}
