import AppKit
import MusicCore
import QuartzCore

/// VSync-driven `0 ↔ 1` expansion progress animator for live `NSGlassEffectView` width transitions.
@MainActor
final class InlineExpansionAnimator: NSObject {
    private(set) var progress: CGFloat = 0
    private var startProgress: CGFloat = 0
    private var targetProgress: CGFloat = 0
    private var startTime: CFTimeInterval = 0
    private var duration: CFTimeInterval = 0.22
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var onUpdate: ((CGFloat) -> Void)?
    private var onComplete: (() -> Void)?

    var isAnimating: Bool { displayLink != nil }

    func animate(
        in hostView: NSView,
        to target: CGFloat,
        duration: CFTimeInterval = 0.22,
        onUpdate: @escaping (CGFloat) -> Void,
        onComplete: @escaping () -> Void
    ) {
        stop()
        self.onUpdate = onUpdate
        self.onComplete = onComplete
        self.startProgress = progress
        self.targetProgress = target
        let distance = abs(target - progress)
        guard distance > 0.0001 else {
            progress = target
            onUpdate(progress)
            onComplete()
            return
        }
        self.duration = max(0.05, duration * Double(distance))
        self.startTime = CACurrentMediaTime()
        onUpdate(progress)
        let link = hostView.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func snap(to target: CGFloat, onUpdate: (CGFloat) -> Void) {
        stop()
        progress = target
        onUpdate(progress)
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        onUpdate = nil
        onComplete = nil
    }

    @objc private func step(_ link: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - startTime
        let raw = min(1, max(0, elapsed / duration))
        let eased: Double = raw < 0.5
            ? 4 * raw * raw * raw
            : 1 - pow(-2 * raw + 2, 3) / 2
        progress = startProgress + (targetProgress - startProgress) * CGFloat(eased)
        let update = onUpdate
        let complete = onComplete
        update?(progress)
        if raw >= 1 {
            progress = targetProgress
            displayLink?.invalidate()
            displayLink = nil
            onUpdate = nil
            onComplete = nil
            complete?()
        }
    }

    deinit {
        displayLink?.invalidate()
    }
}

/// Flipped container view with zero implicit background drawing or window-drag interception.
class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
}

/// Flipped clip view with optional scroll callback.
final class AppKitFlippedClipView: NSClipView {
    var onScroll: (() -> Void)?
    override var isFlipped: Bool { true }

    override func scroll(to newOrigin: NSPoint) {
        super.scroll(to: newOrigin)
        onScroll?()
    }
}

/// Opaque AppKit background matching `DefaultWorkspaceBackground`:
/// top-leading `windowBackgroundColor` blended with 5.5% `controlAccentColor` to bottom-trailing `windowBackgroundColor`.
final class WorkspaceBackgroundView: NSView {
    private let gradientLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        gradientLayer.startPoint = CGPoint(x: 0, y: 1)
        gradientLayer.endPoint = CGPoint(x: 1, y: 0)
        gradientLayer.isOpaque = true
        layer?.addSublayer(gradientLayer)
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let baseColor = isDark ? NSColor.windowBackgroundColor : NSColor.underPageBackgroundColor
            let base = baseColor.usingColorSpace(.sRGB) ?? baseColor
            let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.controlAccentColor
            let topLeading = base.blended(withFraction: 0.055, of: accent) ?? base
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = base.cgColor
            gradientLayer.colors = [topLeading.cgColor, base.cgColor]
            CATransaction.commit()
        }
    }
}

/// Native macOS 26+ `NSGlassEffectView` container with automatic macOS 15 `NSVisualEffectView` fallback.
final class NativeGlassContainer: NSView {
    enum Shape {
        case capsule
        case circle
        case rounded(CGFloat)
    }

    let contentContainer = NSView()
    private var glassView: NSView?
    private var fallbackEffectView: NSVisualEffectView?
    private var fallbackBorderLayer: CALayer?
    private var shape: Shape
    private var interactive: Bool
    private var customTint: NSColor?

    init(shape: Shape, interactive: Bool = false, tintColor: NSColor? = nil) {
        self.shape = shape
        self.interactive = interactive
        self.customTint = tintColor
        super.init(frame: .zero)
        wantsLayer = true
        contentContainer.wantsLayer = true
        setupSurface()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private func setupSurface() {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.tintColor = customTint
            #if canImport(AppKit, _version: 2775)
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = interactive
            }
            #endif
            glass.contentView = contentContainer
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            glassView = glass
        } else {
            let fx = NSVisualEffectView()
            fx.material = .hudWindow
            fx.blendingMode = .withinWindow
            fx.state = .active
            fx.wantsLayer = true
            fx.layer?.masksToBounds = true
            fx.autoresizingMask = [.width, .height]
            fx.addSubview(contentContainer)
            addSubview(fx)
            fallbackEffectView = fx

            let border = CALayer()
            border.borderWidth = 0.5
            border.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
            fx.layer?.addSublayer(border)
            fallbackBorderLayer = border

            shadow = NSShadow()
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = 0.12
            layer?.shadowRadius = 16
            layer?.shadowOffset = CGSize(width: 0, height: -6)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncSurfaceGeometry()
    }

    override func layout() {
        super.layout()
        syncSurfaceGeometry()
    }

    private func syncSurfaceGeometry() {
        let radius: CGFloat
        switch shape {
        case .capsule, .circle:
            radius = max(0, min(bounds.width, bounds.height) * 0.5)
        case .rounded(let r):
            radius = min(r, max(0, min(bounds.width, bounds.height) * 0.5))
        }
        if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
            glass.frame = bounds
            glass.cornerRadius = radius
            if contentContainer.translatesAutoresizingMaskIntoConstraints {
                contentContainer.frame = glass.bounds
            } else {
                glass.layoutSubtreeIfNeeded()
            }
        } else if let fx = fallbackEffectView {
            fx.frame = bounds
            fx.layer?.cornerRadius = radius
            contentContainer.frame = fx.bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackBorderLayer?.frame = fx.bounds
            fallbackBorderLayer?.cornerRadius = radius
            CATransaction.commit()
        }
    }
}

/// Pure `CALayer` cover artwork view backed by `DecodedCoverCache`. Zero SwiftUI diffing or view redraws.
final class AppKitCoverView: NSView {
    private let containerLayer = CALayer()
    private let imageLayer = CALayer()
    private let placeholderLayer = CALayer()
    private let borderLayer = CALayer()
    private struct CoverKey: Equatable {
        let sourceID: String
        let coverID: String
        let cacheToken: Int
        let isActive: Bool
        let pixels: Int
    }

    private var loadTask: Task<Void, Never>?
    private var loadedKey: CoverKey?
    private var deferredKey: CoverKey?
    private var placeholderBgColor: CGColor = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
    private var hasImage = false
    private let cornerRadius: CGFloat
    private static var placeholderCache: [String: CGImage] = [:]

    init(size: CGFloat, cornerRadius: CGFloat? = nil) {
        self.cornerRadius = cornerRadius ?? max(7, size * 0.07)
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layerContentsRedrawPolicy = .never

        containerLayer.cornerRadius = self.cornerRadius
        containerLayer.masksToBounds = true
        layer?.addSublayer(containerLayer)

        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        containerLayer.addSublayer(imageLayer)

        placeholderLayer.contentsGravity = .resizeAspect
        containerLayer.addSublayer(placeholderLayer)

        borderLayer.cornerRadius = self.cornerRadius
        borderLayer.borderWidth = 0.75
        borderLayer.backgroundColor = NSColor.clear.cgColor
        containerLayer.addSublayer(borderLayer)

        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = bounds
        imageLayer.frame = bounds
        borderLayer.frame = bounds
        let symSide = min(bounds.width, bounds.height) * 0.44
        placeholderLayer.frame = CGRect(
            x: (bounds.width - symSide) * 0.5, y: (bounds.height - symSide) * 0.5,
            width: symSide, height: symSide)
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    static func cachedPlaceholderImage(side: CGFloat, scale: CGFloat, appearance: NSAppearance) -> CGImage? {
        let resolvedSide = max(20, side)
        let cacheKey = "\(Int(resolvedSide.rounded())):\(Int((scale * 10).rounded())):\(appearance.name.rawValue)"
        if let hit = placeholderCache[cacheKey] { return hit }
        var created: CGImage?
        appearance.performAsCurrentDrawingAppearance {
            created = placeholderImage(side: resolvedSide, scale: scale)
        }
        if let created { placeholderCache[cacheKey] = created }
        return created
    }

    private func updateAppearance() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let side = max(20, bounds.width * 0.44)
        let placeholder = Self.cachedPlaceholderImage(side: side, scale: scale, appearance: effectiveAppearance)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let borderColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
            let bg = NSColor.controlAccentColor.withAlphaComponent(0.11).cgColor
            self.placeholderBgColor = bg
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            borderLayer.borderColor = borderColor
            imageLayer.backgroundColor = hasImage ? NSColor.clear.cgColor : bg
            placeholderLayer.contentsScale = scale
            placeholderLayer.contents = placeholder
            CATransaction.commit()
        }
    }

    private static func placeholderImage(side: CGFloat, scale: CGFloat) -> CGImage? {
        let config = NSImage.SymbolConfiguration(pointSize: max(14, side * 0.7), weight: .light)
        guard let symbol = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        else { return nil }
        let size = CGSize(width: side, height: side)
        let pxW = max(1, Int(ceil(side * scale)))
        let pxH = max(1, Int(ceil(side * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.current = ctx
        let symSize = symbol.size
        let rect = CGRect(
            x: (size.width - symSize.width) * 0.5, y: (size.height - symSize.height) * 0.5,
            width: symSize.width, height: symSize.height)
        symbol.draw(in: rect)
        NSColor.controlAccentColor.withAlphaComponent(0.65).set()
        rect.fill(using: .sourceAtop)
        return rep.cgImage
    }

    func configure(
        sourceID: String, coverID: String?, store: AppStore, isActive: Bool,
        maximumPixelSize: Int? = nil, deferAsyncLoad: Bool = false
    ) {
        let cid = coverID ?? ""
        let pixels = maximumPixelSize ?? min(max(Int(bounds.width * 2), 96), 512)
        let key = CoverKey(sourceID: sourceID, coverID: cid, cacheToken: store.mediaCache.token(), isActive: isActive, pixels: pixels)
        if loadedKey == key {
            if hasImage || cid.isEmpty || !isActive { return }
            if deferAsyncLoad && deferredKey == key { return }
            if !deferAsyncLoad && loadTask != nil { return }
        }
        loadTask?.cancel()
        loadTask = nil
        loadedKey = key
        deferredKey = nil

        guard isActive, !cid.isEmpty else {
            setImage(nil)
            return
        }
        if let cached = store.cachedCoverImage(sourceID: sourceID, coverID: cid, maximumPixelSize: pixels) {
            setImage(cached.cgImage)
            return
        }
        setImage(nil)
        if deferAsyncLoad {
            deferredKey = key
            return
        }
        let fetchContext = store.coverFetchContext(sourceID: sourceID)
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let loaded = await fetchContext.loadImage(
                coverID: cid, maximumPixelSize: pixels,
                timing: .immediate, highPriority: true)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.loadedKey == key else { return }
                self.setImage(loaded?.cgImage)
            }
        }
    }

    func setDirectImage(_ cgImage: CGImage?) {
        loadTask?.cancel()
        loadTask = nil
        loadedKey = nil
        deferredKey = nil
        setImage(cgImage)
    }

    private func setImage(_ cgImage: CGImage?) {
        let nextHasImage = cgImage != nil
        if !nextHasImage && !hasImage && imageLayer.contents == nil { return }
        hasImage = nextHasImage
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = cgImage
        placeholderLayer.isHidden = nextHasImage
        imageLayer.backgroundColor = nextHasImage ? NSColor.clear.cgColor : placeholderBgColor
        CATransaction.commit()
    }

    func cancelLoad() {
        loadTask?.cancel()
        loadTask = nil
    }

    deinit {
        loadTask?.cancel()
    }
}

/// Lightweight clickable pure-`CALayer` button (no `NSButtonCell` rollover tracking areas).
final class AppKitLayerButton: NSView {
    private let bgLayer = CALayer()
    private let contentLayer = CALayer()
    private var renderedKey: String?
    private var mouseDownPoint: NSPoint?

    var title: String = "" { didSet { if title != oldValue { render(force: true) } } }
    var symbolName: String? { didSet { if symbolName != oldValue { render(force: true) } } }
    var symbolPosition: SymbolPosition = .leading { didSet { if symbolPosition != oldValue { render(force: true) } } }
    var font: NSFont = NSFont.systemFont(ofSize: NSFont.systemFontSize) { didSet { render(force: true) } }
    var symbolPointSize: CGFloat = 13 { didSet { render(force: true) } }
    var symbolWeight: NSFont.Weight = .medium { didSet { render(force: true) } }
    var foregroundColorProvider: () -> NSColor = { .labelColor }
    var backgroundColorProvider: (() -> NSColor)?
    var borderColorProvider: (() -> NSColor)?
    var borderWidth: CGFloat = 0
    var cornerRadius: CGFloat?
    var isEnabled: Bool = true { didSet { if isEnabled != oldValue { render(force: true) } } }
    var dimsWhenDisabled: Bool = true { didSet { if dimsWhenDisabled != oldValue { render(force: true) } } }
    var onTap: (() -> Void)?

    enum SymbolPosition { case leading, trailing }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.addSublayer(bgLayer)
        contentLayer.contentsGravity = .center
        layer?.addSublayer(contentLayer)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgLayer.frame = bounds
        bgLayer.cornerRadius = cornerRadius ?? (min(bounds.width, bounds.height) * 0.5)
        contentLayer.frame = bounds
        CATransaction.commit()
        render(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render(force: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        render(force: false)
    }

    func refreshAppearance() {
        render(force: true)
    }

    private func render(force: Bool) {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = "\(Int(size.width))x\(Int(size.height)):\(title):\(symbolName ?? ""):\(effectiveAppearance.name.rawValue):\(Int(scale * 10)):\(isEnabled)"
        if !force, renderedKey == key { return }
        renderedKey = key

        let pxW = max(1, Int(ceil(size.width * scale)))
        let pxH = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgLayer.backgroundColor = backgroundColorProvider?().cgColor ?? NSColor.clear.cgColor
            bgLayer.borderWidth = borderWidth
            bgLayer.borderColor = borderColorProvider?().cgColor
            CATransaction.commit()

            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

            let baseColor = foregroundColorProvider()
            let color = (isEnabled || !dimsWhenDisabled) ? baseColor : baseColor.withAlphaComponent(0.35)
            let attrTitle = title.isEmpty ? nil : NSAttributedString(string: title, attributes: [
                .font: font,
                .foregroundColor: color,
            ])
            let textSize = attrTitle?.size() ?? .zero
            let symbol = symbolName.flatMap {
                NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight))
            }
            let symSize = symbol?.size ?? .zero
            let gap: CGFloat = (symbol != nil && attrTitle != nil) ? 4 : 0
            let totalW = symSize.width + gap + textSize.width
            let startX = (size.width - totalW) * 0.5

            if symbolPosition == .leading {
                if let symbol {
                    let rect = CGRect(x: startX, y: (size.height - symSize.height) * 0.5, width: symSize.width, height: symSize.height)
                    symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    color.set(); rect.fill(using: .sourceAtop)
                }
                if let attrTitle {
                    let rect = CGRect(x: startX + symSize.width + gap, y: (size.height - textSize.height) * 0.5, width: textSize.width, height: textSize.height)
                    attrTitle.draw(in: rect)
                }
            } else {
                if let attrTitle {
                    let rect = CGRect(x: startX, y: (size.height - textSize.height) * 0.5, width: textSize.width, height: textSize.height)
                    attrTitle.draw(in: rect)
                }
                if let symbol {
                    let rect = CGRect(x: startX + textSize.width + gap, y: (size.height - symSize.height) * 0.5, width: symSize.width, height: symSize.height)
                    symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    color.set(); rect.fill(using: .sourceAtop)
                }
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.contentsScale = scale
        contentLayer.contents = rep.cgImage
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        layer?.opacity = 0.72
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, mouseDownPoint != nil else { return }
        let pt = convert(event.locationInWindow, from: nil)
        layer?.opacity = bounds.contains(pt) ? 0.72 : 1.0
    }

    override func mouseUp(with event: NSEvent) {
        layer?.opacity = 1.0
        guard isEnabled, let down = mouseDownPoint else { return }
        mouseDownPoint = nil
        let up = convert(event.locationInWindow, from: nil)
        if bounds.contains(up), hypot(up.x - down.x, up.y - down.y) < 10 {
            onTap?()
        }
    }
}

/// Top-center capsule toast notice matching `RootView.noticeBanner`.
final class AppKitToastBannerView: NSView {
    private let glass = NativeGlassContainer(shape: .capsule)
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        addSubview(glass)

        label.font = NSFont.preferredFont(forTextStyle: .callout)
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        glass.contentContainer.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setMessage(_ message: String?) {
        guard let message, !message.isEmpty else {
            isHidden = true
            return
        }
        label.stringValue = message
        isHidden = false
        needsLayout = true
    }

    func fittingBannerSize(maxWidth: CGFloat) -> CGSize {
        let textSize = label.sizeThatFits(NSSize(width: max(120, maxWidth - 36), height: 28))
        return CGSize(width: ceil(textSize.width) + 36, height: ceil(textSize.height) + 20)
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        let textSize = label.sizeThatFits(NSSize(width: max(80, bounds.width - 36), height: bounds.height))
        label.frame = CGRect(
            x: 18, y: (bounds.height - textSize.height) * 0.5,
            width: max(0, bounds.width - 36), height: textSize.height)
    }
}

/// Reusable empty/error state view (replaces SwiftUI `ContentUnavailableView`).
final class AppKitEmptyStateView: FlippedView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let actionButton = NSButton(title: "", target: nil, action: nil)
    private var actionHandler: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.contentTintColor = .secondaryLabelColor
        addSubview(iconView)

        titleLabel.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        addSubview(titleLabel)

        detailLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.maximumNumberOfLines = 3
        addSubview(detailLabel)

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .large
        actionButton.target = self
        actionButton.action = #selector(handleAction)
        addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(symbol: String, title: String, detail: String, buttonTitle: String?, prominent: Bool = false, action: (() -> Void)? = nil) {
        let config = NSImage.SymbolConfiguration(pointSize: 38, weight: .light)
        iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(config)
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        actionHandler = action
        if let buttonTitle {
            actionButton.title = buttonTitle
            actionButton.bezelColor = prominent ? .controlAccentColor : nil
            actionButton.isHidden = false
        } else {
            actionButton.isHidden = true
        }
        needsLayout = true
    }

    @objc private func handleAction() { actionHandler?() }

    override func layout() {
        super.layout()
        let contentW = min(380, max(200, bounds.width - 48))
        let iconSize: CGFloat = 46
        let titleH: CGFloat = 24
        let detailSize = detailLabel.sizeThatFits(NSSize(width: contentW, height: 80))
        let buttonSize = actionButton.isHidden ? .zero : actionButton.fittingSize
        let totalH = iconSize + 12 + titleH + 6 + detailSize.height + (actionButton.isHidden ? 0 : 16 + buttonSize.height)
        var y = max(24, (bounds.height - totalH) * 0.5)

        iconView.frame = CGRect(x: (bounds.width - iconSize) * 0.5, y: y, width: iconSize, height: iconSize)
        y += iconSize + 12
        titleLabel.frame = CGRect(x: (bounds.width - contentW) * 0.5, y: y, width: contentW, height: titleH)
        y += titleH + 6
        detailLabel.frame = CGRect(x: (bounds.width - contentW) * 0.5, y: y, width: contentW, height: detailSize.height)
        y += detailSize.height + 16
        if !actionButton.isHidden {
            actionButton.frame = CGRect(x: (bounds.width - buttonSize.width) * 0.5, y: y, width: buttonSize.width, height: buttonSize.height)
        }
    }
}

/// Pure AppKit helper to render crisp `@2x` text into a `CGImage` for `CALayer.contents`.
@MainActor
enum AppKitTextRasterizer {
    static func render(
        text: String,
        font: NSFont,
        color: NSColor,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        maxLines: Int = 1,
        scale: CGFloat,
        appearance: NSAppearance
    ) -> (image: CGImage, size: CGSize)? {
        guard maxWidth > 1, maxHeight > 1 else { return nil }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        let ns = text as NSString
        let options: NSString.DrawingOptions = maxLines == 1
            ? [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            : [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
        let measured = ns.boundingRect(
            with: CGSize(width: maxWidth, height: maxHeight),
            options: options, attributes: attrs)
        let size = CGSize(width: min(maxWidth, ceil(measured.width) + 2), height: min(maxHeight, ceil(measured.height) + 2))
        guard size.width > 1, size.height > 1 else { return nil }

        let pxW = max(1, Int(ceil(size.width * scale)))
        let pxH = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size

        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
            ctx.cgContext.translateBy(x: 0, y: size.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)
            ns.draw(with: CGRect(origin: .zero, size: size), options: options, attributes: attrs)
        }
        guard let cg = rep.cgImage else { return nil }
        return (cg, size)
    }
}


func durationText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let value = Int(seconds)
    return String(format: "%d:%02d", value / 60, value % 60)
}
