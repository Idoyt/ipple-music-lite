import AppKit
import MusicCore
import QuartzCore

/// Caches pre-rendered `@2x` Liquid Glass optical overlay textures (curved dome specular sheen,
/// internal caustic bounce, prismatic Fresnel outer rim, and inner bevel ridge) per card size so
/// both resting scroll compositing and track-change GPU animations incur zero CPU draw cost.
@MainActor
private enum LiquidGlassCardOverlayCache {
    private struct Key: Hashable {
        let side: Int
        let radiusTenths: Int
        let bezelTenths: Int
        let scaleTenths: Int
    }

    private static var cache: [Key: CGImage] = [:]

    static func overlayImage(side: CGFloat, cornerRadius: CGFloat, bezelInset: CGFloat, scale: CGFloat) -> CGImage? {
        let resolvedScale = max(1, scale.isFinite ? scale : 2)
        let key = Key(
            side: Int(side.rounded()),
            radiusTenths: Int((cornerRadius * 10).rounded()),
            bezelTenths: Int((bezelInset * 10).rounded()),
            scaleTenths: Int((resolvedScale * 10).rounded())
        )
        if let existing = cache[key] { return existing }

        let size = CGSize(width: side, height: side)
        let pxW = max(1, Int(ceil(size.width * resolvedScale)))
        let pxH = max(1, Int(ceil(size.height * resolvedScale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let ctx = nsCtx.cgContext
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)

        let rect = CGRect(origin: .zero, size: size)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let outerPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        ctx.saveGState()
        ctx.addPath(outerPath)
        ctx.clip()

        // 1. Diagonal curved liquid-glass sheen across the lens face.
        if let sheenGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.24),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11),
            ] as CFArray,
            locations: [0.0, 0.24, 0.52, 0.78, 1.0])
        {
            ctx.drawLinearGradient(
                sheenGradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: side, y: side),
                options: [])
        }

        // 2. Curved top-left specular dome highlight (wet glass curvature catchlight).
        if let topGlow = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.36),
                CGColor(srgbRed: 0.90, green: 0.97, blue: 1.0, alpha: 0.12),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            ] as CFArray,
            locations: [0.0, 0.45, 1.0])
        {
            ctx.saveGState()
            ctx.translateBy(x: side * 0.24, y: side * 0.10)
            ctx.scaleBy(x: 1.35, y: 0.72)
            ctx.drawRadialGradient(
                topGlow,
                startCenter: .zero, startRadius: 0,
                endCenter: .zero, endRadius: side * 0.48,
                options: [])
            ctx.restoreGState()
        }

        // 3. Soft bottom-right internal caustic bounce light.
        if let bottomBounce = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1, green: 0.98, blue: 0.96, alpha: 0.22),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.0),
            ] as CFArray,
            locations: [0.0, 0.5, 1.0])
        {
            ctx.saveGState()
            ctx.translateBy(x: side * 0.84, y: side * 0.88)
            ctx.scaleBy(x: 1.15, y: 0.85)
            ctx.drawRadialGradient(
                bottomBounce,
                startCenter: .zero, startRadius: 0,
                endCenter: .zero, endRadius: side * 0.36,
                options: [])
            ctx.restoreGState()
        }

        // 4. Inner glass bevel ridge separating crisp cover art from the refractive bezel.
        let innerRect = rect.insetBy(dx: bezelInset, dy: bezelInset)
        let innerRadius = max(2, cornerRadius - bezelInset)
        let innerPath = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(innerPath)
        ctx.setLineWidth(0.9)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let innerRim = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.52),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.12),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28),
            ] as CFArray,
            locations: [0.0, 0.55, 1.0])
        {
            ctx.drawLinearGradient(innerRim, start: CGPoint(x: 0, y: 0), end: CGPoint(x: side, y: side), options: [])
        }
        ctx.restoreGState()

        // 5. Outer prismatic Fresnel specular rim stroke (Liquid Glass signature edge refraction).
        let outerStrokeRect = rect.insetBy(dx: 0.8, dy: 0.8)
        let outerStrokeRadius = max(2, cornerRadius - 0.8)
        let outerStrokePath = CGPath(
            roundedRect: outerStrokeRect, cornerWidth: outerStrokeRadius, cornerHeight: outerStrokeRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(outerStrokePath)
        ctx.setLineWidth(1.6)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        if let fresnelGradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 0.94),
                CGColor(srgbRed: 0.84, green: 0.94, blue: 1.00, alpha: 0.46),
                CGColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 0.18),
                CGColor(srgbRed: 1.00, green: 0.92, blue: 0.88, alpha: 0.36),
                CGColor(srgbRed: 1.00, green: 1.00, blue: 1.00, alpha: 0.66),
            ] as CFArray,
            locations: [0.0, 0.26, 0.52, 0.80, 1.0])
        {
            ctx.drawLinearGradient(
                fresnelGradient,
                start: CGPoint(x: 0, y: 0),
                end: CGPoint(x: side, y: side),
                options: [])
        }
        ctx.restoreGState()

        ctx.restoreGState()

        guard let image = rep.cgImage else { return nil }
        cache[key] = image
        return image
    }
}

/// A single stacked album card rendered as a thick curved Liquid Glass tile:
/// ambient contact shadow -> magnified blurred refracted glass bezel -> translucent frosted sheen ->
/// crisp inner artwork -> statically cached specular & Fresnel optical overlay.
@MainActor
private final class LiquidGlassCoverCardLayer: CALayer {
    static let cardSide: CGFloat = 94
    static let outerRadius: CGFloat = 13.0
    static let bezelInset: CGFloat = 2.8

    private let glassShellLayer = CALayer()
    private let refractedRimLayer = CALayer()
    private let frostedBezelTintLayer = CAGradientLayer()
    private let artworkLayer = CALayer()
    private let specularOverlayLayer = CALayer()

    private var lastOverlayScale: CGFloat = 0

    init(scale: CGFloat = 2) {
        super.init()
        let side = Self.cardSide
        let cornerRadius = Self.outerRadius
        let bezelInset = Self.bezelInset

        bounds = CGRect(x: 0, y: 0, width: side, height: side)
        shadowColor = NSColor.black.cgColor
        shadowOpacity = 0.40
        shadowRadius = 10
        shadowOffset = CGSize(width: 2, height: 6)
        shadowPath = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

        glassShellLayer.frame = bounds
        glassShellLayer.cornerRadius = cornerRadius
        glassShellLayer.cornerCurve = .continuous
        glassShellLayer.masksToBounds = true
        glassShellLayer.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        addSublayer(glassShellLayer)

        // Zoomed blurred cover refracts artwork color through the outer curved glass bezel.
        refractedRimLayer.frame = bounds.insetBy(dx: -side * 0.12, dy: -side * 0.12)
        refractedRimLayer.contentsGravity = .resizeAspectFill
        refractedRimLayer.opacity = 0.92
        glassShellLayer.addSublayer(refractedRimLayer)

        frostedBezelTintLayer.frame = bounds
        frostedBezelTintLayer.startPoint = CGPoint(x: 0, y: 0)
        frostedBezelTintLayer.endPoint = CGPoint(x: 1, y: 1)
        frostedBezelTintLayer.colors = [
            NSColor.white.withAlphaComponent(0.42).cgColor,
            NSColor.white.withAlphaComponent(0.14).cgColor,
            NSColor.white.withAlphaComponent(0.28).cgColor,
        ]
        frostedBezelTintLayer.locations = [0.0, 0.52, 1.0]
        glassShellLayer.addSublayer(frostedBezelTintLayer)

        let innerRect = bounds.insetBy(dx: bezelInset, dy: bezelInset)
        artworkLayer.frame = innerRect
        artworkLayer.cornerRadius = max(2, cornerRadius - bezelInset)
        artworkLayer.cornerCurve = .continuous
        artworkLayer.masksToBounds = true
        artworkLayer.contentsGravity = .resizeAspectFill
        artworkLayer.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        glassShellLayer.addSublayer(artworkLayer)

        specularOverlayLayer.frame = bounds
        specularOverlayLayer.contentsGravity = .resize
        glassShellLayer.addSublayer(specularOverlayLayer)

        updateBackingScale(scale)
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updateBackingScale(_ scale: CGFloat) {
        let resolved = max(1, scale.isFinite ? scale : 2)
        guard abs(lastOverlayScale - resolved) > 0.05 else { return }
        lastOverlayScale = resolved
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentsScale = resolved
        glassShellLayer.contentsScale = resolved
        artworkLayer.contentsScale = resolved
        specularOverlayLayer.contentsScale = resolved
        specularOverlayLayer.contents = LiquidGlassCardOverlayCache.overlayImage(
            side: Self.cardSide, cornerRadius: Self.outerRadius, bezelInset: Self.bezelInset, scale: resolved)
        CATransaction.commit()
    }

    func setArtwork(_ item: RecommendationArtworkItem?) {
        let cgImage = item?.image?.cgImage
        let refracted = cgImage.flatMap { fastBlurredCGImage($0, maxDimension: 96, kernelWidth: 11) } ?? cgImage
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artworkLayer.contents = cgImage
        artworkLayer.opacity = AppKitAccessibility.reduceTransparency ? 1.0 : 0.94
        refractedRimLayer.contents = refracted
        CATransaction.commit()
    }
}

/// Pure AppKit + CoreAnimation artwork scene for「猜你喜欢」and「每日推荐」:
/// reproduces the exact 2-card angled poker fan (`-9°` / `+9°`) and synchronized 0.44s
/// forward/backward card-swap + sweeping background choreography from `RecommendationMotion`
/// entirely on the GPU via `CAAnimationGroup` (zero timers, zero SwiftUI), upgraded with
/// Liquid Glass cover tiles.
final class AppKitRecommendationArtworkView: NSView {
    private static let transitionDuration: CFTimeInterval = 0.44
    private static let transitionCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.48, 0.34, 1.0)

    private let baseColorLayer = CALayer()
    private let backgroundStageLayer = CALayer()
    private let scrimLayer = CAGradientLayer()
    private let badgeLayer = CALayer()
    private let cardStageLayer = CALayer()

    // Resting layers (exactly 2 cards + 1 background at rest)
    private let restingBgLayer = CALayer()
    private let rearCard = LiquidGlassCoverCardLayer()
    private let frontCard = LiquidGlassCoverCardLayer()

    // Transient layers alive only during a 0.44s track-switch animation
    private var transitionLayers: [CALayer] = []
    private var transitionToken: UUID?
    private var displayed: RecommendationArtworkSnapshot?
    private var pending: RecommendationArtworkSnapshot?

    private var displayedBadgeKey: String?
    private var currentBadge: String = ""
    private var currentSymbol: String = "sparkles"
    private var isHovered = false
    private var isAnimatingTransition: Bool { transitionToken != nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        baseColorLayer.backgroundColor = NSColor.black.withAlphaComponent(0.1).cgColor
        layer?.addSublayer(baseColorLayer)

        backgroundStageLayer.masksToBounds = true
        layer?.addSublayer(backgroundStageLayer)

        configureBackgroundLayer(restingBgLayer)
        backgroundStageLayer.addSublayer(restingBgLayer)

        scrimLayer.startPoint = CGPoint(x: 0, y: 0.5)
        scrimLayer.endPoint = CGPoint(x: 1, y: 0.5)
        scrimLayer.colors = [
            NSColor.black.withAlphaComponent(0.65).cgColor,
            NSColor.black.withAlphaComponent(0.12).cgColor,
        ]
        layer?.addSublayer(scrimLayer)

        badgeLayer.contentsGravity = .topLeft
        layer?.addSublayer(badgeLayer)

        layer?.addSublayer(cardStageLayer)
        cardStageLayer.addSublayer(rearCard)
        cardStageLayer.addSublayer(frontCard)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func configureBackgroundLayer(_ bg: CALayer) {
        bg.contentsGravity = .resizeAspectFill
        bg.masksToBounds = true
    }

    private var stackCenter: CGPoint {
        CGPoint(x: bounds.width - 90, y: bounds.height * 0.5)
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        baseColorLayer.frame = bounds
        backgroundStageLayer.frame = bounds
        scrimLayer.frame = bounds
        cardStageLayer.frame = bounds

        let badgeH: CGFloat = 68
        badgeLayer.frame = CGRect(x: 20, y: (bounds.height - badgeH) * 0.5, width: 136, height: badgeH)

        if !isAnimatingTransition {
            restingBgLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            restingBgLayer.bounds = bounds
            restingBgLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            restingBgLayer.transform = CATransform3DIdentity
        }
        CATransaction.commit()

        rearCard.updateBackingScale(scale)
        frontCard.updateBackingScale(scale)
        if !isAnimatingTransition {
            applyRestingCardPoses(animated: false)
        }
        renderBadge(force: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        rearCard.updateBackingScale(scale)
        frontCard.updateBackingScale(scale)
        renderBadge(force: false)
        if window == nil {
            settle(on: pending ?? displayed)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        rearCard.updateBackingScale(scale)
        frontCard.updateBackingScale(scale)
        renderBadge(force: true)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        guard !isAnimatingTransition else { return }
        applyRestingCardPoses(animated: !AppKitAccessibility.reduceMotion && window != nil)
    }

    func update(
        snapshot: RecommendationArtworkSnapshot?,
        badge: String,
        symbol: String,
        animate: Bool,
        isActive: Bool
    ) {
        currentBadge = badge
        currentSymbol = symbol
        renderBadge(force: false)

        if !isActive || !animate || AppKitAccessibility.reduceMotion {
            if isAnimatingTransition {
                settle(on: snapshot ?? pending ?? displayed)
            } else if snapshot?.identity != displayed?.identity {
                settle(on: snapshot)
            }
            return
        }

        accept(snapshot, animate: animate, isActive: isActive)
    }

    private func accept(_ snapshot: RecommendationArtworkSnapshot?, animate: Bool, isActive: Bool) {
        guard let snapshot else {
            if displayed != nil { settle(on: nil) }
            return
        }
        guard snapshot.identity != (pending?.identity ?? displayed?.identity) else { return }

        guard animate, isActive, !AppKitAccessibility.reduceMotion, window != nil, !bounds.isEmpty,
              let previous = displayed
        else {
            settle(on: snapshot)
            return
        }

        // Refreshing only the upcoming rear song must not rotate the current background or cards.
        if previous.current.track.id == snapshot.current.track.id {
            if isAnimatingTransition {
                pending = snapshot
            } else {
                settle(on: snapshot)
            }
            return
        }

        // Coalesce rapid skips rather than resetting an in-flight card rotation mid-air.
        if isAnimatingTransition {
            pending = snapshot
            return
        }

        startTransition(from: previous, to: snapshot)
    }

    private func settle(on snapshot: RecommendationArtworkSnapshot?) {
        clearTransitionLayers()
        pending = nil
        displayed = snapshot

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restingBgLayer.isHidden = false
        restingBgLayer.contents = snapshot?.current.image?.cgImage
        restingBgLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        restingBgLayer.bounds = bounds
        restingBgLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        restingBgLayer.transform = CATransform3DIdentity
        restingBgLayer.opacity = 1

        frontCard.isHidden = false
        frontCard.setArtwork(snapshot?.current)
        rearCard.isHidden = snapshot?.next == nil
        rearCard.setArtwork(snapshot?.next)
        CATransaction.commit()

        applyRestingCardPoses(animated: false)
    }

    private func clearTransitionLayers() {
        transitionToken = nil
        for layer in transitionLayers {
            layer.removeAllAnimations()
            layer.removeFromSuperlayer()
        }
        transitionLayers.removeAll()
    }

    // MARK: - Resting 2-Card Angled Poker Fan

    private func applyRestingCardPoses(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let c = stackCenter
        let frontPos = CGPoint(x: c.x - 17 + (isHovered ? -3 : 0), y: c.y + 5 + (isHovered ? 1 : 0))
        let frontAngle: CGFloat = (isHovered ? -11.5 : -9.0) * .pi / 180
        let frontScale: CGFloat = isHovered ? 1.025 : 1.0

        let rearPos = CGPoint(x: c.x + 17 + (isHovered ? 4 : 0), y: c.y - 5 + (isHovered ? -1 : 0))
        let rearAngle: CGFloat = (isHovered ? 12.0 : 9.0) * .pi / 180
        let rearScale: CGFloat = isHovered ? 0.96 : 0.94

        applyCardRestingPose(frontCard, pos: frontPos, angle: frontAngle, scale: frontScale, zPosition: 3, animated: animated)
        applyCardRestingPose(rearCard, pos: rearPos, angle: rearAngle, scale: rearScale, zPosition: 0, animated: animated)
    }

    private func applyCardRestingPose(
        _ card: CALayer, pos: CGPoint, angle: CGFloat, scale: CGFloat, zPosition: CGFloat, animated: Bool
    ) {
        var target = CATransform3DIdentity
        target = CATransform3DRotate(target, angle, 0, 0, 1)
        target = CATransform3DScale(target, scale, scale, 1)

        if animated {
            let fromPos = card.presentation()?.position ?? card.position
            let fromTransform = card.presentation()?.transform ?? card.transform

            let posAnim = CASpringAnimation(keyPath: "position")
            posAnim.fromValue = NSValue(point: fromPos)
            posAnim.toValue = NSValue(point: pos)
            posAnim.mass = 1.0
            posAnim.stiffness = 260
            posAnim.damping = 24
            posAnim.duration = posAnim.settlingDuration

            let transAnim = CASpringAnimation(keyPath: "transform")
            transAnim.fromValue = NSValue(caTransform3D: fromTransform)
            transAnim.toValue = NSValue(caTransform3D: target)
            transAnim.mass = 1.0
            transAnim.stiffness = 260
            transAnim.damping = 24
            transAnim.duration = transAnim.settlingDuration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            card.position = pos
            card.transform = target
            card.zPosition = zPosition
            card.opacity = 1
            CATransaction.commit()

            card.add(posAnim, forKey: "hover-pos")
            card.add(transAnim, forKey: "hover-transform")
        } else {
            card.removeAnimation(forKey: "hover-pos")
            card.removeAnimation(forKey: "hover-transform")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            card.position = pos
            card.transform = target
            card.zPosition = zPosition
            card.opacity = 1
            CATransaction.commit()
        }
    }

    // MARK: - Native CoreAnimation Track-Change Choreography (mirrors RecommendationMotion)

    private func startTransition(from previous: RecommendationArtworkSnapshot, to next: RecommendationArtworkSnapshot) {
        clearTransitionLayers()
        displayed = next
        let token = UUID()
        transitionToken = token

        let backward = next.movesBackward
        let replacesRear = backward && previous.current.track.id != next.next?.track.id
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let w = bounds.width
        let h = bounds.height
        let c = stackCenter
        let duration = Self.transitionDuration
        let curve = Self.transitionCurve

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Hide resting layers while transient animated actors own the stage.
        restingBgLayer.isHidden = true
        frontCard.isHidden = true
        rearCard.isHidden = true
        CATransaction.commit()

        // --- 1. Sweeping & Rotating Backgrounds ---
        let outBg = CALayer()
        configureBackgroundLayer(outBg)
        outBg.contents = previous.current.image?.cgImage
        outBg.bounds = bounds

        let inBg = CALayer()
        configureBackgroundLayer(inBg)
        inBg.contents = next.current.image?.cgImage
        inBg.bounds = bounds

        if backward {
            // outgoingBackground reverses incomingBackground (topTrailing anchor, z=1)
            outBg.anchorPoint = CGPoint(x: 1, y: 0)
            outBg.zPosition = 1
            // incomingBackground reverses outgoingBackground (bottomLeading anchor, z=0)
            inBg.anchorPoint = CGPoint(x: 0, y: 1)
            inBg.zPosition = 0
            backgroundStageLayer.addSublayer(inBg)
            backgroundStageLayer.addSublayer(outBg)
        } else {
            // outgoingBackground: bottomLeading anchor (0, 1) -> sweeps down-left at -32°
            outBg.anchorPoint = CGPoint(x: 0, y: 1)
            outBg.zPosition = 0
            // incomingBackground: topTrailing anchor (1, 0) -> sweeps in from top-right +32° -> 0°
            inBg.anchorPoint = CGPoint(x: 1, y: 0)
            inBg.zPosition = 1
            backgroundStageLayer.addSublayer(outBg)
            backgroundStageLayer.addSublayer(inBg)
        }
        transitionLayers.append(contentsOf: [outBg, inBg])

        // --- 2. Stacked Liquid Glass Cards ---
        let newRearItem = backward ? previous.next : next.next
        let newRearLayer: LiquidGlassCoverCardLayer? = newRearItem.map { item in
            let card = LiquidGlassCoverCardLayer(scale: scale)
            card.setArtwork(item)
            cardStageLayer.addSublayer(card)
            transitionLayers.append(card)
            return card
        }

        let replacementRearLayer: LiquidGlassCoverCardLayer? = (replacesRear && next.next != nil) ? {
            let card = LiquidGlassCoverCardLayer(scale: scale)
            card.setArtwork(next.next)
            cardStageLayer.addSublayer(card)
            transitionLayers.append(card)
            return card
        }() : nil

        let outgoingLayer = LiquidGlassCoverCardLayer(scale: scale)
        outgoingLayer.setArtwork(previous.current)
        cardStageLayer.addSublayer(outgoingLayer)
        transitionLayers.append(outgoingLayer)

        let promotedLayer = LiquidGlassCoverCardLayer(scale: scale)
        promotedLayer.setArtwork(next.current)
        cardStageLayer.addSublayer(promotedLayer)
        transitionLayers.append(promotedLayer)

        // Commit GPU animations inside one synchronized transaction.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.transitionToken == token else { return }
                let queued = self.pending
                self.pending = nil
                let wasHovered = self.isHovered
                self.isHovered = false
                self.settle(on: self.displayed)
                if let queued {
                    self.isHovered = wasHovered
                    self.accept(queued, animate: true, isActive: self.window != nil)
                } else if wasHovered {
                    self.setHovered(true)
                }
            }
        }

        // Animate backgrounds
        if backward {
            // outBg: (w, 0) -> (w + 0.9w, -0.9h), angle 0 -> +32°, opacity 1
            animateLayer(
                outBg, duration: duration, curve: curve,
                fromPos: CGPoint(x: w, y: 0), toPos: CGPoint(x: w + w * 0.9, y: -h * 0.9),
                fromAngleDeg: 0, toAngleDeg: 32,
                fromScale: 1, toScale: 1,
                opacityKeyframes: nil, zKeyframes: nil, finalZ: 1)
            // inBg: (-0.9w, h + 0.9h) -> (0, h), angle -32° -> 0°, opacity 0.7 -> 1.0
            animateLayer(
                inBg, duration: duration, curve: curve,
                fromPos: CGPoint(x: -w * 0.9, y: h + h * 0.9), toPos: CGPoint(x: 0, y: h),
                fromAngleDeg: -32, toAngleDeg: 0,
                fromScale: 1, toScale: 1,
                opacityKeyframes: ([0.7, 1.0], [0.0, 1.0]), zKeyframes: nil, finalZ: 0)
        } else {
            // outBg: (0, h) -> (-0.9w, h + 0.9h), angle 0 -> -32°, opacity 1.0 -> 0.7
            animateLayer(
                outBg, duration: duration, curve: curve,
                fromPos: CGPoint(x: 0, y: h), toPos: CGPoint(x: -w * 0.9, y: h + h * 0.9),
                fromAngleDeg: 0, toAngleDeg: -32,
                fromScale: 1, toScale: 1,
                opacityKeyframes: ([1.0, 0.7], [0.0, 1.0]), zKeyframes: nil, finalZ: 0)
            // inBg: (w + 0.9w, -0.9h) -> (w, 0), angle +32° -> 0°, opacity 1
            animateLayer(
                inBg, duration: duration, curve: curve,
                fromPos: CGPoint(x: w + w * 0.9, y: -h * 0.9), toPos: CGPoint(x: w, y: 0),
                fromAngleDeg: 32, toAngleDeg: 0,
                fromScale: 1, toScale: 1,
                opacityKeyframes: nil, zKeyframes: nil, finalZ: 1)
        }

        // Animate cards (exact offsets, rotations, scales, opacity curves & mid-flight z-order swap!)
        if backward {
            // newRearLayer (previous.next): retreats from rear (+17, -5) to offscreen (+77, -63), +9° -> +30°, scale 0.94 -> 0.82, opacity 1 -> 0
            if let newRearLayer {
                animateLayer(
                    newRearLayer, duration: duration, curve: curve,
                    fromPos: CGPoint(x: c.x + 17, y: c.y - 5), toPos: CGPoint(x: c.x + 77, y: c.y - 63),
                    fromAngleDeg: 9, toAngleDeg: 30,
                    fromScale: 0.94, toScale: 0.82,
                    opacityKeyframes: ([1.0, 0.0], [0.0, 1.0]),
                    zKeyframes: nil, finalZ: 0)
            }
            // replacementRearLayer (displayed.next when replacesRear): fades in at rear (+17, -5) during p 0.7..1.0
            if let replacementRearLayer {
                animateLayer(
                    replacementRearLayer, duration: duration, curve: curve,
                    fromPos: CGPoint(x: c.x + 17, y: c.y - 5), toPos: CGPoint(x: c.x + 17, y: c.y - 5),
                    fromAngleDeg: 9, toAngleDeg: 9,
                    fromScale: 0.94, toScale: 0.94,
                    opacityKeyframes: ([0.0, 0.0, 1.0], [0.0, 0.70, 1.0]),
                    zKeyframes: nil, finalZ: 0)
            }
            // outgoingLayer (previous.current): retreats from front (-17, +5) to rear (+17, -5), -9° -> +9°, scale 1.0 -> 0.94, z: 3 -> 1 at p=0.54
            let outOpacity: ([Float], [NSNumber])? = replacesRear ? ([1.0, 1.0, 0.0], [0.0, 0.70, 1.0]) : nil
            animateLayer(
                outgoingLayer, duration: duration, curve: curve,
                fromPos: CGPoint(x: c.x - 17, y: c.y + 5), toPos: CGPoint(x: c.x + 17, y: c.y - 5),
                fromAngleDeg: -9, toAngleDeg: 9,
                fromScale: 1.0, toScale: 0.94,
                opacityKeyframes: outOpacity,
                zKeyframes: ([3, 1, 1], [0.0, 0.54, 1.0]), finalZ: 1)
            // promotedLayer (displayed.current): sweeps back in from bottom-left (-108, +83) -> (-17, +5), -58° -> -9°, scale 0.9 -> 1.0, opacity 0 -> 1 (0..0.88), z: 1 -> 2 at p=0.54
            animateLayer(
                promotedLayer, duration: duration, curve: curve,
                fromPos: CGPoint(x: c.x - 108, y: c.y + 83), toPos: CGPoint(x: c.x - 17, y: c.y + 5),
                fromAngleDeg: -58, toAngleDeg: -9,
                fromScale: 0.90, toScale: 1.0,
                opacityKeyframes: ([0.0, 1.0, 1.0], [0.0, 0.88, 1.0]),
                zKeyframes: ([1, 2, 2], [0.0, 0.54, 1.0]), finalZ: 2)
        } else {
            // newRearLayer (displayed.next): enters from top-right (+77, -63) -> (+17, -5), +30° -> +9°, scale 0.82 -> 0.94, opacity 0 -> 1
            if let newRearLayer {
                animateLayer(
                    newRearLayer, duration: duration, curve: curve,
                    fromPos: CGPoint(x: c.x + 77, y: c.y - 63), toPos: CGPoint(x: c.x + 17, y: c.y - 5),
                    fromAngleDeg: 30, toAngleDeg: 9,
                    fromScale: 0.82, toScale: 0.94,
                    opacityKeyframes: ([0.0, 1.0], [0.0, 1.0]),
                    zKeyframes: nil, finalZ: 0)
            }
            // outgoingLayer (previous.current): flicks out (-17, +5) -> (-108, +83), -9° -> -58°, scale 1.0 -> 0.9, opacity 1 (0..0.12) -> 0, z: 2 -> 1 at p=0.46
            animateLayer(
                outgoingLayer, duration: duration, curve: curve,
                fromPos: CGPoint(x: c.x - 17, y: c.y + 5), toPos: CGPoint(x: c.x - 108, y: c.y + 83),
                fromAngleDeg: -9, toAngleDeg: -58,
                fromScale: 1.0, toScale: 0.90,
                opacityKeyframes: ([1.0, 1.0, 0.0], [0.0, 0.12, 1.0]),
                zKeyframes: ([2, 1, 1], [0.0, 0.46, 1.0]), finalZ: 1)
            // promotedLayer (displayed.current): promotes from rear (+17, -5) -> front (-17, +5), +9° -> -9°, scale 0.94 -> 1.0, z: 1 -> 3 at p=0.46
            animateLayer(
                promotedLayer, duration: duration, curve: curve,
                fromPos: CGPoint(x: c.x + 17, y: c.y - 5), toPos: CGPoint(x: c.x - 17, y: c.y + 5),
                fromAngleDeg: 9, toAngleDeg: -9,
                fromScale: 0.94, toScale: 1.0,
                opacityKeyframes: nil,
                zKeyframes: ([1, 3, 3], [0.0, 0.46, 1.0]), finalZ: 3)
        }

        CATransaction.commit()
    }

    private func animateLayer(
        _ layer: CALayer,
        duration: CFTimeInterval,
        curve: CAMediaTimingFunction,
        fromPos: CGPoint,
        toPos: CGPoint,
        fromAngleDeg: CGFloat,
        toAngleDeg: CGFloat,
        fromScale: CGFloat,
        toScale: CGFloat,
        opacityKeyframes: ([Float], [NSNumber])?,
        zKeyframes: ([CGFloat], [NSNumber])?,
        finalZ: CGFloat
    ) {
        let fromRad = fromAngleDeg * .pi / 180
        let toRad = toAngleDeg * .pi / 180

        var finalTransform = CATransform3DIdentity
        finalTransform = CATransform3DRotate(finalTransform, toRad, 0, 0, 1)
        finalTransform = CATransform3DScale(finalTransform, toScale, toScale, 1)

        // Commit resting end state on model layer so there is zero flash at completion.
        layer.position = toPos
        layer.transform = finalTransform
        layer.zPosition = finalZ
        layer.opacity = opacityKeyframes?.0.last ?? 1.0

        var animations: [CAAnimation] = []

        if fromPos != toPos {
            let pos = CABasicAnimation(keyPath: "position")
            pos.fromValue = NSValue(point: fromPos)
            pos.toValue = NSValue(point: toPos)
            pos.duration = duration
            animations.append(pos)
        }

        if fromRad != toRad {
            let rot = CABasicAnimation(keyPath: "transform.rotation.z")
            rot.fromValue = fromRad
            rot.toValue = toRad
            rot.duration = duration
            animations.append(rot)
        }

        if fromScale != toScale {
            let sc = CABasicAnimation(keyPath: "transform.scale")
            sc.fromValue = fromScale
            sc.toValue = toScale
            sc.duration = duration
            animations.append(sc)
        }

        if let (values, times) = opacityKeyframes {
            let op = CAKeyframeAnimation(keyPath: "opacity")
            op.values = values
            op.keyTimes = times
            op.calculationMode = .linear
            op.duration = duration
            animations.append(op)
        }

        if let (values, times) = zKeyframes {
            let z = CAKeyframeAnimation(keyPath: "zPosition")
            z.values = values
            z.keyTimes = times
            z.calculationMode = .discrete
            z.duration = duration
            animations.append(z)
        }

        guard !animations.isEmpty else { return }
        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = duration
        group.timingFunction = curve
        layer.add(group, forKey: "recommendation-transition")
    }

    private func renderBadge(force: Bool) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = "\(currentSymbol):\(currentBadge):\(Int(scale * 10))"
        if !force, displayedBadgeKey == key { return }
        displayedBadgeKey = key

        let size = CGSize(width: 136, height: 68)
        let pxW = Int(ceil(size.width * scale))
        let pxH = Int(ceil(size.height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        ctx.cgContext.translateBy(x: 0, y: size.height)
        ctx.cgContext.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)

        let symConfig = NSImage.SymbolConfiguration(pointSize: 28, weight: .medium)
        if let sym = NSImage(systemSymbolName: currentSymbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(symConfig)
        {
            let rect = CGRect(x: 0, y: 2, width: sym.size.width, height: sym.size.height)
            sym.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
        }
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .semibold)
        (currentBadge as NSString).draw(
            with: CGRect(x: 0, y: 44, width: size.width, height: 22),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: NSColor.white])

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        badgeLayer.contentsScale = scale
        badgeLayer.contents = rep.cgImage
        CATransaction.commit()
    }
}

/// Pure AppKit hero card for「猜你喜欢」and「每日推荐」.
final class AppKitPersonalRecommendationCard: FlippedView {
    private let store: AppStore
    private var source: SourceConnection
    private let mode: DiscoveryMode
    var onOpenDaily: (([SourceTrack]) -> Void)?
    var onDailyInvalidated: (() -> Void)?

    private let artworkView = AppKitRecommendationArtworkView()
    private let titleLayer = CALayer()
    private let playButton = AppKitLayerButton()
    private let spinner = NSProgressIndicator()

    private var isActive = true
    private var failure: String?
    private var preparing = false
    private var dateKey = QQRecommendationDay.key()
    private var playingArtwork: RecommendationArtworkSnapshot?
    private var previewArtwork: RecommendationArtworkSnapshot?
    private var lastPreviewIdentity: [String] = []
    private var lastPlayingIdentity: String?
    private var renderedTitleKey: String?
    private var mouseDownPoint: NSPoint?
    private var hoverTrackingArea: NSTrackingArea?

    private var observation: ObservationSubscription?
    private var refreshTask: Task<Void, Never>?
    private var dayBoundaryTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var playingTask: Task<Void, Never>?

    init(store: AppStore, source: SourceConnection, mode: DiscoveryMode) {
        self.store = store
        self.source = source
        self.mode = mode
        super.init(frame: CGRect(x: 0, y: 0, width: DiscoveryCardMetrics.recommendationWidth, height: DiscoveryCardMetrics.coverSize + 30))
        wantsLayer = true
        layerContentsRedrawPolicy = .never

        addSubview(artworkView)

        titleLayer.contentsGravity = .topLeft
        layer?.addSublayer(titleLayer)

        playButton.symbolPointSize = 17
        playButton.symbolWeight = .semibold
        playButton.foregroundColorProvider = { .white }
        playButton.backgroundColorProvider = { NSColor.black.withAlphaComponent(0.42) }
        playButton.borderColorProvider = { NSColor.white.withAlphaComponent(0.36) }
        playButton.borderWidth = 0.85
        playButton.setAccessibilityIdentifier("discovery.\(mode.rawValue).play-all")
        playButton.onTap = { [weak self] in self?.handlePlayButtonTap() }
        addSubview(playButton)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        addSubview(spinner)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(mode == .daily ? "查看每日推荐" : "播放猜你喜欢")
        setAccessibilityIdentifier("discovery.\(mode.rawValue).title")

        startLifecycle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        refreshTask?.cancel()
        dayBoundaryTask?.cancel()
        previewTask?.cancel()
        playingTask?.cancel()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: CGRect(x: 0, y: 0, width: DiscoveryCardMetrics.recommendationWidth, height: DiscoveryCardMetrics.coverSize),
            options: [.mouseEnteredAndExited, .activeInActiveApp],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !DiscoveryScrollRouter.isVerticalScrollingActive,
              !AppKitFloatingNavigationBar.containsWindowPoint(event.locationInWindow, in: window)
        else { return }
        artworkView.setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        artworkView.setHovered(false)
    }

    func update(source: SourceConnection, isActive: Bool) {
        let sourceChanged = self.source.ownerID != source.ownerID || self.source.id != source.id || self.source.version != source.version
        self.source = source
        let activeChanged = self.isActive != isActive
        self.isActive = isActive
        if !isActive { artworkView.setHovered(false) }
        if sourceChanged {
            failure = nil
            playingArtwork = nil
            previewArtwork = nil
            lastPreviewIdentity = []
            lastPlayingIdentity = nil
        }
        if sourceChanged || activeChanged {
            restartRefreshLoop(force: false)
            syncUI()
        }
    }

    func stop() {
        observation?.invalidate()
        observation = nil
        refreshTask?.cancel()
        dayBoundaryTask?.cancel()
        previewTask?.cancel()
        playingTask?.cancel()
    }

    override func layout() {
        super.layout()
        let w = DiscoveryCardMetrics.recommendationWidth
        let h = DiscoveryCardMetrics.coverSize
        artworkView.frame = CGRect(x: 0, y: 0, width: w, height: h)
        playButton.frame = CGRect(x: w - 12 - 42, y: h - 12 - 42, width: 42, height: 42)
        spinner.frame = CGRect(x: playButton.frame.midX - 8, y: playButton.frame.midY - 8, width: 16, height: 16)
        titleLayer.frame = CGRect(x: 0, y: h + 9, width: w, height: 22)
        renderTitle(force: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderTitle(force: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        renderTitle(force: false)
    }

    private func startLifecycle() {
        observation = ObservationSubscription { [weak self] in
            self?.syncUI()
        }
        restartRefreshLoop(force: false)
        if mode == .daily {
            dayBoundaryTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(max(1, QQRecommendationDay.nextBoundary().timeIntervalSinceNow)))
                    } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.onDailyInvalidated?()
                    self.dateKey = QQRecommendationDay.key()
                    self.restartRefreshLoop(force: false)
                    self.syncUI()
                }
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(appBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        }
    }

    @objc private func appBecameActive() {
        guard mode == .daily else { return }
        let today = QQRecommendationDay.key()
        if today != dateKey {
            onDailyInvalidated?()
            dateKey = today
            restartRefreshLoop(force: false)
            syncUI()
        }
    }

    private func restartRefreshLoop(force: Bool) {
        refreshTask?.cancel()
        guard isActive else { return }
        let src = source
        let mode = self.mode
        refreshTask = Task { @MainActor [weak self] in
            var shouldForce = force
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await self.store.refreshDiscovery(from: src, mode: mode, force: shouldForce)
                    try Task.checkCancellation()
                    self.failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    if self.store.discoveryPage(from: src, mode: mode) == nil {
                        self.failure = error.localizedDescription
                    }
                }
                self.syncUI()
                guard mode != .daily else { return }
                shouldForce = false
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }

    private var page: SourceDiscovery? {
        store.discoveryPage(from: source, mode: mode)
    }

    private var isCurrent: Bool {
        guard let current = store.player.currentTrack else { return false }
        if mode == .guessLike {
            return store.player.isPersonalRadio && current.bindings.contains { $0.sourceConnectionID == source.id }
        }
        guard !store.player.isPersonalRadio, let tracks = page?.tracks, store.player.queue.count == tracks.count else {
            return false
        }
        return zip(store.player.queue, tracks).allSatisfy { item, track in
            item.bindings.contains { $0.sourceConnectionID == source.id && $0.sourceTrackID == track.id }
        }
    }

    private var badge: String {
        guard mode == .daily else { return "为你推荐" }
        let pieces = dateKey.split(separator: "-")
        guard pieces.count == 3, let month = Int(pieces[1]), let day = Int(pieces[2]) else { return "今日精选" }
        return "\(month) 月 \(day) 日"
    }

    private var playingTrackID: String? {
        guard isActive, isCurrent else { return nil }
        return store.player.currentTrack?.bindings.first {
            $0.sourceConnectionID == source.id && $0.confirmed
        }?.sourceTrackID
    }

    private var playingNextTrackID: String? {
        let player = store.player
        guard playingTrackID != nil, let index = player.currentQueueIndex else { return nil }
        let nextIndex = index + 1
        let next =
            player.queue.indices.contains(nextIndex)
            ? player.queue[nextIndex]
            : mode == .daily && player.repeatMode == .all && player.queue.count > 1 ? player.queue.first : nil
        return next?.bindings.first {
            $0.sourceConnectionID == source.id && $0.confirmed
        }?.sourceTrackID
    }

    private func syncUI() {
        let currentPage = page
        let currentMatch = isCurrent
        let isPlaying = store.player.isPlaying

        let busy = preparing || (currentPage == nil && failure == nil)
        if busy {
            playButton.symbolName = nil
            playButton.isEnabled = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            playButton.isEnabled = true
            playButton.symbolName = failure != nil ? "arrow.clockwise" : (currentMatch && isPlaying ? "pause.fill" : "play.fill")
        }
        playButton.setAccessibilityLabel(
            failure != nil ? "重试" : (currentMatch ? (isPlaying ? "暂停" : "继续播放") : (mode == .daily ? "播放全部" : "播放猜你喜欢"))
        )

        let snap = (mode == .guessLike || currentMatch) ? (playingArtwork ?? previewArtwork) : previewArtwork
        artworkView.update(
            snapshot: snap, badge: badge, symbol: mode == .daily ? "calendar" : "sparkles",
            animate: currentMatch, isActive: isActive)

        let previewID = [source.ownerID, source.id, String(source.version), String(store.mediaCache.token()), mode == .daily ? dateKey : ""]
            + (currentPage?.tracks.prefix(2).flatMap { [$0.id, $0.coverID ?? ""] } ?? [])
        if previewID != lastPreviewIdentity {
            lastPreviewIdentity = previewID
            loadPreviewArtwork(page: currentPage)
        }

        let playingID: String? = playingTrackID.map {
            "\(store.user?.id ?? ""):\(source.id):\(source.version):\($0):\(playingNextTrackID ?? ""):\(store.mediaCache.token())"
        }
        if playingID != lastPlayingIdentity {
            lastPlayingIdentity = playingID
            if let playingID, let trackID = playingTrackID {
                loadPlayingArtwork(requestedIdentity: playingID, trackID: trackID, nextID: playingNextTrackID)
            }
        }
    }

    private func coverImage(for track: SourceTrack?) async -> DecodedCoverBitmap? {
        guard let coverID = track?.coverID, !coverID.isEmpty else { return nil }
        return await store.coverImage(sourceID: source.id, coverID: coverID, maximumPixelSize: 640)
    }

    private func preparedArtwork(
        current: SourceTrack, next: SourceTrack?, movesBackward: Bool = false
    ) async -> RecommendationArtworkSnapshot {
        async let front = coverImage(for: current)
        async let back = coverImage(for: next)
        let (f, b) = await (front, back)
        return RecommendationArtworkSnapshot(
            current: RecommendationArtworkItem(track: current, image: f),
            next: next.map { RecommendationArtworkItem(track: $0, image: b) },
            movesBackward: movesBackward)
    }

    private func loadPreviewArtwork(page: SourceDiscovery?) {
        previewTask?.cancel()
        guard let first = page?.tracks.first else {
            if mode == .daily {
                previewArtwork = nil
                syncUI()
            }
            return
        }
        let second = page?.tracks.dropFirst().first
        let src = source
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let prepared = await self.preparedArtwork(current: first, next: second)
            guard !Task.isCancelled else { return }
            self.previewArtwork = prepared
            if self.mode == .guessLike, self.playingArtwork == nil,
               let cached = self.store.cachedRadioArtwork(from: src)
            {
                let lastPlayed = await self.preparedArtwork(current: cached.current, next: cached.next)
                guard !Task.isCancelled, self.playingArtwork == nil else { return }
                self.playingArtwork = lastPlayed
            }
            self.syncUI()
        }
    }

    private func metadata(for trackID: String?) async -> SourceTrack? {
        guard let trackID else { return nil }
        if let known = playingArtwork?.current.track, known.id == trackID { return known }
        if let known = playingArtwork?.next?.track, known.id == trackID { return known }
        if mode == .guessLike, let cached = store.cachedRadioArtwork(from: source) {
            if cached.current.id == trackID { return cached.current }
            if cached.next?.id == trackID { return cached.next }
        }
        if let known = page?.tracks.first(where: { $0.id == trackID }) { return known }
        return try? await store.api.sourceTrack(id: source.id, resourceID: trackID)
    }

    private func loadPlayingArtwork(requestedIdentity: String, trackID: String, nextID: String?) {
        playingTask?.cancel()
        let movesBackward = store.player.artworkDirection == .backward
        let src = source
        playingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            async let front = self.metadata(for: trackID)
            async let back = self.metadata(for: nextID)
            let (current, next) = await (front, back)
            guard let current, current.id == trackID, !Task.isCancelled else { return }
            let nextTrack = next?.id == nextID ? next : nil
            let prepared = await self.preparedArtwork(current: current, next: nextTrack, movesBackward: movesBackward)
            guard !Task.isCancelled, self.lastPlayingIdentity == requestedIdentity else { return }
            self.playingArtwork = prepared
            if self.mode == .guessLike {
                self.store.rememberRadioArtwork(from: src, current: current, next: nextTrack)
            }
            self.syncUI()
        }
    }

    private func renderTitle(force: Bool) {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let title = mode == .daily ? "每日推荐" : "猜你喜欢"
        let key = "\(title):\(effectiveAppearance.name.rawValue):\(Int(scale * 10))"
        if !force, renderedTitleKey == key { return }
        renderedTitleKey = key
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .semibold)
        if let rendered = AppKitTextRasterizer.render(
            text: title, font: font, color: .labelColor,
            maxWidth: DiscoveryCardMetrics.recommendationWidth, maxHeight: 22, scale: scale, appearance: effectiveAppearance)
        {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            titleLayer.contentsScale = scale
            titleLayer.contents = rendered.image
            CATransaction.commit()
        }
    }

    private func handlePlayButtonTap() {
        if failure != nil {
            failure = nil
            restartRefreshLoop(force: true)
            syncUI()
        } else if isCurrent {
            Task { await store.player.togglePlayPause() }
        } else {
            play()
        }
    }

    private func open() {
        if mode == .daily { prepareDaily(openPage: true) } else { play() }
    }

    private func play() {
        guard page != nil, !preparing else { return }
        if mode == .daily {
            prepareDaily(openPage: false)
            return
        }
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.preparing = true
            self.syncUI()
            defer { self.preparing = false; self.syncUI() }
            await self.store.playPersonalRadio(from: src)
        }
    }

    private func prepareDaily(openPage: Bool) {
        guard page != nil, !preparing else { return }
        let account = store.user?.id
        let playbackRevision = store.player.playbackRevision
        let wasPlaying = store.player.isPlaying
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.preparing = true
            self.syncUI()
            defer { self.preparing = false; self.syncUI() }
            do {
                let result = try await self.store.dailyRecommendations(from: src)
                guard account == self.store.user?.id, !Task.isCancelled else { return }
                if openPage {
                    self.onOpenDaily?(result.tracks)
                } else if self.store.player.playbackRevision == playbackRevision,
                          self.store.player.isPlaying == wasPlaying
                {
                    await self.store.playSourceTracks(result.tracks, from: src)
                }
            } catch {
                guard account == self.store.user?.id, !Task.isCancelled else { return }
                self.failure = error.localizedDescription
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if playButton.frame.contains(local) { return }
        guard page != nil, !preparing else { return }
        mouseDownPoint = local
    }

    override func mouseUp(with event: NSEvent) {
        guard let down = mouseDownPoint else { return }
        mouseDownPoint = nil
        let up = convert(event.locationInWindow, from: nil)
        if bounds.contains(up), hypot(up.x - down.x, up.y - down.y) < 10 {
            open()
        }
    }
}
