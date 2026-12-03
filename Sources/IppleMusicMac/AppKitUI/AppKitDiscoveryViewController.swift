import AppKit
import MusicCore
import QuartzCore

// MARK: - Pure AppKit Discovery Card Shelf

struct AppKitDiscoveryShelfItem: Equatable {
    let id: String
    let title: String
    let subtitle: String
    let coverID: String?
}

/// Pure `CALayer` recycled card cell with `@2x` pre-rendered text and zero `NSTextField` re-rasterization.
final class AppKitShelfCardView: NSView {
    private let coverView = AppKitCoverView(size: DiscoveryCardMetrics.coverSize)
    private let textLayer = CALayer()
    private var renderedTextKey: String?
    private var currentItem: AppKitDiscoveryShelfItem?
    private var mouseDownPoint: NSPoint?
    var onSelect: ((String) -> Void)?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let coverSize = DiscoveryCardMetrics.coverSize
        coverView.frame = CGRect(x: 0, y: 0, width: coverSize, height: coverSize)
        addSubview(coverView)

        textLayer.frame = CGRect(x: 0, y: coverSize + 9, width: coverSize, height: DiscoveryCardMetrics.height - coverSize - 9)
        textLayer.contentsGravity = .topLeft
        layer?.addSublayer(textLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderedTextKey = nil
        if let item = currentItem { updateTextLayer(item: item) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let item = currentItem { updateTextLayer(item: item) }
    }

    private func updateTextLayer(item: AppKitDiscoveryShelfItem) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let appearanceName = effectiveAppearance.name.rawValue
        let textKey = "\(item.title)\u{0}\(item.subtitle)\u{0}\(appearanceName)\u{0}\(Int(scale * 10))"
        guard renderedTextKey != textKey else { return }
        renderedTextKey = textKey

        let width = DiscoveryCardMetrics.coverSize
        let height = DiscoveryCardMetrics.height - DiscoveryCardMetrics.coverSize - 9
        let size = CGSize(width: width, height: height)
        let pxW = Int(ceil(width * scale))
        let pxH = Int(ceil(height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

            let titleStyle = NSMutableParagraphStyle()
            titleStyle.lineBreakMode = .byTruncatingTail
            let calloutSize = NSFont.preferredFont(forTextStyle: .callout).pointSize
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: calloutSize, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: titleStyle,
            ]
            (item.title as NSString).draw(
                with: CGRect(x: 0, y: 0, width: width, height: 36),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: titleAttrs)

            if !item.subtitle.isEmpty {
                let subStyle = NSMutableParagraphStyle()
                subStyle.lineBreakMode = .byTruncatingTail
                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.preferredFont(forTextStyle: .caption1),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: subStyle,
                ]
                (item.subtitle as NSString).draw(
                    with: CGRect(x: 0, y: 42, width: width, height: 15),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: subAttrs)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contentsScale = scale
        textLayer.contents = rep.cgImage
        CATransaction.commit()
    }

    func configure(item: AppKitDiscoveryShelfItem, sourceID: String, store: AppStore, isActive: Bool) {
        currentItem = item
        updateTextLayer(item: item)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.title)
        let pixels = min(Int(DiscoveryCardMetrics.coverSize * 2), 512)
        coverView.configure(sourceID: sourceID, coverID: item.coverID, store: store, isActive: isActive, maximumPixelSize: pixels)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        coverView.cancelLoad()
        currentItem = nil
        mouseDownPoint = nil
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let down = mouseDownPoint, let id = currentItem?.id else { return }
        mouseDownPoint = nil
        let up = convert(event.locationInWindow, from: nil)
        if bounds.contains(up), hypot(up.x - down.x, up.y - down.y) < 8 {
            onSelect?(id)
        }
    }
}

/// Pure AppKit virtualized horizontal shelf (reuses max ~12 cells even with 120+ playlists).
final class AppKitCardShelfView: NSScrollView {
    private let docView = FlippedView()
    private let loadMoreButton = AppKitLayerButton()
    private var activeCells: [Int: AppKitShelfCardView] = [:]
    private var reusePool: [AppKitShelfCardView] = []

    private var sourceID: String = ""
    private weak var store: AppStore?
    private var isActive = true
    private var items: [AppKitDiscoveryShelfItem] = []
    private var showsLoadMore = false
    private var loadMoreDisabled = false
    private var wasNearEnd = false
    private var lastViewportSize: CGSize = .zero
    private var lastContentWidth: CGFloat = 0
    private var isTrackingHorizontalScroll = false
    private var deferredLayout = false
    private var allowImmediateLayout = false

    var onSelect: ((String) -> Void)?
    var onNearEnd: (() -> Void)?

    private var stride: CGFloat { DiscoveryCardMetrics.coverSize + DiscoveryCardMetrics.spacing }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let clip = AppKitFlippedClipView()
        clip.drawsBackground = false
        clip.postsBoundsChangedNotifications = true
        contentView = clip
        drawsBackground = false
        borderType = .noBorder
        automaticallyAdjustsContentInsets = false
        hasVerticalScroller = false
        hasHorizontalScroller = false
        autohidesScrollers = true
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none

        docView.wantsLayer = true
        docView.layerContentsRedrawPolicy = .never
        documentView = docView

        loadMoreButton.title = "加载更多"
        loadMoreButton.symbolName = "chevron.right"
        loadMoreButton.symbolPointSize = 12
        loadMoreButton.foregroundColorProvider = { .labelColor }
        loadMoreButton.setAccessibilityLabel("加载更多")
        loadMoreButton.setAccessibilityIdentifier("discovery.personalized.more")
        loadMoreButton.onTap = { [weak self] in self?.onNearEnd?() }

        NotificationCenter.default.addObserver(
            self, selector: #selector(clipBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: clip)
        DiscoveryScrollRouter.registerScrollEndHandler(for: self) { [weak self] in
            self?.flushDeferredLayoutIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func tearDown() {
        NotificationCenter.default.removeObserver(self)
        DiscoveryScrollRouter.unregisterScrollEndHandler(for: self)
        for cell in activeCells.values { cell.prepareForReuse() }
        activeCells.removeAll()
        reusePool.removeAll()
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override var needsLayout: Bool {
        get { super.needsLayout }
        set {
            if newValue, !allowImmediateLayout, !isTrackingHorizontalScroll,
               DiscoveryScrollRouter.isVerticalScrollingActive
            {
                deferredLayout = true
                return
            }
            super.needsLayout = newValue
        }
    }

    override func updateTrackingAreas() {
        if DiscoveryScrollRouter.isVerticalScrollingActive && !isTrackingHorizontalScroll { return }
        super.updateTrackingAreas()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = abs(newSize.width - frame.size.width) > 0.5 || abs(newSize.height - frame.size.height) > 0.5
        if changed {
            performImmediateLayout { super.setFrameSize(newSize) }
        } else {
            super.setFrameSize(newSize)
        }
    }

    private func performImmediateLayout(_ body: () -> Void) {
        let prev = allowImmediateLayout
        allowImmediateLayout = true
        defer { allowImmediateLayout = prev }
        body()
        if !prev { flushDeferredLayoutIfNeeded() }
    }

    private func flushDeferredLayoutIfNeeded() {
        guard deferredLayout else { return }
        deferredLayout = false
        let prev = allowImmediateLayout
        allowImmediateLayout = true
        defer { allowImmediateLayout = prev }
        super.needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        if abs(size.width - lastViewportSize.width) > 0.5 || abs(size.height - lastViewportSize.height) > 0.5 {
            lastViewportSize = size
            syncLayout(itemsChanged: false)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        DiscoveryScrollRouter.resetAxisLockIfGestureBegan(event)
        let absX = abs(event.scrollingDeltaX)
        let absY = abs(event.scrollingDeltaY)

        let gestureEnded = event.phase.contains(.cancelled)
            || event.momentumPhase.contains(.ended)
            || event.momentumPhase.contains(.cancelled)

        // If already locked horizontally to this shelf, consume the entire gesture + inertia
        // so minor vertical trackpad wobble never leaks to the vertical page scroll view.
        if DiscoveryScrollRouter.isLockedHorizontally(to: self) {
            isTrackingHorizontalScroll = true
            flushDeferredLayoutIfNeeded()
            super.scrollWheel(with: event)
            if gestureEnded {
                isTrackingHorizontalScroll = false
                DiscoveryScrollRouter.unlockHorizontal(for: self)
            }
            return
        }

        // Zero-delta .mayBegin / .began event: keep horizontal readiness without moving vertically.
        if absX == 0 && absY == 0 {
            if event.phase.contains(.mayBegin) || event.phase.contains(.began) {
                super.scrollWheel(with: event)
                return
            }
            if isTrackingHorizontalScroll {
                super.scrollWheel(with: event)
                if gestureEnded || event.phase.contains(.ended) {
                    isTrackingHorizontalScroll = false
                    DiscoveryScrollRouter.unlockHorizontal(for: self)
                }
                return
            }
        }

        // Decide axis on first directional delta of this gesture.
        if DiscoveryScrollRouter.axisLock != .vertical, absX > absY * 0.85 {
            isTrackingHorizontalScroll = true
            DiscoveryScrollRouter.lockHorizontal(for: self)
            flushDeferredLayoutIfNeeded()
            super.scrollWheel(with: event)
            if gestureEnded {
                isTrackingHorizontalScroll = false
                DiscoveryScrollRouter.unlockHorizontal(for: self)
            }
            return
        }

        // Vertical intent: lock vertical for this gesture and forward cleanly to the outer scroll view.
        isTrackingHorizontalScroll = false
        DiscoveryScrollRouter.unlockHorizontal(for: self)
        if absY > 0 { DiscoveryScrollRouter.lockVertical() }
        nextResponder?.scrollWheel(with: event)
    }

    func configure(
        sourceID: String, store: AppStore, isActive: Bool,
        items: [AppKitDiscoveryShelfItem], showsLoadMore: Bool = false, loadMoreDisabled: Bool = false
    ) {
        let itemsChanged = self.items != items || self.sourceID != sourceID || self.isActive != isActive
        let stateChanged = itemsChanged || self.showsLoadMore != showsLoadMore || self.loadMoreDisabled != loadMoreDisabled
        self.sourceID = sourceID
        self.store = store
        self.isActive = isActive
        self.items = items
        self.showsLoadMore = showsLoadMore
        self.loadMoreDisabled = loadMoreDisabled
        if stateChanged {
            syncLayout(itemsChanged: itemsChanged)
        }
    }

    func resetScrollToStart() {
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
        syncVisibleCells(forceReconfigure: true)
    }

    private func syncLayout(itemsChanged: Bool) {
        performImmediateLayout {
            let viewport = contentView.bounds.size
            let count = items.count
            let cardsWidth = count > 0
                ? CGFloat(count) * DiscoveryCardMetrics.coverSize + CGFloat(count - 1) * DiscoveryCardMetrics.spacing
                : 0
            let moreWidth: CGFloat = showsLoadMore ? (count > 0 ? DiscoveryCardMetrics.spacing + 80 : 80) : 0
            let contentW = max(viewport.width, cardsWidth + moreWidth)
            let contentH = DiscoveryCardMetrics.height + 6
            if contentW > lastContentWidth + 1 { wasNearEnd = false }
            lastContentWidth = contentW
            if abs(docView.frame.width - contentW) > 0.5 || abs(docView.frame.height - contentH) > 0.5 {
                docView.frame = CGRect(x: 0, y: 0, width: contentW, height: contentH)
            }
            if showsLoadMore {
                let bx = count > 0 ? cardsWidth + DiscoveryCardMetrics.spacing : 0
                let target = CGRect(x: bx, y: 0, width: 80, height: DiscoveryCardMetrics.coverSize)
                if loadMoreButton.frame != target { loadMoreButton.frame = target }
                loadMoreButton.isEnabled = !loadMoreDisabled
                if loadMoreButton.superview == nil { docView.addSubview(loadMoreButton) }
            } else if loadMoreButton.superview != nil {
                loadMoreButton.removeFromSuperview()
            }
            syncVisibleCells(forceReconfigure: itemsChanged)
        }
    }

    private func syncVisibleCells(forceReconfigure: Bool) {
        guard let store else { return }
        let visible = contentView.bounds
        let count = items.count
        let desiredRange: ClosedRange<Int>?
        if count > 0, visible.maxX > visible.minX {
            let first = max(0, Int(floor(visible.minX / stride)) - 2)
            let last = min(count - 1, Int(ceil(visible.maxX / stride)) + 2)
            desiredRange = first <= last ? first...last : nil
        } else {
            desiredRange = nil
        }

        for (index, cell) in activeCells where desiredRange?.contains(index) != true {
            cell.prepareForReuse()
            cell.removeFromSuperview()
            activeCells.removeValue(forKey: index)
            reusePool.append(cell)
        }

        guard let range = desiredRange else { return }
        for index in range {
            let item = items[index]
            let frame = CGRect(x: CGFloat(index) * stride, y: 0, width: DiscoveryCardMetrics.coverSize, height: DiscoveryCardMetrics.height)
            if let existing = activeCells[index] {
                if existing.frame != frame { existing.frame = frame }
                if forceReconfigure {
                    existing.onSelect = onSelect
                    existing.configure(item: item, sourceID: sourceID, store: store, isActive: isActive)
                }
            } else {
                let cell = reusePool.popLast() ?? AppKitShelfCardView(frame: frame)
                cell.frame = frame
                cell.onSelect = onSelect
                cell.configure(item: item, sourceID: sourceID, store: store, isActive: isActive)
                docView.addSubview(cell)
                activeCells[index] = cell
            }
        }
    }

    @objc private func clipBoundsChanged(_ note: Notification) {
        syncVisibleCells(forceReconfigure: false)
        guard onNearEnd != nil else { return }
        let offsetX = contentView.bounds.origin.x
        let visibleW = contentView.bounds.width
        let contentW = docView.frame.width
        let nearEnd = offsetX > 24 && (contentW - offsetX - visibleW) < 300
        if nearEnd && !wasNearEnd { onNearEnd?() }
        wasNearEnd = nearEnd
    }
}

// MARK: - Pure CALayer Section Header, Chart Card, and Track Row

final class AppKitSectionHeaderView: FlippedView {
    private let textLayer = CALayer()
    private let trailingButton = AppKitLayerButton()
    private var title: String
    private var caption: String?
    private var renderedKey: String?

    var onTrailingTap: (() -> Void)? {
        didSet { trailingButton.onTap = onTrailingTap }
    }

    init(title: String, caption: String? = nil, trailingTitle: String? = nil, trailingSymbol: String? = nil, symbolPosition: AppKitLayerButton.SymbolPosition = .leading, identifier: String? = nil) {
        self.title = title
        self.caption = caption
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        textLayer.contentsGravity = .topLeft
        layer?.addSublayer(textLayer)

        if let trailingTitle {
            trailingButton.title = trailingTitle
            trailingButton.symbolName = trailingSymbol
            trailingButton.symbolPosition = symbolPosition
            trailingButton.symbolPointSize = 12
            trailingButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            trailingButton.foregroundColorProvider = { .controlAccentColor }
            if let identifier { trailingButton.setAccessibilityIdentifier(identifier) }
            addSubview(trailingButton)
        } else {
            trailingButton.isHidden = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setTrailingEnabled(_ enabled: Bool) {
        trailingButton.isEnabled = enabled
    }

    override func layout() {
        super.layout()
        let btnW: CGFloat = trailingButton.isHidden ? 0 : 88
        if !trailingButton.isHidden {
            trailingButton.frame = CGRect(x: bounds.width - btnW, y: 2, width: btnW, height: bounds.height - 2)
        }
        textLayer.frame = CGRect(x: 0, y: 0, width: max(1, bounds.width - btnW - 8), height: bounds.height)
        renderText(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderText(force: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderText(force: false)
    }

    private func renderText(force: Bool) {
        let width = textLayer.frame.width
        let height = textLayer.frame.height
        guard width > 1, height > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = "\(Int(width)):\(title):\(caption ?? ""):\(effectiveAppearance.name.rawValue):\(Int(scale * 10))"
        if !force, renderedKey == key { return }
        renderedKey = key

        let size = CGSize(width: width, height: height)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(width * scale)), pixelsHigh: Int(ceil(height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

            let titleFont = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .bold)
            let attrTitle = NSAttributedString(string: title, attributes: [
                .font: titleFont, .foregroundColor: NSColor.labelColor,
            ])
            let titleSize = attrTitle.size()
            attrTitle.draw(at: CGPoint(x: 0, y: max(0, height - titleSize.height - 2)))

            if let caption, !caption.isEmpty {
                let capFont = NSFont.preferredFont(forTextStyle: .callout)
                let attrCap = NSAttributedString(string: caption, attributes: [
                    .font: capFont, .foregroundColor: NSColor.secondaryLabelColor,
                ])
                let capSize = attrCap.size()
                attrCap.draw(at: CGPoint(x: titleSize.width + 12, y: max(0, height - capSize.height - 4)))
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contentsScale = scale
        textLayer.contents = rep.cgImage
        CATransaction.commit()
    }
}

/// Pure `CALayer` chart card matching `ChartCard` (72pt cover + `@2x` title/subtitle + chevron).
final class AppKitChartCardView: FlippedView {
    static let height: CGFloat = 100

    private let bgLayer = CALayer()
    private let coverView = AppKitCoverView(size: 72)
    private let textLayer = CALayer()
    private let chevronLayer = CALayer()
    private var chart: DiscoveryItem?
    private var renderedKey: String?
    private var mouseDownPoint: NSPoint?
    var onSelect: ((DiscoveryItem) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never

        bgLayer.cornerRadius = 16
        layer?.addSublayer(bgLayer)
        addSubview(coverView)

        textLayer.contentsGravity = .topLeft
        layer?.addSublayer(textLayer)
        chevronLayer.contentsGravity = .center
        layer?.addSublayer(chevronLayer)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(sourceID: String, chart: DiscoveryItem, store: AppStore, isActive: Bool) {
        self.chart = chart
        setAccessibilityLabel(chart.title)
        coverView.configure(sourceID: sourceID, coverID: chart.coverID, store: store, isActive: isActive, maximumPixelSize: 160)
        renderText(force: false)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgLayer.frame = bounds
        coverView.frame = CGRect(x: 14, y: 14, width: 72, height: 72)
        chevronLayer.frame = CGRect(x: bounds.width - 28, y: (bounds.height - 16) * 0.5, width: 14, height: 16)
        textLayer.frame = CGRect(x: 14 + 72 + 14, y: 26, width: max(1, bounds.width - 134), height: 48)
        CATransaction.commit()
        renderText(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
        renderText(force: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearance()
        renderText(force: false)
    }

    private func updateAppearance() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.7).cgColor
            chevronLayer.contentsScale = scale
            chevronLayer.contents = Self.renderChevron(scale: scale)
            CATransaction.commit()
        }
    }

    private static func renderChevron(scale: CGFloat) -> CGImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .bold)
        guard let sym = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return nil }
        let size = CGSize(width: 14, height: 16)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        let rect = CGRect(x: (size.width - sym.size.width) * 0.5, y: (size.height - sym.size.height) * 0.5, width: sym.size.width, height: sym.size.height)
        sym.draw(in: rect)
        NSColor.tertiaryLabelColor.set(); rect.fill(using: .sourceAtop)
        return rep.cgImage
    }

    private func renderText(force: Bool) {
        guard let chart else { return }
        let width = textLayer.frame.width
        let height = textLayer.frame.height
        guard width > 1, height > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let subtitle = "\(chart.trackCount ?? 0) 首 · \(chart.subtitle)"
        let key = "\(Int(width)):\(chart.title):\(subtitle):\(effectiveAppearance.name.rawValue):\(Int(scale * 10))"
        if !force, renderedKey == key { return }
        renderedKey = key

        let size = CGSize(width: width, height: height)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(width * scale)), pixelsHigh: Int(ceil(height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            let headFont = NSFont.preferredFont(forTextStyle: .headline)
            (chart.title as NSString).draw(
                with: CGRect(x: 0, y: 0, width: width, height: 22),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: headFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style])

            let capFont = NSFont.preferredFont(forTextStyle: .caption1)
            (subtitle as NSString).draw(
                with: CGRect(x: 0, y: 26, width: width, height: 18),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: capFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contentsScale = scale
        textLayer.contents = rep.cgImage
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        layer?.opacity = 0.82
    }

    override func mouseUp(with event: NSEvent) {
        layer?.opacity = 1.0
        guard let down = mouseDownPoint, let chart else { return }
        mouseDownPoint = nil
        let up = convert(event.locationInWindow, from: nil)
        if bounds.contains(up), hypot(up.x - down.x, up.y - down.y) < 10 {
            onSelect?(chart)
        }
    }
}

/// Pure AppKit track row for「新歌速递」with `@2x` `CALayer` text, `NowPlayingSymbolView`, and play/add actions.
final class AppKitSourceTrackRowView: FlippedView {
    static let height: CGFloat = 62

    private let coverView = AppKitCoverView(size: 42, cornerRadius: 7)
    private let textLayer = CALayer()
    private let playingIndicator = NowPlayingSymbolView()
    private let playButton = AppKitLayerButton()
    private let addButton = AppKitLayerButton()
    private let dividerLayer = CALayer()

    private weak var store: AppStore?
    private var source: SourceConnection?
    private var track: SourceTrack?
    private var isCurrent = false
    private var isPlaying = false
    private var isActive = true
    private var importing = false
    private var showsDivider = false
    private var renderedKey: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        addSubview(coverView)

        textLayer.contentsGravity = .topLeft
        layer?.addSublayer(textLayer)

        playingIndicator.isHidden = true
        addSubview(playingIndicator)

        playButton.symbolName = "play.fill"
        playButton.symbolPointSize = 13
        playButton.foregroundColorProvider = { .labelColor }
        playButton.setAccessibilityLabel("导入并播放")
        playButton.onTap = { [weak self] in self?.handlePlayTap() }
        addSubview(playButton)

        addButton.symbolName = "plus.circle"
        addButton.symbolPointSize = 14
        addButton.foregroundColorProvider = { .secondaryLabelColor }
        addButton.setAccessibilityLabel("加入资料库")
        addButton.onTap = { [weak self] in self?.runImport(play: false) }
        addSubview(addButton)

        layer?.addSublayer(dividerLayer)
        updateDividerColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(track: SourceTrack, source: SourceConnection, store: AppStore, isCurrent: Bool, isPlaying: Bool, isActive: Bool, showsDivider: Bool) {
        self.track = track
        self.source = source
        self.store = store
        self.isCurrent = isCurrent
        self.isPlaying = isPlaying
        self.isActive = isActive
        self.showsDivider = showsDivider

        coverView.configure(sourceID: source.id, coverID: track.coverID, store: store, isActive: isActive, maximumPixelSize: 96)
        playingIndicator.isHidden = !isCurrent
        playingIndicator.configure(active: isCurrent && isPlaying && isActive && !AppKitAccessibility.reduceMotion, tint: .controlAccentColor)
        playButton.symbolName = isCurrent ? nil : "play.fill"
        playButton.setAccessibilityLabel(isCurrent ? (isPlaying ? "暂停" : "继续播放") : "导入并播放")
        dividerLayer.isHidden = !showsDivider
        renderText(force: false)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        coverView.frame = CGRect(x: 26, y: (h - 42) * 0.5, width: 42, height: 42)

        let addX = bounds.width - 26 - 24
        let playX = addX - 14 - 24
        addButton.frame = CGRect(x: addX, y: (h - 28) * 0.5, width: 24, height: 28)
        playButton.frame = CGRect(x: playX, y: (h - 28) * 0.5, width: 24, height: 28)
        playingIndicator.frame = CGRect(x: playX + 3.5, y: (h - 18) * 0.5, width: 17, height: 18)

        let textX: CGFloat = 26 + 42 + 14
        let textW = max(1, playX - 14 - textX)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.frame = CGRect(x: textX, y: 0, width: textW, height: h)
        dividerLayer.frame = CGRect(x: 82, y: h - 0.5, width: max(0, bounds.width - 82), height: 0.5)
        CATransaction.commit()
        renderText(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDividerColor()
        renderText(force: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderText(force: false)
    }

    private func updateDividerColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dividerLayer.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            CATransaction.commit()
        }
    }

    private func renderText(force: Bool) {
        guard let track else { return }
        let width = textLayer.frame.width
        let height = textLayer.frame.height
        guard width > 1, height > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = "\(Int(width)):\(track.id):\(isCurrent):\(effectiveAppearance.name.rawValue):\(Int(scale * 10))"
        if !force, renderedKey == key { return }
        renderedKey = key

        let size = CGSize(width: width, height: height)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(ceil(width * scale)), pixelsHigh: Int(ceil(height * scale)),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            let durW: CGFloat = 48
            let albW: CGFloat = width > 380 ? 170 : max(0, width * 0.25)
            let gap: CGFloat = 14
            let titleW = max(60, width - durW - (albW > 0 ? albW + gap * 2 : gap))

            let bodySize = NSFont.systemFontSize
            let titleFont = NSFont.systemFont(ofSize: bodySize, weight: isCurrent ? .semibold : .regular)
            (track.title as NSString).draw(
                with: CGRect(x: 0, y: 12, width: titleW, height: 18),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [
                    .font: titleFont,
                    .foregroundColor: isCurrent ? NSColor.controlAccentColor : NSColor.labelColor,
                    .paragraphStyle: style,
                ])

            let capFont = NSFont.preferredFont(forTextStyle: .caption1)
            (track.artists.joined(separator: " / ") as NSString).draw(
                with: CGRect(x: 0, y: 34, width: titleW, height: 16),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                attributes: [.font: capFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])

            if albW > 30 {
                (track.album as NSString).draw(
                    with: CGRect(x: width - durW - gap - albW, y: (height - 17) * 0.5, width: albW, height: 17),
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: [.font: NSFont.systemFont(ofSize: bodySize), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style])
            }

            let durStyle = NSMutableParagraphStyle(); durStyle.alignment = .right
            let durFont = NSFont.monospacedDigitSystemFont(ofSize: capFont.pointSize, weight: .regular)
            (durationText(Double(track.durationMS) / 1000) as NSString).draw(
                with: CGRect(x: width - durW, y: (height - 16) * 0.5, width: durW, height: 16),
                options: [.usesLineFragmentOrigin],
                attributes: [.font: durFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: durStyle])
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        textLayer.contentsScale = scale
        textLayer.contents = rep.cgImage
        CATransaction.commit()
    }

    private func handlePlayTap() {
        guard !importing, let store else { return }
        if isCurrent {
            Task { await store.player.togglePlayPause() }
        } else {
            runImport(play: true)
        }
    }

    private func runImport(play: Bool) {
        guard !importing, let store, let track, let source else { return }
        importing = true
        playButton.isEnabled = false
        addButton.isEnabled = false
        Task { @MainActor [weak self] in
            await store.importTrack(track, from: source, play: play)
            guard let self else { return }
            self.importing = false
            self.playButton.isEnabled = true
            self.addButton.isEnabled = true
        }
    }
}

// MARK: - Pure AppKit Discovery Home ScrollView & Header

final class AppKitDiscoveryHeaderView: FlippedView {
    private let titleLabel = NSTextField(labelWithString: "发现")
    private let subtitleLabel = NSTextField(labelWithString: "让好音乐，遇见此刻的你。")
    var toolbarClearance: CGFloat = 28 {
        didSet {
            if abs(toolbarClearance - oldValue) > 0.5 { needsLayout = true }
        }
    }

    var preferredHeight: CGFloat {
        max(28, toolbarClearance) + 38 + 7 + 18 + 22
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never

        let baseDesc = NSFont.systemFont(ofSize: 32, weight: .bold).fontDescriptor.withDesign(.rounded)
        titleLabel.font = baseDesc.flatMap { NSFont(descriptor: $0, size: 32) } ?? NSFont.systemFont(ofSize: 32, weight: .bold)
        titleLabel.textColor = .labelColor
        addSubview(titleLabel)

        subtitleLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        subtitleLabel.textColor = .secondaryLabelColor
        addSubview(subtitleLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let top = max(28, toolbarClearance)
        let w = max(100, bounds.width - 64)
        titleLabel.frame = CGRect(x: 32, y: top, width: w, height: 38)
        subtitleLabel.frame = CGRect(x: 32, y: top + 38 + 7, width: w, height: 18)
    }
}

/// Pure AppKit vertical scroll host for Discovery Home (ZERO `NSHostingView`, ZERO `TooltipBridge`).
/// Transparent over `WorkspaceBackgroundView` so the window gradient flows seamlessly behind header and content.
final class AppKitDiscoveryScrollView: NSScrollView {
    var onViewportWidthChanged: ((CGFloat) -> Void)?
    private var lastViewportSize: CGSize = .zero
    private var isLiveScrolling = false
    private var lastScrollTime: CFTimeInterval = 0
    private var scrollEndWorkItem: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = nil

        let clip = AppKitFlippedClipView()
        clip.drawsBackground = false
        clip.onScroll = { [weak self] in self?.noteScrollActivity() }
        contentView = clip
        drawsBackground = false
        borderType = .noBorder
        automaticallyAdjustsContentInsets = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay

        NotificationCenter.default.addObserver(
            self, selector: #selector(liveScrollStarted(_:)),
            name: NSScrollView.willStartLiveScrollNotification, object: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(liveScrollEnded(_:)),
            name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { NotificationCenter.default.removeObserver(self) }

    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func scrollWheel(with event: NSEvent) {
        DiscoveryScrollRouter.resetAxisLockIfGestureBegan(event)
        if case .horizontal = DiscoveryScrollRouter.axisLock {
            if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) {
                DiscoveryScrollRouter.notifyVerticalScrollEnded()
            }
            return
        }
        super.scrollWheel(with: event)
    }

    var isScrollingActive: Bool {
        isLiveScrolling || (CACurrentMediaTime() - lastScrollTime) < 0.18
    }

    private func noteScrollActivity() {
        lastScrollTime = CACurrentMediaTime()
        DiscoveryScrollRouter.isVerticalScrollingActive = true
        scrollEndWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isScrollingActive else { return }
            DiscoveryScrollRouter.notifyVerticalScrollEnded()
        }
        scrollEndWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    @objc private func liveScrollStarted(_ note: Notification) {
        isLiveScrolling = true
        lastScrollTime = CACurrentMediaTime()
        DiscoveryScrollRouter.isVerticalScrollingActive = true
        scrollEndWorkItem?.cancel()
    }

    @objc private func liveScrollEnded(_ note: Notification) {
        isLiveScrolling = false
        noteScrollActivity()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard frame.contains(point) else { return nil }
        if let event = NSApp.currentEvent {
            if AppKitFloatingNavigationBar.containsWindowPoint(event.locationInWindow, in: window) {
                return nil
            }
            switch event.type {
            case .scrollWheel:
                if DiscoveryScrollRouter.shouldRouteVertically(event) { return self }
                return super.hitTest(point)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if isScrollingActive || DiscoveryScrollRouter.isVerticalScrollingActive {
                    isLiveScrolling = false
                    lastScrollTime = 0
                    scrollEndWorkItem?.cancel()
                    DiscoveryScrollRouter.notifyVerticalScrollEnded()
                }
                return super.hitTest(point)
            default:
                break
            }
        }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        let size = contentView.bounds.size
        if abs(size.width - lastViewportSize.width) > 0.5 || abs(size.height - lastViewportSize.height) > 0.5 {
            lastViewportSize = size
            onViewportWidthChanged?(size.width)
        }
    }
}

// MARK: - Pure AppKit Discovery Home Document & Workspace Controller

final class AppKitDiscoveryHomeView: FlippedView {
    private let store: AppStore
    private var source: SourceConnection
    private var isActive = true

    var onOpenPlaylist: ((DiscoveryItem) -> Void)?
    var onOpenDaily: (([SourceTrack]) -> Void)?
    var onDailyInvalidated: (() -> Void)?
    var onOpenChart: ((DiscoveryItem) -> Void)?
    var onOpenCharts: (() -> Void)?
    var onOpenAlbum: ((String) -> Void)?

    private let scrollView = AppKitDiscoveryScrollView()
    private let docView = FlippedView()

    // Section 1: Personal recommendations
    private let guessLikeCard: AppKitPersonalRecommendationCard
    private let dailyCard: AppKitPersonalRecommendationCard

    // Section 2: Personalized playlists ("为你推荐")
    private let personalizedHeader: AppKitSectionHeaderView
    private let personalizedShelf = AppKitCardShelfView()
    private let personalizedEmpty = AppKitEmptyStateView()
    private let personalizedSpinner = NSProgressIndicator()
    private let pagingFailureLabel = NSTextField(labelWithString: "")

    // Section 3: Charts ("排行榜")
    private let chartsHeader: AppKitSectionHeaderView
    private var chartCards: [AppKitChartCardView] = []

    // Section 4: New Albums ("新碟上架")
    private let albumsHeader: AppKitSectionHeaderView
    private let albumsShelf = AppKitCardShelfView()

    // Section 5: New Tracks ("新歌速递")
    private let tracksHeader: AppKitSectionHeaderView
    private let tracksCardView = FlippedView()
    private var trackRows: [AppKitSourceTrackRowView] = []

    // Failure / Loading for public recommendations
    private let recsFailureView = AppKitEmptyStateView()
    private let recsSpinner = NSProgressIndicator()

    private var personalizedFailure: String?
    private var pagingFailure: String?
    private var loadingMore = false
    private var changingBatch = false
    private var recsFailure: String?
    private var playlistsByID: [String: DiscoveryItem] = [:]

    private var recsObservation: ObservationSubscription?
    private var personalizedObservation: ObservationSubscription?
    private var recsRefreshTask: Task<Void, Never>?
    private var personalizedRefreshTask: Task<Void, Never>?

    init(store: AppStore, source: SourceConnection) {
        self.store = store
        self.source = source
        self.guessLikeCard = AppKitPersonalRecommendationCard(store: store, source: source, mode: .guessLike)
        self.dailyCard = AppKitPersonalRecommendationCard(store: store, source: source, mode: .daily)
        self.personalizedHeader = AppKitSectionHeaderView(
            title: "为你推荐", trailingTitle: "换一批", trailingSymbol: "arrow.clockwise",
            symbolPosition: .leading, identifier: "discovery.personalized.batch")
        self.chartsHeader = AppKitSectionHeaderView(
            title: "排行榜", trailingTitle: "查看全部", trailingSymbol: "chevron.right", symbolPosition: .trailing)
        self.albumsHeader = AppKitSectionHeaderView(title: "新碟上架", caption: "新的作品，新的循环")
        self.tracksHeader = AppKitSectionHeaderView(title: "新歌速递", caption: "从这一首，开始听")
        super.init(frame: .zero)

        wantsLayer = true
        addSubview(scrollView)
        docView.wantsLayer = true
        docView.layerContentsRedrawPolicy = .never
        scrollView.documentView = docView
        DiscoveryScrollRouter.activeScrollView = scrollView
        DiscoveryScrollRouter.isActive = true

        scrollView.onViewportWidthChanged = { [weak self] _ in
            self?.layoutDocument()
        }

        // Section 1
        dailyCard.onOpenDaily = { [weak self] tracks in self?.onOpenDaily?(tracks) }
        dailyCard.onDailyInvalidated = { [weak self] in self?.onDailyInvalidated?() }
        docView.addSubview(guessLikeCard)
        docView.addSubview(dailyCard)

        // Section 2
        personalizedHeader.onTrailingTap = { [weak self] in self?.changeBatch() }
        docView.addSubview(personalizedHeader)
        personalizedShelf.onSelect = { [weak self] id in
            if let item = self?.playlistsByID[id] { self?.onOpenPlaylist?(item) }
        }
        personalizedShelf.onNearEnd = { [weak self] in self?.loadMorePersonalized() }
        docView.addSubview(personalizedShelf)

        personalizedEmpty.isHidden = true
        docView.addSubview(personalizedEmpty)

        personalizedSpinner.style = .spinning
        personalizedSpinner.controlSize = .regular
        personalizedSpinner.isDisplayedWhenStopped = false
        docView.addSubview(personalizedSpinner)

        pagingFailureLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        pagingFailureLabel.textColor = .secondaryLabelColor
        pagingFailureLabel.isHidden = true
        docView.addSubview(pagingFailureLabel)

        // Section 3
        chartsHeader.onTrailingTap = { [weak self] in self?.onOpenCharts?() }
        docView.addSubview(chartsHeader)

        // Section 4
        docView.addSubview(albumsHeader)
        albumsShelf.onSelect = { [weak self] id in self?.onOpenAlbum?(id) }
        docView.addSubview(albumsShelf)

        // Section 5
        docView.addSubview(tracksHeader)
        tracksCardView.wantsLayer = true
        tracksCardView.layerContentsRedrawPolicy = .never
        tracksCardView.layer?.cornerRadius = 16
        tracksCardView.layer?.masksToBounds = true
        docView.addSubview(tracksCardView)

        recsFailureView.isHidden = true
        docView.addSubview(recsFailureView)

        recsSpinner.style = .spinning
        recsSpinner.controlSize = .regular
        recsSpinner.isDisplayedWhenStopped = false
        docView.addSubview(recsSpinner)

        updateTracksCardBackground()
        startObservations()
        startRefreshLoops()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        recsRefreshTask?.cancel()
        personalizedRefreshTask?.cancel()
    }

    func tearDown() {
        recsObservation?.invalidate(); recsObservation = nil
        personalizedObservation?.invalidate(); personalizedObservation = nil
        recsRefreshTask?.cancel(); personalizedRefreshTask?.cancel()
        guessLikeCard.stop(); dailyCard.stop()
        personalizedShelf.tearDown(); albumsShelf.tearDown()
        if DiscoveryScrollRouter.activeScrollView === scrollView {
            DiscoveryScrollRouter.activeScrollView = nil
            DiscoveryScrollRouter.isActive = false
            DiscoveryScrollRouter.notifyVerticalScrollEnded()
        }
    }

    func update(source: SourceConnection, isActive: Bool) {
        let sourceChanged = self.source.ownerID != source.ownerID || self.source.id != source.id || self.source.version != source.version
        let activeChanged = self.isActive != isActive
        self.source = source
        self.isActive = isActive
        DiscoveryScrollRouter.activeScrollView = scrollView
        DiscoveryScrollRouter.isActive = isActive

        guessLikeCard.update(source: source, isActive: isActive)
        dailyCard.update(source: source, isActive: isActive)

        if sourceChanged {
            personalizedFailure = nil
            pagingFailure = nil
            recsFailure = nil
        }
        if sourceChanged || activeChanged {
            startRefreshLoops()
            syncPersonalizedSection()
            syncRecommendationsSections()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTracksCardBackground()
    }

    private func updateTracksCardBackground() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tracksCardView.layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.65).cgColor
            CATransaction.commit()
        }
    }

    private func startObservations() {
        personalizedObservation = ObservationSubscription { [weak self] in
            self?.syncPersonalizedSection()
        }
        recsObservation = ObservationSubscription { [weak self] in
            self?.syncRecommendationsSections()
        }
    }

    private func startRefreshLoops() {
        recsRefreshTask?.cancel()
        personalizedRefreshTask?.cancel()
        guard isActive else { return }
        let src = source

        recsRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.store.refreshDiscovery(from: src, mode: .recommendations, force: false)
                    try Task.checkCancellation()
                    self.recsFailure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    if self.store.discoveryPage(from: src, mode: .recommendations) == nil {
                        self.recsFailure = error.localizedDescription
                    }
                }
                self.syncRecommendationsSections()
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }

        personalizedRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.store.refreshDiscovery(from: src, mode: .personalizedPlaylists, force: false)
                    try Task.checkCancellation()
                    self.personalizedFailure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    if self.store.discoveryPage(from: src, mode: .personalizedPlaylists) == nil {
                        self.personalizedFailure = error.localizedDescription
                    }
                }
                self.syncPersonalizedSection()
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }

    private func syncPersonalizedSection() {
        let page = store.discoveryPage(from: source, mode: .personalizedPlaylists)
        personalizedHeader.setTrailingEnabled(!changingBatch && !loadingMore)

        if let page {
            playlistsByID = Dictionary(uniqueKeysWithValues: page.playlists.map { ($0.id, $0) })
            personalizedShelf.isHidden = false
            personalizedEmpty.isHidden = true
            personalizedSpinner.stopAnimation(nil)
            personalizedShelf.configure(
                sourceID: source.id, store: store, isActive: isActive,
                items: page.playlists.map {
                    AppKitDiscoveryShelfItem(id: $0.id, title: $0.title, subtitle: $0.subtitle, coverID: $0.coverID)
                },
                showsLoadMore: page.hasMore,
                loadMoreDisabled: loadingMore || changingBatch)
        } else if let personalizedFailure {
            personalizedShelf.isHidden = true
            personalizedSpinner.stopAnimation(nil)
            personalizedEmpty.isHidden = false
            personalizedEmpty.configure(
                symbol: "wifi.exclamationmark", title: "暂时无法加载发现内容",
                detail: personalizedFailure, buttonTitle: "重试") { [weak self] in self?.changeBatch() }
        } else {
            personalizedShelf.isHidden = true
            personalizedEmpty.isHidden = true
            personalizedSpinner.startAnimation(nil)
        }

        if let pagingFailure {
            pagingFailureLabel.stringValue = pagingFailure
            pagingFailureLabel.isHidden = false
        } else {
            pagingFailureLabel.isHidden = true
        }
        layoutDocument()
    }

    private func syncRecommendationsSections() {
        let data = store.discoveryPage(from: source, mode: .recommendations)
        let currentTrack = store.player.currentTrack
        let isPlaying = store.player.isPlaying

        if let data {
            recsFailureView.isHidden = true
            recsSpinner.stopAnimation(nil)

            // Charts (up to 6)
            let charts = Array(data.charts.prefix(6))
            chartsHeader.isHidden = charts.isEmpty
            while chartCards.count < charts.count {
                let card = AppKitChartCardView()
                card.onSelect = { [weak self] item in self?.onOpenChart?(item) }
                docView.addSubview(card)
                chartCards.append(card)
            }
            for (idx, card) in chartCards.enumerated() {
                if idx < charts.count {
                    card.isHidden = false
                    card.configure(sourceID: source.id, chart: charts[idx], store: store, isActive: isActive)
                } else {
                    card.isHidden = true
                }
            }

            // New Albums
            albumsHeader.isHidden = data.albums.isEmpty
            albumsShelf.isHidden = data.albums.isEmpty
            if !data.albums.isEmpty {
                albumsShelf.configure(
                    sourceID: source.id, store: store, isActive: isActive,
                    items: data.albums.map {
                        AppKitDiscoveryShelfItem(
                            id: $0.id, title: $0.name ?? $0.title ?? "专辑",
                            subtitle: $0.artist ?? "", coverID: $0.coverID)
                    })
            }

            // New Tracks
            let tracks = data.tracks
            tracksHeader.isHidden = tracks.isEmpty
            tracksCardView.isHidden = tracks.isEmpty
            while trackRows.count < tracks.count {
                let row = AppKitSourceTrackRowView()
                tracksCardView.addSubview(row)
                trackRows.append(row)
            }
            for (idx, row) in trackRows.enumerated() {
                if idx < tracks.count {
                    let track = tracks[idx]
                    let isCurrent = currentTrack?.bindings.contains {
                        $0.sourceConnectionID == source.id && $0.sourceTrackID == track.id
                    } == true
                    row.isHidden = false
                    row.configure(
                        track: track, source: source, store: store,
                        isCurrent: isCurrent, isPlaying: isPlaying, isActive: isActive,
                        showsDivider: idx < tracks.count - 1)
                } else {
                    row.isHidden = true
                }
            }
        } else {
            chartsHeader.isHidden = true
            for card in chartCards { card.isHidden = true }
            albumsHeader.isHidden = true
            albumsShelf.isHidden = true
            tracksHeader.isHidden = true
            tracksCardView.isHidden = true

            if let recsFailure {
                recsSpinner.stopAnimation(nil)
                recsFailureView.isHidden = false
                recsFailureView.configure(
                    symbol: "wifi.exclamationmark", title: "暂时无法加载发现内容",
                    detail: recsFailure, buttonTitle: "重试") { [weak self] in
                        self?.recsFailure = nil
                        self?.startRefreshLoops()
                        self?.syncRecommendationsSections()
                    }
            } else {
                recsFailureView.isHidden = true
                recsSpinner.startAnimation(nil)
            }
        }
        layoutDocument()
    }

    private func changeBatch() {
        guard !changingBatch, !loadingMore, isActive else { return }
        changingBatch = true
        syncPersonalizedSection()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.changingBatch = false; self.syncPersonalizedSection() }
            do {
                try await self.store.refreshDiscovery(from: src, mode: .personalizedPlaylists, force: true)
                self.personalizedFailure = nil
                self.pagingFailure = nil
                self.personalizedShelf.resetScrollToStart()
            } catch {
                if self.store.discoveryPage(from: src, mode: .personalizedPlaylists) == nil {
                    self.personalizedFailure = error.localizedDescription
                } else {
                    self.pagingFailure = "暂时无法换批，已保留当前推荐。"
                }
            }
        }
    }

    private func loadMorePersonalized() {
        guard !loadingMore, !changingBatch, isActive,
              store.discoveryPage(from: source, mode: .personalizedPlaylists)?.hasMore == true
        else { return }
        loadingMore = true
        syncPersonalizedSection()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.loadingMore = false; self.syncPersonalizedSection() }
            do {
                try await self.store.loadMoreRecommendedPlaylists(from: src)
                self.pagingFailure = nil
            } catch {
                self.pagingFailure = "暂时无法加载更多，可以稍后重试。"
            }
        }
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        layoutDocument()
    }

    private func layoutDocument() {
        let viewportW = scrollView.contentView.bounds.width
        let viewportH = scrollView.contentView.bounds.height
        guard viewportW > 64 else { return }
        let padX: CGFloat = 32
        let contentW = viewportW - padX * 2
        let sectionSpacing: CGFloat = 28
        let headerH: CGFloat = 28
        let headerGap: CGFloat = 14
        let shelfH = DiscoveryCardMetrics.height + 6

        var y: CGFloat = 0

        // 1. Personal recommendation hero cards
        let heroW = DiscoveryCardMetrics.recommendationWidth
        let heroH = DiscoveryCardMetrics.coverSize + 30
        guessLikeCard.frame = CGRect(x: padX, y: y, width: heroW, height: heroH)
        dailyCard.frame = CGRect(x: padX + heroW + DiscoveryCardMetrics.spacing, y: y, width: heroW, height: heroH)
        y += heroH + sectionSpacing

        // 2. Personalized playlists ("为你推荐")
        personalizedHeader.frame = CGRect(x: padX, y: y, width: contentW, height: headerH)
        y += headerH + headerGap
        if !personalizedShelf.isHidden {
            personalizedShelf.frame = CGRect(x: padX, y: y, width: contentW, height: shelfH)
            y += shelfH
        } else if !personalizedEmpty.isHidden {
            personalizedEmpty.frame = CGRect(x: padX, y: y, width: contentW, height: 180)
            y += 180
        } else {
            personalizedSpinner.frame = CGRect(x: padX + (contentW - 24) * 0.5, y: y + (shelfH - 24) * 0.5, width: 24, height: 24)
            y += shelfH
        }
        if !pagingFailureLabel.isHidden {
            y += 8
            pagingFailureLabel.frame = CGRect(x: padX, y: y, width: contentW, height: 16)
            y += 16
        }
        y += sectionSpacing

        // 3. Charts ("排行榜")
        let visibleCharts = chartCards.filter { !$0.isHidden }
        if !visibleCharts.isEmpty {
            chartsHeader.frame = CGRect(x: padX, y: y, width: contentW, height: headerH)
            y += headerH + headerGap
            let minColW: CGFloat = 260
            let colGap: CGFloat = 16
            let cols = max(1, Int(((contentW + colGap) / (minColW + colGap)).rounded(.down)))
            let itemW = (contentW - CGFloat(cols - 1) * colGap) / CGFloat(cols)
            for (idx, card) in visibleCharts.enumerated() {
                let row = idx / cols
                let col = idx % cols
                card.frame = CGRect(
                    x: padX + CGFloat(col) * (itemW + colGap),
                    y: y + CGFloat(row) * (AppKitChartCardView.height + colGap),
                    width: itemW, height: AppKitChartCardView.height)
            }
            let totalRows = (visibleCharts.count + cols - 1) / cols
            y += CGFloat(totalRows) * AppKitChartCardView.height + CGFloat(max(0, totalRows - 1)) * colGap + sectionSpacing
        }

        // 4. New Albums ("新碟上架")
        if !albumsShelf.isHidden {
            albumsHeader.frame = CGRect(x: padX, y: y, width: contentW, height: headerH)
            y += headerH + headerGap
            albumsShelf.frame = CGRect(x: padX, y: y, width: contentW, height: shelfH)
            y += shelfH + sectionSpacing
        }

        // 5. New Tracks ("新歌速递")
        let visibleRows = trackRows.filter { !$0.isHidden }
        if !visibleRows.isEmpty {
            tracksHeader.frame = CGRect(x: padX, y: y, width: contentW, height: headerH)
            y += headerH + headerGap
            let cardH = CGFloat(visibleRows.count) * AppKitSourceTrackRowView.height
            tracksCardView.frame = CGRect(x: padX, y: y, width: contentW, height: cardH)
            for (idx, row) in visibleRows.enumerated() {
                row.frame = CGRect(x: 0, y: CGFloat(idx) * AppKitSourceTrackRowView.height, width: contentW, height: AppKitSourceTrackRowView.height)
            }
            y += cardH + sectionSpacing
        }

        // Failure / Loading when recommendations not yet loaded
        if !recsFailureView.isHidden {
            recsFailureView.frame = CGRect(x: padX, y: y, width: contentW, height: 220)
            y += 220
        } else if visibleCharts.isEmpty && albumsShelf.isHidden && visibleRows.isEmpty {
            recsSpinner.frame = CGRect(x: padX + (contentW - 24) * 0.5, y: y + 24, width: 24, height: 24)
            y += 72
        }

        y += 104 // bottom floating bar clearance
        let targetH = max(viewportH, ceil(y))
        if abs(docView.frame.width - viewportW) > 0.5 || abs(docView.frame.height - targetH) > 0.5 {
            docView.frame = CGRect(x: 0, y: 0, width: viewportW, height: targetH)
        }
    }
}

/// Pure AppKit Discovery Workspace Controller: hosts pure AppKit Discovery Home + subpage stack.
@MainActor
final class AppKitDiscoveryWorkspaceController: NSViewController {
    private let store: AppStore
    var onManageSources: () -> Void
    var onPageChanged: ((DiscoveryPage?) -> Void)?

    private let rootContainer = FlippedView()
    private let homeContainer = FlippedView()
    private let headerView = AppKitDiscoveryHeaderView()
    private var homeView: AppKitDiscoveryHomeView?
    private let emptySourceView = AppKitEmptyStateView()

    // Pure AppKit subpage overlay
    private var subpageContainer: NSView?
    private var subpageContentView: NSView?
    private var sheetController: NSViewController?

    private(set) var currentPage: DiscoveryPage?
    private var activeSource: SourceConnection?
    private var isWorkspaceActive = true
    private var toolbarClearance: CGFloat = 28
    private var observation: ObservationSubscription?

    init(store: AppStore, onManageSources: @escaping () -> Void) {
        self.store = store
        self.onManageSources = onManageSources
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootContainer
        rootContainer.wantsLayer = true
        rootContainer.layer?.masksToBounds = true

        homeContainer.wantsLayer = true
        rootContainer.addSubview(homeContainer)
        homeContainer.addSubview(headerView)

        emptySourceView.configure(
            symbol: "music.note.house", title: "连接音乐，开始探索",
            detail: "请在「我的」中检查账户状态后重试。", buttonTitle: "管理音乐账号", prominent: true
        ) { [weak self] in
            self?.onManageSources()
        }
        emptySourceView.isHidden = true
        homeContainer.addSubview(emptySourceView)

        observation = ObservationSubscription { [weak self] in
            self?.syncSource()
        }
    }

    func setWorkspaceActive(_ active: Bool) {
        isWorkspaceActive = active
        if let activeSource {
            homeView?.update(source: activeSource, isActive: active && currentPage == nil)
        } else {
            DiscoveryScrollRouter.isActive = false
        }
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        toolbarClearance = clearance
        headerView.toolbarClearance = clearance
        if let v = subpageContentView as? AppKitChartListView { v.setToolbarClearance(clearance) }
        else if let v = subpageContentView as? AppKitChartTracksView { v.setToolbarClearance(clearance) }
        else if let v = subpageContentView as? AppKitDailyRecommendationView { v.setToolbarClearance(clearance) }
        else if let v = subpageContentView as? AppKitQQSourcePlaylistView { v.setToolbarClearance(clearance) }
        layoutViews()
    }

    func navigateBack() {
        setPage(currentPage?.previous)
    }

    func resetToHome() {
        setPage(nil)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutViews()
    }

    private func layoutViews() {
        let bounds = rootContainer.bounds
        homeContainer.frame = bounds
        let headerH = headerView.preferredHeight
        headerView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: headerH)
        let bodyRect = CGRect(x: 0, y: headerH, width: bounds.width, height: max(0, bounds.height - headerH))
        homeView?.frame = bodyRect
        emptySourceView.frame = bodyRect
        subpageContainer?.frame = bounds
        subpageContentView?.frame = subpageContainer?.bounds ?? .zero
    }

    private func syncSource() {
        let next = store.sources.first {
            $0.kind == "qq" && $0.enabled && $0.state == "active" && $0.ownerID == store.user?.id
        }
        let changed = activeSource?.ownerID != next?.ownerID || activeSource?.id != next?.id || activeSource?.version != next?.version
        guard changed || (next != nil && homeView == nil) else { return }
        activeSource = next
        if changed { setPage(nil) }

        if let next {
            emptySourceView.isHidden = true
            if let existing = homeView, !changed {
                existing.update(source: next, isActive: isWorkspaceActive && currentPage == nil)
            } else {
                homeView?.tearDown()
                homeView?.removeFromSuperview()
                let hv = AppKitDiscoveryHomeView(store: store, source: next)
                hv.onOpenPlaylist = { [weak self] in self?.setPage(.playlist($0)) }
                hv.onOpenDaily = { [weak self] in self?.setPage(.daily($0)) }
                hv.onDailyInvalidated = { [weak self] in
                    if case .daily = self?.currentPage { self?.setPage(nil) }
                }
                hv.onOpenChart = { [weak self] in self?.setPage(.chart($0)) }
                hv.onOpenCharts = { [weak self] in self?.setPage(.charts) }
                hv.onOpenAlbum = { [weak self] id in self?.presentAlbumSheet(id: id) }
                homeContainer.addSubview(hv)
                homeView = hv
                hv.update(source: next, isActive: isWorkspaceActive && currentPage == nil)
            }
        } else {
            homeView?.tearDown()
            homeView?.removeFromSuperview()
            homeView = nil
            emptySourceView.isHidden = false
            DiscoveryScrollRouter.isActive = false
        }
        layoutViews()
    }

    private func setPage(_ page: DiscoveryPage?) {
        currentPage = page
        onPageChanged?(page)
        let homeActive = isWorkspaceActive && page == nil
        if let src = activeSource {
            homeView?.update(source: src, isActive: homeActive)
        }

        // Clean up existing subpage
        subpageContentView?.removeFromSuperview()
        subpageContentView = nil
        subpageContainer?.removeFromSuperview()
        subpageContainer = nil

        guard let page, let source = activeSource else {
            homeContainer.isHidden = false
            return
        }

        let container = NSView(frame: rootContainer.bounds)
        container.wantsLayer = true
        let bg = WorkspaceBackgroundView(frame: container.bounds)
        bg.autoresizingMask = [.width, .height]
        container.addSubview(bg)

        let pageView: NSView
        switch page {
        case .playlist(let item):
            let state = QQCollectionState(client: store.api, sourceID: source.id, kind: .playlist, playlistID: item.id)
            let info = PlaylistPageInfo(title: item.title, coverID: item.coverID, owner: item.subtitle)
            let pv = AppKitQQSourcePlaylistView(
                store: store, source: source, state: state, initialInfo: info,
                toolbarClearance: toolbarClearance,
                bottomClearance: AppKitFloatingNavigationBar.totalBottomClearance,
                onManageSources: onManageSources)
            pv.onOpenSimilar = { [weak self] t in self?.presentSimilarSheet(track: t) }
            pageView = pv
        case .daily(let tracks):
            pageView = AppKitDailyRecommendationView(
                store: store, source: source, tracks: tracks, toolbarClearance: toolbarClearance)
        case .chart(let chart, _):
            let cv = AppKitChartTracksView(
                store: store, source: source, chart: chart, toolbarClearance: toolbarClearance)
            cv.onOpenSimilar = { [weak self] t in self?.presentSimilarSheet(track: t) }
            pageView = cv
        case .charts:
            let cl = AppKitChartListView(store: store, source: source, toolbarClearance: toolbarClearance)
            cl.onSelectChart = { [weak self] chart in
                self?.setPage(.chart(chart, returnToCharts: true))
            }
            pageView = cl
        }

        pageView.frame = container.bounds
        pageView.autoresizingMask = [.width, .height]
        container.addSubview(pageView)
        rootContainer.addSubview(container)
        subpageContainer = container
        subpageContentView = pageView

        if !AppKitAccessibility.reduceMotion {
            let anim = CATransition()
            anim.type = .moveIn
            anim.subtype = .fromTop
            anim.duration = 0.26
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            container.layer?.add(anim, forKey: "slideIn")
        }
        homeContainer.isHidden = true
    }

    func presentAlbumSheet(id: String) {
        guard let source = activeSource, let window = view.window else { return }
        let vc = AppKitAlbumDetailViewController(store: store, source: source, albumID: id)
        let sheetWindow = NSWindow(contentViewController: vc)
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 840, height: 590))
        vc.onClose = { [weak window, weak sheetWindow] in
            if let sheetWindow { window?.endSheet(sheetWindow) }
        }
        sheetController = vc
        window.beginSheet(sheetWindow) { [weak self] _ in
            self?.sheetController = nil
        }
    }

    func presentArtistSheet(id: String) {
        guard let source = activeSource, let window = view.window else { return }
        let vc = AppKitArtistDetailViewController(store: store, source: source, artistID: id)
        let sheetWindow = NSWindow(contentViewController: vc)
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 640, height: 480))
        vc.onClose = { [weak window, weak sheetWindow] in
            if let sheetWindow { window?.endSheet(sheetWindow) }
        }
        vc.onOpenAlbum = { [weak self, weak window, weak sheetWindow] albumID in
            if let sheetWindow { window?.endSheet(sheetWindow) }
            DispatchQueue.main.async { self?.presentAlbumSheet(id: albumID) }
        }
        sheetController = vc
        window.beginSheet(sheetWindow) { [weak self] _ in
            self?.sheetController = nil
        }
    }

    private func presentSimilarSheet(track: SourceTrack) {
        guard let source = activeSource, let window = view.window else { return }
        let vc = AppKitSimilarSongsViewController(store: store, source: source, track: track)
        let sheetWindow = NSWindow(contentViewController: vc)
        sheetWindow.styleMask = [.titled, .closable, .resizable]
        sheetWindow.setContentSize(NSSize(width: 720, height: 500))
        vc.onClose = { [weak window, weak sheetWindow] in
            if let sheetWindow { window?.endSheet(sheetWindow) }
        }
        sheetController = vc
        window.beginSheet(sheetWindow) { [weak self] _ in
            self?.sheetController = nil
        }
    }

    func tearDown() {
        observation?.invalidate()
        observation = nil
        homeView?.tearDown()
    }
}
