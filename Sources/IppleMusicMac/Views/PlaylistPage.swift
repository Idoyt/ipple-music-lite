import AppKit
import QuartzCore

enum PlaylistBackground: String {
    case standard = "PlaylistBackground"
    case favorites = "FavoritesBackground"
    case history = "HistoryBackground"
}

struct PlaylistPageInfo {
    var title: String
    /// The playlist's own artwork takes precedence over the themed background.
    var coverID: String? = nil
    /// Optional background artwork overriding `coverID` (e.g., first track cover for charts).
    var backdropCoverID: String? = nil
    var usesCoverAsBackdrop = true
    var background: PlaylistBackground = .standard
    /// A representative track may supply the square thumbnail independently of the page background.
    var trackCoverID: String? = nil
    var owner: String? = nil
    var tags: [String] = []
    var description: String? = nil
    var trackCount: Int64? = nil
    var coverTrackID: String? = nil

    var thumbnailCoverID: String? {
        if background == .favorites, coverTrackID != nil { return trackCoverID }
        return coverID ?? trackCoverID
    }

    var effectiveBackdropCoverID: String? {
        backdropCoverID ?? (usesCoverAsBackdrop ? coverID : nil)
    }
}

enum PlaylistHeaderBlurMetrics {
    static let liveBlurRadius: CGFloat = 8.0
    static let liveBlurFadeStartInset: CGFloat = 36
    static let liveBlurExtension: CGFloat = 18
    static let liveBlurBottomZeroBuffer: CGFloat = 10
    static let liveBlurCurveExponent: CGFloat = 2.4
    static let standaloneBlurExtension: CGFloat = 36
    static let seamOverscan: CGFloat = 16

    static let surfaceFadeInset: CGFloat = 24
    static let surfaceFadeExtension: CGFloat = 140

    static func cosineAlpha(progress t: CGFloat) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        return 0.5 * (1 + cos(.pi * clamped))
    }

    static func blurGrowthFromZeroAlpha(downwardProgress t: CGFloat) -> CGFloat {
        let upward = 1 - min(max(t, 0), 1)
        return pow(upward, liveBlurCurveExponent)
    }

    static func variableBlurMask(height: CGFloat, fadeStart: CGFloat, fadeEnd: CGFloat? = nil, scale: CGFloat) -> CGImage? {
        let resolvedScale = max(1, scale.isFinite ? scale : 2)
        let pixelHeight = max(1, Int((height * resolvedScale).rounded(.up)))
        let clampedStart = max(0, min(height, fadeStart))
        let clampedEnd = max(clampedStart, min(height, fadeEnd ?? height))
        let fadeSpan = clampedEnd - clampedStart
        var pixels = [UInt8](repeating: 0, count: pixelHeight * 4)
        for row in 0..<pixelHeight {
            let yFromTop = (CGFloat(row) + 0.5) / resolvedScale
            let alpha: CGFloat
            if clampedStart >= height - 1 / resolvedScale {
                alpha = 1
            } else if yFromTop <= clampedStart {
                alpha = 1
            } else if fadeSpan <= 1 / resolvedScale || yFromTop >= clampedEnd {
                alpha = 0
            } else {
                alpha = blurGrowthFromZeroAlpha(downwardProgress: (yFromTop - clampedStart) / fadeSpan)
            }
            let byte = UInt8((alpha * 255).rounded())
            let offset = row * 4
            pixels[offset] = byte
            pixels[offset + 1] = byte
            pixels[offset + 2] = byte
            pixels[offset + 3] = byte
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(
            width: 1, height: pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// Pure, zero-tint live variable backdrop blur backed by WindowServer's `CABackdropLayer`
/// and `CAFilter("variableBlur")`, paired with a direct ease-in alpha mask on `backdropLayer.mask`
/// so the bottom edge dissolves to 0px blur AND 0 alpha with zero visible border.
final class PlaylistHeaderBlurEffectView: NSView {
    private struct FilterKey: Equatable {
        var height: Int
        var fadeStart: Int
        var fadeEnd: Int
        var scale: Int
    }

    let backdropLayer: CALayer?
    private let bottomAlphaMask = CAGradientLayer()
    private var fadeStart: CGFloat = 0
    private var topOverscan: CGFloat = 0
    private var bottomOverscan: CGFloat = 0
    private var lastFilterKey: FilterKey?

    override init(frame frameRect: NSRect) {
        if let backdropClass = NSClassFromString("CABackdropLayer") as? CALayer.Type {
            let backdrop = backdropClass.init()
            backdrop.isGeometryFlipped = false
            backdrop.backgroundColor = nil
            backdropLayer = backdrop
        } else {
            backdropLayer = nil
        }
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        layer?.backgroundColor = nil
        layer?.masksToBounds = true
        setAccessibilityElement(false)
        if let backdropLayer {
            layer?.addSublayer(backdropLayer)
        }
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func configure(fadeStart: CGFloat, topOverscan: CGFloat = 0, bottomOverscan: CGFloat = 0) {
        self.fadeStart = fadeStart
        self.topOverscan = topOverscan
        self.bottomOverscan = bottomOverscan
        updateFilterIfNeeded()
    }

    override func layout() {
        super.layout()
        updateFilterIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateFilterIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateFilterIfNeeded()
    }

    private func updateFilterIfNeeded() {
        guard let backdropLayer else { return }
        let hostFlipped = layer?.isGeometryFlipped ?? false
        let backdropY = hostFlipped ? -topOverscan : -bottomOverscan
        let backdropHeight = bounds.height + topOverscan + bottomOverscan
        let clampedFadeStart = max(0, min(backdropHeight, topOverscan + fadeStart))
        let fadesAtBottom = clampedFadeStart < backdropHeight - 0.5
        let blurFadeEnd = fadesAtBottom
            ? max(clampedFadeStart + 1, backdropHeight - PlaylistHeaderBlurMetrics.liveBlurBottomZeroBuffer)
            : backdropHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropLayer.frame = CGRect(x: 0, y: backdropY, width: bounds.width, height: backdropHeight)
        backdropLayer.isGeometryFlipped = false
        if fadesAtBottom, backdropHeight > 0 {
            bottomAlphaMask.frame = backdropLayer.bounds
            bottomAlphaMask.startPoint = CGPoint(x: 0.5, y: 1)
            bottomAlphaMask.endPoint = CGPoint(x: 0.5, y: 0)
            if backdropLayer.mask !== bottomAlphaMask { backdropLayer.mask = bottomAlphaMask }
        } else if backdropLayer.mask != nil {
            backdropLayer.mask = nil
        }
        CATransaction.commit()

        guard backdropHeight > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let key = FilterKey(
            height: Int((backdropHeight * 10).rounded()),
            fadeStart: Int((clampedFadeStart * 10).rounded()),
            fadeEnd: Int((blurFadeEnd * 10).rounded()),
            scale: Int((scale * 100).rounded())
        )
        guard key != lastFilterKey else { return }
        lastFilterKey = key

        if fadesAtBottom {
            let alphaStart = max(clampedFadeStart, blurFadeEnd - 6)
            let startFraction = max(0, min(1, alphaStart / backdropHeight))
            let steps = 12
            var colors: [CGColor] = [NSColor.white.cgColor]
            var locations: [NSNumber] = [0]
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let alpha = PlaylistHeaderBlurMetrics.cosineAlpha(progress: t)
                let location = startFraction + (1 - startFraction) * t
                colors.append(NSColor.white.withAlphaComponent(alpha).cgColor)
                locations.append(NSNumber(value: Double(location)))
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bottomAlphaMask.colors = colors
            bottomAlphaMask.locations = locations
            CATransaction.commit()
        }

        guard let mask = PlaylistHeaderBlurMetrics.variableBlurMask(
            height: backdropHeight, fadeStart: clampedFadeStart, fadeEnd: blurFadeEnd, scale: scale
        ),
              let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "variableBlur")?
                .takeUnretainedValue() as? NSObject
        else { return }
        filter.setValue(PlaylistHeaderBlurMetrics.liveBlurRadius, forKey: "inputRadius")
        filter.setValue(mask, forKey: "inputMaskImage")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        backdropLayer.backgroundColor = nil
        backdropLayer.filters = [filter]
    }
}
