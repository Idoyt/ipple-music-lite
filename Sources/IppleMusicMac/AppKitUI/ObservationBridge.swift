import AppKit
import Observation

/// Lightweight MainActor bridge from Swift `@Observable` models to native AppKit views/controllers.
/// Coalesces bursty mutations within the current runloop turn and automatically cancels on `deinit`.
@MainActor
final class ObservationSubscription {
    private var isCancelled = false
    private var isScheduled = false
    private var renderBlock: (() -> Void)?

    init(render: @escaping @MainActor () -> Void) {
        self.renderBlock = render
        trackAndRender()
    }

    func invalidate() {
        isCancelled = true
        renderBlock = nil
    }

    deinit {
        isCancelled = true
    }

    private func trackAndRender() {
        guard !isCancelled, let renderBlock else { return }
        withObservationTracking {
            renderBlock()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isCancelled, !self.isScheduled else { return }
                self.isScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isCancelled else { return }
                    self.isScheduled = false
                    self.trackAndRender()
                }
            }
        }
    }
}

/// Shared accessibility display flags for AppKit views (replaces SwiftUI accessibility environment values).
@MainActor
enum AppKitAccessibility {
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static var reduceTransparency: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }
}
