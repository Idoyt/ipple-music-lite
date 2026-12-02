import AppKit
import QuartzCore
import SwiftUI

enum PlaylistBackground: String {
    case standard = "PlaylistBackground"
    case favorites = "FavoritesBackground"
    case history = "HistoryBackground"
}

/// Default workspace background shared by Discovery and pages using `.standard` background.
struct DefaultWorkspaceBackground: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(nsColor: .controlAccentColor).opacity(0.055),
                Color(nsColor: .windowBackgroundColor),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

struct PlaylistBackdropBounds: PreferenceKey {
    struct Value {
        var header: Anchor<CGRect>?
        var table: Anchor<CGRect>?
    }
    static var defaultValue: Value { Value() }
    static func reduce(value: inout Value, nextValue: () -> Value) {
        let next = nextValue()
        if let header = next.header { value.header = header }
        if let table = next.table { value.table = table }
    }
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

/// Shared playlist layout. Callers retain ownership of loading, pagination, playback and actions.
struct PlaylistPage<Actions: View, Content: View>: View {
    @Environment(\.windowToolbarClearance) private var toolbarClearance
    var sourceID: String
    var info: PlaylistPageInfo
    var isAlbum = false
    @ViewBuilder var actions: () -> Actions
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                ViewThatFits(in: .horizontal) {
                    header(coverSize: 176)
                    header(coverSize: 144)
                }
                actions().frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 28).padding(.top, max(20, toolbarClearance)).padding(.bottom, 24)
            .anchorPreference(key: PlaylistBackdropBounds.self, value: .bounds) { .init(header: $0) }
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .backgroundPreferenceValue(PlaylistBackdropBounds.self) { bounds in
            GeometryReader { geometry in
                PlaylistBackdrop(sourceID: sourceID, coverID: info.effectiveBackdropCoverID, fallback: info.background,
                                 headerBounds: bounds.header.map { geometry[$0] },
                                 tableBounds: bounds.table.map { geometry[$0] })
            }
        }
    }

    private func header(coverSize: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 20) {
            SourceCover(sourceID: sourceID, coverID: info.thumbnailCoverID, size: coverSize, sourceTrackID: info.coverTrackID)
                .accessibilityLabel("\(info.title)封面")
            VStack(alignment: .leading, spacing: 9) {
                Text(info.title).font(.system(size: 24, weight: .bold)).lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 10) {
                    if let owner = info.owner, !owner.isEmpty { Text(owner).lineLimit(1) }
                    ForEach(info.tags, id: \.self) { Text("#\($0)").lineLimit(1) }
                    if let count = info.trackCount { Text("\(count) 首歌曲").monospacedDigit() }
                }.font(.callout).foregroundStyle(.secondary)
                if let description = info.description, !description.isEmpty {
                    if isAlbum {
                        ScrollView {
                            Text(description).frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(description).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(description).accessibilityIdentifier("playlist.description")
                    }
                }
            }
            .padding(.trailing, isAlbum ? 24 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: coverSize, maxHeight: isAlbum ? coverSize : nil, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: !isAlbum)
        }
    }
}

struct PlaylistBackdrop: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @Environment(\.colorSchemeContrast) private var contrast
    let sourceID: String
    let coverID: String?
    let fallback: PlaylistBackground
    var headerBounds: CGRect? = nil
    var tableBounds: CGRect? = nil

    @State private var loaded: (id: DecodedCoverCache.Identity, bitmap: DecodedCoverBitmap)?
    private var cover: DecodedCoverCache.Identity? {
        guard let coverID, !coverID.isEmpty, !sourceID.isEmpty else { return nil }
        return store.coverIdentity(sourceID: sourceID, coverID: coverID)
    }

    private var blurredArtwork: CGImage? {
        if let loaded, loaded.id == cover {
            return PlaylistArtworkBlurCache.blurred(for: loaded.id, source: loaded.bitmap.cgImage)
        }
        return PlaylistArtworkBlurCache.blurred(fallback: fallback)
    }

    var body: some View {
        Group {
            if let cgImage = blurredArtwork {
                let surface = Color(nsColor: .windowBackgroundColor)
                Image(decorative: cgImage, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .clipped()
                    .overlay(alignment: .topLeading) {
                        GeometryReader { geometry in
                            let headerOpacity = PlaylistHeaderBlurMetrics.headerSurfaceOpacity(for: contrast)
                            let bodyOpacity = PlaylistHeaderBlurMetrics.bodySurfaceOpacity(for: contrast)
                            if let bounds = headerBounds ?? tableBounds, geometry.size.height > 0 {
                                let bottom = tableBounds.map { $0.minY + QQVirtualTrackList.headerHeight } ?? bounds.maxY
                                let fadeStart = max(0, bottom - PlaylistHeaderBlurMetrics.surfaceFadeInset)
                                let fadeEnd = min(geometry.size.height, bottom + PlaylistHeaderBlurMetrics.surfaceFadeExtension)
                                let startFraction = max(0, min(1, fadeStart / geometry.size.height))
                                let endFraction = max(startFraction, min(1, fadeEnd / geometry.size.height))
                                LinearGradient(
                                    stops: PlaylistHeaderBlurMetrics.cosineSurfaceStops(
                                        surface: surface,
                                        fromOpacity: headerOpacity,
                                        toOpacity: bodyOpacity,
                                        startLocation: startFraction,
                                        endLocation: endFraction
                                    ),
                                    startPoint: .top, endPoint: .bottom
                                )
                                // Match the top section's backdrop blur to the top of the list header so they meet seamlessly.
                                if let tableBounds {
                                    let topHeight = max(0, tableBounds.minY - bounds.minY)
                                    if topHeight > 0 {
                                        PlaylistHeaderBlurView(
                                            fadeStart: topHeight + PlaylistHeaderBlurMetrics.seamOverscan,
                                            bottomOverscan: PlaylistHeaderBlurMetrics.seamOverscan,
                                            isActive: workspaceIsActive
                                        )
                                        .frame(width: geometry.size.width, height: topHeight)
                                        .offset(y: bounds.minY)
                                    }
                                } else {
                                    let blurEnd = min(geometry.size.height, bounds.maxY + PlaylistHeaderBlurMetrics.standaloneBlurExtension)
                                    let blurHeight = max(0, blurEnd - bounds.minY)
                                    let blurFadeStart = max(0, min(blurHeight, bounds.maxY - 12 - bounds.minY))
                                    if blurHeight > 0 {
                                        PlaylistHeaderBlurView(fadeStart: blurFadeStart, isActive: workspaceIsActive)
                                            .frame(width: geometry.size.width, height: blurHeight)
                                            .offset(y: bounds.minY)
                                    }
                                }
                            } else {
                                LinearGradient(
                                    colors: [surface.opacity(headerOpacity), surface.opacity(bodyOpacity)],
                                    startPoint: .top, endPoint: .bottom
                                )
                            }
                        }
                    }
            } else {
                DefaultWorkspaceBackground()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: workspaceIsActive ? cover : nil) {
            guard workspaceIsActive else { return }
            guard let cover else { loaded = nil; return }
            guard loaded?.id != cover else { return }
            loaded = nil
            let bitmap = await store.coverImage(sourceID: sourceID, coverID: cover.coverID, maximumPixelSize: 640)
            if let bitmap, !Task.isCancelled { loaded = (cover, bitmap) }
        }
    }
}

enum PlaylistHeaderBlurMetrics {
    /// Light, pure live variable backdrop blur (zero background color / tint) shared identically
    /// across the top header and the track list column header with a constant height.
    /// Row 0 of `inputMaskImage` is visual top (`255` = full blur); viewed from the bottom upward,
    /// blur starts seamlessly from `0` at `y = 54pt` and grows slow-first, then fast (`pow(u, 2.4)`)
    /// up to full blur, followed below by a `10pt` zero-blur buffer (`54..64pt`).
    static let liveBlurRadius: CGFloat = 8.0
    static let liveBlurFadeStartInset: CGFloat = 36
    static let liveBlurExtension: CGFloat = 18
    static let liveBlurBottomZeroBuffer: CGFloat = 10
    static let liveBlurCurveExponent: CGFloat = 2.4
    static let standaloneBlurExtension: CGFloat = 36
    static let seamOverscan: CGFloat = 16

    /// Wide, cosine-eased surface opacity transition from airy transparent header to legible list body.
    static let surfaceFadeInset: CGFloat = 24
    static let surfaceFadeExtension: CGFloat = 140

    static func headerSurfaceOpacity(for contrast: ColorSchemeContrast) -> Double {
        contrast == .increased ? 0.72 : 0.28
    }

    static func bodySurfaceOpacity(for contrast: ColorSchemeContrast) -> Double {
        contrast == .increased ? 0.92 : 0.76
    }

    static func cosineAlpha(progress t: CGFloat) -> CGFloat {
        let clamped = min(max(t, 0), 1)
        return 0.5 * (1 + cos(.pi * clamped))
    }

    /// Slow-first, then fast (ease-in) blur growth starting from `0` at the bottom (`t = 1`)
    /// up to `1` at the top (`t = 0`), where `t` is downward progress from `fadeStart` to `fadeEnd`.
    static func blurGrowthFromZeroAlpha(downwardProgress t: CGFloat) -> CGFloat {
        let upward = 1 - min(max(t, 0), 1)
        return pow(upward, liveBlurCurveExponent)
    }

    static func cosineSurfaceStops(
        surface: Color,
        fromOpacity: Double,
        toOpacity: Double,
        startLocation: CGFloat,
        endLocation: CGFloat,
        steps: Int = 12
    ) -> [Gradient.Stop] {
        let start = min(max(startLocation, 0), 1)
        let end = min(max(endLocation, start), 1)
        var stops: [Gradient.Stop] = [.init(color: surface.opacity(fromOpacity), location: 0)]
        guard end > start, steps > 0 else {
            stops.append(.init(color: surface.opacity(toOpacity), location: 1))
            return stops
        }
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let ease = 1 - cosineAlpha(progress: t)
            let opacity = fromOpacity + (toOpacity - fromOpacity) * Double(ease)
            let location = start + (end - start) * t
            stops.append(.init(color: surface.opacity(opacity), location: location))
        }
        if end < 1 {
            stops.append(.init(color: surface.opacity(toOpacity), location: 1))
        }
        return stops
    }

    /// 1px-wide top-to-bottom ease-in (slow-then-fast) mask for `CAFilter("variableBlur")` on a non-flipped `CABackdropLayer`:
    /// `CGImage` row 0 = visual top (`255` full blur), decaying slow-then-fast to `0` by `fadeEnd` (leaving a zero-blur buffer
    /// before the bottom edge of the backdrop layer so no edge clamp can ever appear).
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
            // backdropLayer is non-flipped: y=1 is visual top, y=0 is visual bottom.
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
            // Dissolve compositing alpha smoothly across the near-zero tail and zero-blur buffer so the
            // blurred region stays 100% optical (no ghosting) while the bottom edge has zero visible seam.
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

private struct PlaylistHeaderBlurView: NSViewRepresentable {
    var fadeStart: CGFloat
    var topOverscan: CGFloat = 0
    var bottomOverscan: CGFloat = 0
    var isActive: Bool = true

    func makeNSView(context: Context) -> PlaylistHeaderBlurEffectView {
        let view = PlaylistHeaderBlurEffectView()
        view.isHidden = !isActive
        view.backdropLayer?.isHidden = !isActive
        view.configure(fadeStart: fadeStart, topOverscan: topOverscan, bottomOverscan: bottomOverscan)
        return view
    }

    func updateNSView(_ view: PlaylistHeaderBlurEffectView, context: Context) {
        if view.isHidden == isActive { view.isHidden = !isActive }
        if view.backdropLayer?.isHidden == isActive { view.backdropLayer?.isHidden = !isActive }
        guard isActive else { return }
        view.configure(fadeStart: fadeStart, topOverscan: topOverscan, bottomOverscan: bottomOverscan)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PlaylistHeaderBlurEffectView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// Pre-blurs playlist and static fallback wallpapers once at compact resolution via Accelerate
/// instead of running a full-window live `Canvas` Gaussian blur on every Favorites tab mount.
@MainActor
private enum PlaylistArtworkBlurCache {
    private static var fallbackCache: [PlaylistBackground: CGImage] = [:]
    private static var coverCache: [DecodedCoverCache.Identity: CGImage] = [:]
    private static var coverOrder: [DecodedCoverCache.Identity] = []
    private static let coverLimit = 12

    static func blurred(fallback: PlaylistBackground) -> CGImage? {
        guard fallback != .standard else { return nil }
        if let cached = fallbackCache[fallback] { return cached }
        #if SWIFT_PACKAGE
            let bundle = Bundle.module
        #else
            let bundle = Bundle.main
        #endif
        guard let nsImage = bundle.image(forResource: fallback.rawValue),
            let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return nil }
        let result = fastBlurredCGImage(cgImage, maxDimension: 640, kernelWidth: 9) ?? cgImage
        fallbackCache[fallback] = result
        return result
    }

    static func blurred(for id: DecodedCoverCache.Identity, source: CGImage) -> CGImage {
        if let cached = coverCache[id] { return cached }
        let result = fastBlurredCGImage(source, maxDimension: 640, kernelWidth: 9) ?? source
        coverCache[id] = result
        coverOrder.append(id)
        if coverOrder.count > coverLimit {
            let evicted = coverOrder.removeFirst()
            coverCache.removeValue(forKey: evicted)
        }
        return result
    }
}
