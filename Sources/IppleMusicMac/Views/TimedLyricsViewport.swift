import AppKit
import MusicCore
import QuartzCore
import SwiftUI

struct TimedLyricsViewport: NSViewRepresentable {
    let cues: [LyricCue]
    let activeRow: Int?
    let position: Double
    let isPlaying: Bool
    let clock: (@MainActor () -> Double)?
    let canSeek: Bool
    let centered: Bool
    let following: Bool
    let isPresented: Bool
    let onManualScroll: () -> Void
    let onSeek: (Double) -> Void
    var onBackgroundClick: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> TimedLyricScrollView { TimedLyricScrollView() }

    func updateNSView(_ view: TimedLyricScrollView, context: Context) {
        let appearance: NSAppearance.Name = colorScheme == .dark ? .darkAqua : .aqua
        if view.appearance?.name != appearance { view.appearance = NSAppearance(named: appearance) }
        view.configure(self, animated: !reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TimedLyricScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    static func dismantleNSView(_ view: TimedLyricScrollView, coordinator: ()) {
        view.stopFollowingAnimation()
    }
}

final class TimedLyricScrollView: NSScrollView {
    private struct RowFrame {
        let frame: CGRect
        let originalHeight: CGFloat
    }

    private struct CompositorFollow {
        let start: CGFloat
        let target: CGFloat
        let startedAt: CFTimeInterval
        let duration: CFTimeInterval
    }

    private static let compositorFollowKey = "doc-lyric-follow"
    private static let maxCachedRows = 96

    private let document = LyricDocument()
    private let fade = CAGradientLayer()
    private var configuration: TimedLyricsViewport?
    private var metrics: [RowFrame] = []
    private var visibleRows: [Int: NativeLyricRow] = [:]
    private var rowCache: [Int: NativeLyricRow] = [:]
    private var rowCacheOrder: [Int] = []
    private var measuredSize: CGSize = .zero
    private var settingOffset = false
    private var canAnimate = false
    private var manual = false
    private var preparedRowsRect = CGRect.zero
    private let scrollDriver = LyricScrollDriver()
    private var compositorFollow: CompositorFollow?
    private var backgroundClickOrigin: NSPoint?
    private var cursorTrackingArea: NSTrackingArea?
    private var pointingCursorActive = false

    // The override only interrupts following; AppKit still handles precision and momentum events.
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = false
        verticalScrollElasticity = .none
        wantsLayer = true
        document.wantsLayer = true
        documentView = document
        document.prepareRows = { [weak self] rect in
            guard let self else { return }
            let nearby = contentView.bounds.insetBy(dx: 0, dy: -measuredSize.height)
            prepareRows(in: rect.intersection(nearby))
        }
        contentView.wantsLayer = true
        contentView.postsBoundsChangedNotifications = true
        layer?.mask = fade
        fade.colors = [CGColor.clear, CGColor.black, CGColor.black, CGColor.clear]
        fade.locations = [0, 0.05, 0.94, 1]
        setAccessibilityIdentifier("player-details.lyrics")
        NotificationCenter.default.addObserver(
            self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { nil }

    var displayedOffset: CGFloat {
        if let layer = document.layer, layer.animation(forKey: Self.compositorFollowKey) != nil,
           let presentation = layer.presentation()
        {
            return contentView.bounds.minY - presentation.transform.m42
        }
        if let follow = compositorFollow {
            let elapsed = CACurrentMediaTime() - follow.startedAt
            if elapsed >= 0, elapsed < follow.duration {
                let omega = 11.5
                let progress = CGFloat(1 - (1 + omega * elapsed) * exp(-omega * elapsed))
                return follow.start + (follow.target - follow.start) * min(1, max(0, progress))
            }
        }
        return contentView.bounds.minY
    }

    private var isFollowingAnimated: Bool {
        if scrollDriver.isAnimating || document.layer?.animation(forKey: Self.compositorFollowKey) != nil {
            return true
        }
        if let follow = compositorFollow {
            return CACurrentMediaTime() - follow.startedAt < follow.duration
        }
        return false
    }

    func configure(_ next: TimedLyricsViewport, animated: Bool) {
        let previous = configuration
        configuration = next
        canAnimate = animated
        let resumes = manual && next.following && previous?.following == false
        if !next.following {
            stopFollowingAnimation(snapToDisplayed: true)
            manual = true
        }
        if next.following, previous?.following == false { manual = false }
        if previous?.cues != next.cues || previous?.centered != next.centered {
            measuredSize = .zero
            preparedRowsRect = .zero
            for row in visibleRows.values { row.removeFromSuperview() }
            visibleRows.removeAll()
            rowCache.removeAll()
            rowCacheOrder.removeAll()
        }
        if layoutRowsIfNeeded() { return }

        let changedPresentation = previous?.isPresented != next.isPresented
        let needsImmediatePosition = !animated && isFollowingAnimated
        if !manual, resumes || previous?.activeRow != next.activeRow || changedPresentation || needsImmediatePosition {
            let visibleMotion = animated && next.isPresented && previous?.isPresented == true
            center(
                next.activeRow ?? 0,
                animated: visibleMotion && (resumes || next.isPlaying),
                allowCompositor: !resumes
            )
        }
        if previous?.canSeek != next.canSeek {
            for (index, row) in visibleRows { update(row, at: index) }
            if !next.canSeek { setPointingCursor(false) }
        } else {
            if let old = previous?.activeRow, old != next.activeRow, let row = visibleRows[old] {
                update(row, at: old)
            }
            if let active = next.activeRow, let row = visibleRows[active] { update(row, at: active) }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        CATransaction.commit()
        _ = layoutRowsIfNeeded()
    }

    @discardableResult private func layoutRowsIfNeeded() -> Bool {
        let size = contentView.bounds.size
        guard let configuration, size.width > 0, size.height > 0, size != measuredSize else { return false }
        let widthChanged = abs(size.width - measuredSize.width) > 0.25
        let previousOffset = displayedOffset
        measuredSize = size
        preparedRowsRect = .zero
        if widthChanged {
            rowCache.removeAll()
            rowCacheOrder.removeAll()
        }
        stopFollowingAnimation()
        let horizontal = configuration.centered ? 82.0 : 18.0
        let width = max(1, size.width - horizontal * 2)
        let originalStyle = lyricTextAttributes(size: 20, translation: false, centered: configuration.centered)
        let translationStyle = lyricTextAttributes(size: 18, translation: true, centered: configuration.centered)
        var y = size.height / 2
        metrics = configuration.cues.map { cue in
            let original = cue.words.isEmpty ? cue.text : cue.words.map(\.text).joined()
            let originalHeight = textHeight(original, attributes: originalStyle, width: width) + 4
            let translationHeight =
                cue.translation.map {
                    textHeight($0, attributes: translationStyle, width: width) + 6
                } ?? 0
            let height = originalHeight + translationHeight + 20
            let frame = CGRect(x: horizontal, y: y, width: width, height: height)
            y += height + 6
            return RowFrame(frame: frame, originalHeight: originalHeight)
        }
        settingOffset = true
        document.frame.size = CGSize(width: size.width, height: y + size.height / 2)
        settingOffset = false
        if manual {
            move(to: previousOffset, animated: false)
        } else {
            center(configuration.activeRow ?? 0, animated: false)
        }
        return true
    }

    private func textHeight(_ text: String, attributes: [NSAttributedString.Key: Any], width: CGFloat) -> CGFloat {
        ceil(
            (text as NSString).boundingRect(
                with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes
            ).height)
    }

    private func center(_ row: Int, animated: Bool, allowCompositor: Bool = true) {
        guard metrics.indices.contains(row) else { return }
        move(to: metrics[row].frame.midY - measuredSize.height / 2, animated: animated, allowCompositor: allowCompositor)
    }

    private func move(to offset: CGFloat, animated: Bool, allowCompositor: Bool = true) {
        let start = displayedOffset
        let target = min(max(offset, 0), max(0, document.frame.height - measuredSize.height))
        guard animated, window != nil, abs(target - start) > 0.5 else {
            stopFollowingAnimation()
            setOffset(target)
            return
        }
        // Short cue-to-cue advances animate on the GPU compositor with zero main-thread display-link ticks.
        if allowCompositor, abs(target - start) <= 240, let docLayer = document.layer {
            stopFollowingAnimation()
            let span = CGRect(
                x: 0,
                y: min(start, target),
                width: measuredSize.width,
                height: abs(target - start) + measuredSize.height
            )
            prepareRows(in: span)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            setOffset(target, prepare: false)
            CATransaction.commit()
            let spring = CASpringAnimation(keyPath: "transform.translation.y")
            spring.fromValue = target - start
            spring.toValue = CGFloat(0)
            spring.mass = 1
            spring.stiffness = 132
            spring.damping = 23
            spring.initialVelocity = 0
            let duration = min(0.75, spring.settlingDuration)
            spring.duration = duration
            spring.isRemovedOnCompletion = true
            compositorFollow = CompositorFollow(
                start: start, target: target, startedAt: CACurrentMediaTime(), duration: duration
            )
            docLayer.add(spring, forKey: Self.compositorFollowKey)
            return
        }
        stopFollowingAnimation()
        scrollDriver.animate(in: self, from: start, to: target) { [weak self] y in
            guard let self else { return false }
            guard self.window != nil, !self.manual, self.configuration?.isPresented == true else { return false }
            self.setOffset(y)
            return true
        }
    }

    func stopFollowingAnimation(snapToDisplayed: Bool = false) {
        let wasCompositorAnimating =
            document.layer?.animation(forKey: Self.compositorFollowKey) != nil
            || (compositorFollow.map { CACurrentMediaTime() - $0.startedAt < $0.duration } ?? false)
        let liveOffset = snapToDisplayed && wasCompositorAnimating ? displayedOffset : nil
        document.layer?.removeAnimation(forKey: Self.compositorFollowKey)
        compositorFollow = nil
        scrollDriver.cancel()
        if let liveOffset {
            setOffset(liveOffset)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopFollowingAnimation()
            setPointingCursor(false)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea { removeTrackingArea(cursorTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard configuration?.canSeek == true else {
            setPointingCursor(false)
            return
        }
        let docPoint = document.convert(event.locationInWindow, from: nil)
        let overText = visibleRows.values.contains { row in
            row.frame.contains(docPoint) && row.containsText(at: row.convert(docPoint, from: document))
        }
        setPointingCursor(overText)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setPointingCursor(false)
    }

    private func setPointingCursor(_ pointing: Bool) {
        guard pointingCursorActive != pointing else { return }
        pointingCursorActive = pointing
        if pointing {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func setOffset(_ y: CGFloat, prepare: Bool = true) {
        settingOffset = true
        let posted = contentView.postsBoundsChangedNotifications
        contentView.postsBoundsChangedNotifications = false
        contentView.scroll(to: .init(x: 0, y: y))
        contentView.postsBoundsChangedNotifications = posted
        settingOffset = false
        if prepare {
            prepareRows(in: contentView.bounds)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaY != 0 { interruptFollowing() }
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        backgroundClickOrigin = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let origin = backgroundClickOrigin else { return }
        backgroundClickOrigin = nil
        let point = convert(event.locationInWindow, from: nil)
        if hypot(point.x - origin.x, point.y - origin.y) <= 6 {
            configuration?.onBackgroundClick?()
        }
    }

    private func interruptFollowing() {
        stopFollowingAnimation(snapToDisplayed: true)
        guard !manual else { return }
        manual = true
        configuration?.onManualScroll()
    }

    @objc private func boundsChanged() {
        guard !settingOffset, !metrics.isEmpty, contentView.bounds.size == measuredSize else { return }
        interruptFollowing()
        prepareRows(in: contentView.bounds)
    }

    private func prepareRows(in requested: CGRect) {
        guard !settingOffset, !metrics.isEmpty, measuredSize.height > 0 else { return }
        // Bound AppKit's speculative overdraw strictly around the viewport so fast scrolls
        // never instantiate 40+ rows in a single frame, while caching scrolled-out rows for reuse.
        let viewport = contentView.bounds
        let margin = manual ? min(measuredSize.height * 0.65, 420) : min(measuredSize.height * 0.45, 240)
        let allowed = viewport.insetBy(dx: 0, dy: -margin).intersection(document.bounds)
        let required = requested.intersection(allowed)
        guard !required.isNull, !required.isEmpty else { return }
        if preparedRowsRect.contains(required) {
            if document.preparedContentRect != preparedRowsRect {
                document.preparedContentRect = preparedRowsRect
            }
            return
        }
        let coverage = allowed.union(required).intersection(document.bounds)
        let minY = coverage.minY
        let maxY = coverage.maxY
        var lower = 0
        var upper = metrics.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if metrics[middle].frame.maxY < minY { lower = middle + 1 } else { upper = middle }
        }
        let visible = (lower..<metrics.count).prefix { metrics[$0].frame.minY <= maxY }
        let previous = Set(visibleRows.keys)
        for index in Array(visibleRows.keys) where !visible.contains(index) {
            if let removed = visibleRows.removeValue(forKey: index) {
                removed.removeFromSuperview()
                cacheRow(removed, for: index)
            }
        }
        for index in visible {
            let metric = metrics[index]
            if let row = visibleRows[index] {
                row.place(in: metric.frame, originalHeight: metric.originalHeight)
                continue
            }
            let row: NativeLyricRow
            if let cached = takeCachedRow(for: index) {
                row = cached
            } else {
                guard let cue = configuration?.cues[index] else { continue }
                row = NativeLyricRow(cue: cue)
            }
            row.place(in: metric.frame, originalHeight: metric.originalHeight)
            update(row, at: index)
            document.addSubview(row)
            visibleRows[index] = row
        }
        if previous != Set(visibleRows.keys) {
            document.setAccessibilityChildren(visible.compactMap { visibleRows[$0] })
        }
        preparedRowsRect = coverage
        if document.preparedContentRect != coverage {
            document.preparedContentRect = coverage
        }
    }

    private func cacheRow(_ row: NativeLyricRow, for index: Int) {
        if rowCache[index] != nil {
            rowCacheOrder.removeAll { $0 == index }
        }
        rowCache[index] = row
        rowCacheOrder.append(index)
        if rowCacheOrder.count > Self.maxCachedRows {
            let evicted = rowCacheOrder.removeFirst()
            rowCache.removeValue(forKey: evicted)
        }
    }

    private func takeCachedRow(for index: Int) -> NativeLyricRow? {
        guard let row = rowCache.removeValue(forKey: index) else { return nil }
        rowCacheOrder.removeAll { $0 == index }
        return row
    }

    private func update(_ row: NativeLyricRow, at index: Int) {
        guard let configuration else { return }
        let active = index == configuration.activeRow
        let cues = configuration.cues
        let endTime = cues.indices.contains(index + 1) ? cues[index + 1].time : .infinity
        row.update(
            active: active, position: active ? configuration.position : cues[index].time.nextDown, endTime: endTime,
            playing: active && configuration.isPlaying,
            clock: active && configuration.isPlaying ? configuration.clock : nil,
            canSeek: configuration.canSeek, centered: configuration.centered
        ) { [weak self] time in
            guard let self else { return }
            manual = false
            center(index, animated: canAnimate)
            configuration.onSeek(time)
        }
    }
}

/// Drives lyric scrolling with a VSync-locked critically damped spring (60Hz/120Hz ProMotion),
/// falling back to a high-rate timer only in headless windows where display links do not tick.
@MainActor
private final class LyricScrollDriver: NSObject {
    private var displayLink: CADisplayLink?
    private var fallbackWatchdog: Timer?
    private var fallbackTimer: Timer?
    private var apply: ((CGFloat) -> Bool)?
    private var current: CGFloat = 0
    private var target: CGFloat = 0
    private var velocity: CGFloat = 0
    private var frequency: CGFloat = 11.5
    private var startedAt: TimeInterval = 0
    private var lastTickAt: TimeInterval = 0
    private var receivedDisplayLinkFrame = false

    var isAnimating: Bool { displayLink != nil || fallbackTimer != nil }

    func animate(in view: NSView, from start: CGFloat, to destination: CGFloat, apply: @escaping (CGFloat) -> Bool) {
        let wasAnimating = isAnimating
        let previousDirection = target - current
        let newDirection = destination - start
        let preservedVelocity = wasAnimating && previousDirection * newDirection > 0 ? velocity : 0
        cancel(resetVelocity: false)

        current = start
        target = destination
        velocity = preservedVelocity
        let distance = abs(destination - start)
        let longBlend = min(1, max(0, (distance - 160) / 800))
        frequency = 11.5 + longBlend * 6.0
        startedAt = ProcessInfo.processInfo.systemUptime
        lastTickAt = startedAt
        receivedDisplayLinkFrame = false
        self.apply = apply

        let link = view.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link

        let watchdog = Timer(timeInterval: 0.035, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.startFallbackIfNeeded() }
        }
        fallbackWatchdog = watchdog
        RunLoop.main.add(watchdog, forMode: .common)
    }

    func cancel(resetVelocity: Bool = true) {
        displayLink?.invalidate()
        displayLink = nil
        fallbackWatchdog?.invalidate()
        fallbackWatchdog = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        apply = nil
        if resetVelocity { velocity = 0 }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        if !receivedDisplayLinkFrame {
            receivedDisplayLinkFrame = true
            fallbackWatchdog?.invalidate()
            fallbackWatchdog = nil
            fallbackTimer?.invalidate()
            fallbackTimer = nil
        }
        step(now: ProcessInfo.processInfo.systemUptime)
    }

    private func startFallbackIfNeeded() {
        guard !receivedDisplayLinkFrame, isAnimating, fallbackTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.step(now: ProcessInfo.processInfo.systemUptime)
            }
        }
        fallbackTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func step(now: TimeInterval) {
        guard let apply else { cancel(); return }
        let dt = CGFloat(min(0.05, max(0, now - lastTickAt)))
        lastTickAt = now
        guard dt > 0 else { return }

        let displacement = current - target
        let adjustment = (velocity + frequency * displacement) * dt
        let decay = exp(-frequency * dt)
        current = target + (displacement + adjustment) * decay
        velocity = (velocity - frequency * adjustment) * decay

        let finished = (abs(current - target) < 0.45 && abs(velocity) < 4) || (now - startedAt > 0.95)
        let output = finished ? target : current
        guard apply(output) else { cancel(); return }
        if finished { cancel() }
    }

    deinit {
        MainActor.assumeIsolated { cancel() }
    }
}

private func lyricTextAttributes(size: CGFloat, translation: Bool, centered: Bool) -> [NSAttributedString.Key: Any] {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = centered ? .center : .left
    paragraph.lineSpacing = translation ? 4 : 6
    paragraph.lineBreakMode = .byWordWrapping
    return [
        .font: NSFont.systemFont(ofSize: size, weight: translation ? .medium : .semibold),
        .paragraphStyle: paragraph,
        .foregroundColor: NSColor.labelColor,
    ]
}

private final class NativeLyricRow: NSView {
    let cue: LyricCue
    private let wordLine: WordLyricsView?
    private let originalLabel: NativeLyricLabel?
    private let translation: NativeLyricLabel?

    init(cue: LyricCue) {
        self.cue = cue
        wordLine = cue.words.isEmpty ? nil : WordLyricsView()
        originalLabel = cue.words.isEmpty ? NativeLyricLabel(text: cue.text, translation: false) : nil
        translation = cue.translation.map { NativeLyricLabel(text: $0, translation: true) }
        super.init(frame: .zero)
        let identifier = "player-details.lyric.\(cue.id)"
        setAccessibilityIdentifier(identifier)
        if wordLine != nil {
            setAccessibilityElement(true)
            setAccessibilityRole(.group)
        }
        translation?.setAccessibilityIdentifier(identifier + ".translation")
        originalLabel?.setAccessibilityIdentifier(identifier)
        originalLabel?.toolTip = "跳转到 \(durationText(max(cue.time, 0)))"
        let content: [NSView?] = [wordLine, originalLabel, translation]
        for subview in content.compactMap({ $0 }) { addSubview(subview) }
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for subview in subviews.reversed() {
            if let hit = subview.hitTest(local) { return hit }
        }
        return nil
    }

    func containsText(at localPoint: NSPoint) -> Bool {
        if let wordLine, wordLine.frame.contains(localPoint),
           wordLine.containsText(at: wordLine.convert(localPoint, from: self))
        {
            return true
        }
        if let originalLabel, originalLabel.frame.contains(localPoint),
           originalLabel.containsText(at: originalLabel.convert(localPoint, from: self))
        {
            return true
        }
        if let translation, translation.frame.contains(localPoint),
           translation.containsText(at: translation.convert(localPoint, from: self))
        {
            return true
        }
        return false
    }

    func place(in frame: CGRect, originalHeight: CGFloat) {
        let height = wordLine?.frame.height ?? originalLabel?.frame.height
        guard self.frame != frame || height != originalHeight else { return }
        self.frame = frame
        let head = CGRect(x: 0, y: 10, width: frame.width, height: originalHeight)
        wordLine?.frame = head
        originalLabel?.frame = head
        translation?.frame = CGRect(
            x: 0, y: head.maxY + 6, width: frame.width, height: frame.height - originalHeight - 26)
    }

    func update(
        active: Bool, position: Double, endTime: Double, playing: Bool, clock: (@MainActor () -> Double)?,
        canSeek: Bool, centered: Bool, onSeek: @escaping (Double) -> Void
    ) {
        wordLine?.configure(
            cue: cue, endTime: endTime, position: position, isPlaying: playing, clock: clock, canSeek: canSeek,
            centered: centered, onSeek: onSeek)
        let time = max(cue.time, 0)
        originalLabel?.configure(centered: centered, active: active, canSeek: canSeek) { onSeek(time) }
        translation?.configure(centered: centered, active: false, canSeek: canSeek) { onSeek(time) }
    }
}

private final class LyricDocument: NSView {
    var prepareRows: ((CGRect) -> Void)?
    override var isFlipped: Bool { true }

    override func prepareContent(in rect: NSRect) {
        super.prepareContent(in: rect)
        prepareRows?(rect)
    }
}

private final class NativeLyricLabel: NSView {
    private let text: String
    private let translation: Bool
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
    private let baseInk = CALayer()
    private let accentInk = CALayer()
    private let glyphMask = CALayer()
    private var centered = true
    private var active = false
    private var canSeek = false
    private var action: (() -> Void)?
    private var layoutWidth: CGFloat = 0
    private var layoutCentered: Bool?
    private var rasterizedScale: CGFloat = 0
    private var rasterizedAppearance: NSAppearance.Name?
    private var textLineRects: [NSRect] = []

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    init(text: String, translation: Bool) {
        self.text = text
        self.translation = translation
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(baseInk)
        layer?.addSublayer(accentInk)
        accentInk.isHidden = true
        accentInk.mask = glyphMask
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsChanged), name: NSColor.systemColorsDidChangeNotification, object: nil
        )
    }

    @objc private func systemColorsChanged() { invalidateInk() }

    required init?(coder: NSCoder) { nil }

    func configure(centered: Bool, active: Bool, canSeek: Bool, action: @escaping () -> Void) {
        let alignmentChanged = self.centered != centered
        let activeChanged = self.active != active
        if self.canSeek != canSeek || alignmentChanged {
            setAccessibilityEnabled(canSeek)
        }
        self.centered = centered
        self.active = active
        self.canSeek = canSeek
        self.action = action
        if alignmentChanged {
            layoutCentered = nil
            invalidateInk()
        } else if activeChanged {
            needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        updateTextLayout(width: bounds.width)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let window, rasterizedScale != 0, window.backingScaleFactor != rasterizedScale else { return }
        invalidateInk()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard window != nil, let rasterizedAppearance else { return }
        let match = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        if match != rasterizedAppearance { invalidateInk() }
    }

    private func invalidateInk() {
        baseInk.contents = nil
        glyphMask.contents = nil
        accentInk.isHidden = true
        needsDisplay = true
    }

    private func updateTextLayout(width: CGFloat) {
        let resolvedWidth = max(1, width)
        guard abs(layoutWidth - resolvedWidth) > 0.25 || layoutCentered != centered else { return }
        layoutWidth = resolvedWidth
        layoutCentered = centered
        invalidateInk()
        let attributes = lyricTextAttributes(size: translation ? 18 : 20, translation: translation, centered: centered)
        storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        container.containerSize = NSSize(width: resolvedWidth, height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        textLineRects = lyricTightLineRects(storage: storage, manager: manager, container: container)
    }

    private func rasterize(rect: NSRect) -> CGImage? {
        let scale = window?.backingScaleFactor ?? 2
        rasterizedScale = scale
        rasterizedAppearance = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        guard
            let context = CGContext(
                data: nil, width: max(1, Int(ceil(rect.width * scale))),
                height: max(1, Int(ceil(rect.height * scale))), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -rect.minX, y: rect.height)
        context.scaleBy(x: 1, y: -1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            manager.drawGlyphs(forGlyphRange: manager.glyphRange(for: container), at: .zero)
            NSGraphicsContext.restoreGraphicsState()
        }
        return context.makeImage()
    }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        updateTextLayout(width: bounds.width)
        guard bounds.width > 0, storage.length > 0 else { return }
        if baseInk.contents == nil {
            let used = manager.usedRect(for: container)
            let originX = max(0, min(bounds.width - 1, floor(used.minX - 4)))
            let maxX = min(bounds.width, max(originX + 1, ceil(used.maxX + 4)))
            let inkFrame = NSRect(
                x: originX, y: 0, width: ceil(maxX - originX), height: max(1, ceil(used.height) + 2))
            let localBounds = CGRect(origin: .zero, size: inkFrame.size)
            baseInk.frame = inkFrame
            accentInk.frame = inkFrame
            glyphMask.frame = localBounds
            baseInk.contents = rasterize(rect: inkFrame)
            accentInk.backgroundColor = NSColor.controlAccentColor.cgColor
        }
        baseInk.opacity = translation ? 0.48 : (centered ? 0.62 : 0.42)
        baseInk.isHidden = active
        accentInk.isHidden = !active
        glyphMask.contents = active ? baseInk.contents : nil
    }

    func containsText(at localPoint: NSPoint) -> Bool {
        updateTextLayout(width: bounds.width)
        return textLineRects.contains { $0.contains(localPoint) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else { return nil }
        let local = convert(point, from: superview)
        return containsText(at: local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard containsText(at: point) else {
            super.mouseDown(with: event)
            return
        }
        _ = accessibilityPerformPress()
    }

    override func accessibilityPerformPress() -> Bool {
        guard canSeek else { return false }
        action?()
        return true
    }
}
