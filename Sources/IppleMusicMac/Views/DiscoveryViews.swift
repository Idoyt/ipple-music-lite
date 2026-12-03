import AppKit
import MusicCore

enum DiscoveryPage {
    case playlist(DiscoveryItem)
    case daily([SourceTrack])
    case chart(DiscoveryItem, returnToCharts: Bool = false)
    case charts

    var previous: DiscoveryPage? {
        if case .chart(_, returnToCharts: true) = self { return .charts }
        return nil
    }

    var transitionID: String {
        switch self {
        case .playlist(let item): "playlist:" + item.id
        case .daily: "daily"
        case .chart(let item, _): "chart:" + item.id
        case .charts: "charts"
        }
    }
}

@MainActor
enum DiscoveryScrollRouter {
    enum AxisLock: Equatable {
        case none
        case horizontal(ObjectIdentifier)
        case vertical
    }

    static weak var activeScrollView: NSScrollView?
    static var isActive = false
    static var isVerticalScrollingActive = false
    private(set) static var axisLock: AxisLock = .none
    private static var lastHorizontalEventTime: CFTimeInterval = 0
    private static var scrollEndHandlers: [ObjectIdentifier: () -> Void] = [:]

    static func registerScrollEndHandler(for object: AnyObject, handler: @escaping () -> Void) {
        scrollEndHandlers[ObjectIdentifier(object)] = handler
    }

    static func unregisterScrollEndHandler(for object: AnyObject) {
        let id = ObjectIdentifier(object)
        scrollEndHandlers.removeValue(forKey: id)
        if axisLock == .horizontal(id) { axisLock = .none }
    }

    static func notifyVerticalScrollEnded() {
        isVerticalScrollingActive = false
        if axisLock == .vertical { axisLock = .none }
        for handler in Array(scrollEndHandlers.values) {
            handler()
        }
    }

    static func lockHorizontal(for object: AnyObject) {
        axisLock = .horizontal(ObjectIdentifier(object))
        lastHorizontalEventTime = CACurrentMediaTime()
    }

    static func unlockHorizontal(for object: AnyObject) {
        if axisLock == .horizontal(ObjectIdentifier(object)) {
            axisLock = .none
        }
    }

    static func lockVertical() {
        axisLock = .vertical
    }

    static func isLockedHorizontally(to object: AnyObject) -> Bool {
        axisLock == .horizontal(ObjectIdentifier(object))
    }

    static func resetAxisLockIfGestureBegan(_ event: NSEvent) {
        if event.phase.contains(.mayBegin) || event.phase.contains(.began) {
            axisLock = .none
        } else if !event.hasPreciseScrollingDeltas, event.phase.isEmpty, event.momentumPhase.isEmpty {
            axisLock = .none
        } else if case .horizontal = axisLock,
                  event.phase.isEmpty, event.momentumPhase.isEmpty,
                  CACurrentMediaTime() - lastHorizontalEventTime > 0.15
        {
            axisLock = .none
        }
    }

    static func shouldRouteVertically(_ event: NSEvent) -> Bool {
        resetAxisLockIfGestureBegan(event)

        switch axisLock {
        case .horizontal:
            lastHorizontalEventTime = CACurrentMediaTime()
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                axisLock = .none
            }
            return false
        case .vertical:
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                axisLock = .none
            }
            return true
        case .none:
            break
        }

        let absX = abs(event.scrollingDeltaX)
        let absY = abs(event.scrollingDeltaY)
        // Never hijack zero-delta gesture start (.mayBegin/.began); let the shelf under the cursor see it.
        if absX == 0 && absY == 0 { return false }

        // Favor horizontal cleanly when horizontal component dominates so trackpad swipes never snag vertically.
        if absX > absY * 0.85 {
            return false
        }

        axisLock = .vertical
        return true
    }

    static func targetVerticalScrollView(
        in window: NSWindow?,
        atPointInSuperview point: NSPoint,
        from hostView: NSView
    ) -> NSScrollView? {
        guard isActive,
            let window,
            window.attachedSheet == nil,
            let superview = hostView.superview,
            let scrollView = activeScrollView,
            scrollView.window === window,
            !scrollView.isHiddenOrHasHiddenAncestor
        else { return nil }
        let localPoint = scrollView.convert(point, from: superview)
        guard scrollView.bounds.contains(localPoint) else { return nil }
        return scrollView
    }
}
