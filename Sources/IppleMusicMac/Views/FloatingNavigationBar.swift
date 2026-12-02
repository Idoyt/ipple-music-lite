import AppKit
import SwiftUI

enum MainTab: String, CaseIterable {
    case recommendations = "发现"
    case favorites = "收藏"
    case profile = "我的"
    var symbol: String {
        switch self {
        case .recommendations: "sparkles"
        case .favorites: "heart.fill"
        case .profile: "person.crop.circle.fill"
        }
    }
    var identifier: String {
        switch self {
        case .recommendations: "nav.recommendations"
        case .favorites: "nav.favorites"
        case .profile: "nav.profile"
        }
    }
}

struct FloatingNavigationBar: View {
    @Binding var selection: MainTab
    var artwork: PlaybackArtworkSnapshot?
    var onArtworkFrame: (CGRect) -> Void
    var detailsExpanded: Bool
    var onOpenDetails: () -> Void
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            MainTabSegments(selection: $selection, reduceMotion: reduceMotion)
                .modifier(NavigationTabControlSize())
                .scaleEffect(MainTabSegments.visualScale)
                .frame(width: MainTabSegments.layoutWidth, height: MainTabSegments.layoutHeight)
            if store.player.currentTrack != nil {
                Divider().frame(height: 28).padding(.horizontal, 9)
                    .accessibilityHidden(true)
                CompactPlaybackControls(
                    artwork: artwork, onArtworkFrame: onArtworkFrame, detailsExpanded: detailsExpanded,
                    onOpenDetails: onOpenDetails
                ).padding(.trailing, 7)
                    .transition(.opacity)
            }
        }
        .padding(5)
        .modifier(NavigationGlass())
        .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: store.player.currentTrack != nil)
    }
}

private struct NavigationTabControlSize: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.controlSize(.extraLarge)
        } else {
            content.controlSize(.large)
        }
    }
}

/// Native segmented tab bar matching Favorites' `TabView(.tabBarOnly)` Liquid Glass interaction
/// while running indicator animations entirely in AppKit/CoreAnimation with zero SwiftUI layout churn.
private struct MainTabSegments: NSViewRepresentable {
    @Binding var selection: MainTab
    var reduceMotion: Bool

    private static let tabs = MainTab.allCases
    // AppKit fixes extraLarge NSSegmentedControl's selection pill height at 28pt (within 36pt).
    // Uniformly scaling by 1.45x enlarges the native Liquid Glass selection pill to 63.8 x 40.6pt
    // so full-size icon + label sit with ~5.2pt top/bottom padding inside a concentric 56pt bar.
    static let visualScale: CGFloat = 1.45
    private static let segmentWidth: CGFloat = 44
    private static let controlHeight: CGFloat = 36
    private static let baseWidth: CGFloat = CGFloat(tabs.count) * segmentWidth + 18
    // Trim 3pt per side of invisible hidden-track padding so the 40.6pt selection pill sits
    // concentrically inside FloatingNavigationBar's 56pt outer glass capsule (~7.7pt all around).
    static let layoutWidth: CGFloat = (baseWidth * visualScale - 6).rounded()
    static let layoutHeight: CGFloat = (controlHeight * visualScale - 6).rounded()

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TracklessTabSegmentedControl {
        let images = Self.tabs.map(MainTabArtwork.image(for:))
        let view = TracklessTabSegmentedControl(
            images: images, trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.select(_:)))
        // Match Favorites' TabView(.tabBarOnly): bordered=true + role=.tabs + extraLarge is required
        // on macOS 27 to activate AppKit's Liquid Glass segmented tab renderer (AppKitSegmentedControl)
        // with press-drag elastic lens, refraction highlight, and automatic Light/Dark adaptation.
        view.segmentStyle = .automatic
        view.segmentDistribution = .fillEqually
        #if canImport(AppKit, _version: 2775)
        if #available(macOS 27.0, *) {
            view.role = .tabs
        }
        #endif
        if #available(macOS 26.0, *) {
            view.controlSize = .extraLarge
        } else {
            view.controlSize = .large
        }
        view.selectedSegment = Self.tabs.firstIndex(of: selection) ?? 0
        for (index, tab) in Self.tabs.enumerated() {
            view.setWidth(Self.segmentWidth, forSegment: index)
            view.setImageScaling(.scaleNone, forSegment: index)
            view.setToolTip(tab.rawValue, forSegment: index)
        }
        view.setAccessibilityLabel("导航")
        view.setAccessibilityIdentifier("nav.tabs")
        return view
    }

    func updateNSView(_ view: TracklessTabSegmentedControl, context: Context) {
        let size: NSControl.ControlSize
        if #available(macOS 26.0, *) { size = .extraLarge } else { size = .large }
        if view.controlSize != size { view.controlSize = size }
        let animation: Animation? = reduceMotion ? nil : .smooth(duration: 0.25)
        context.coordinator.onSelection = { tab in
            guard selection != tab else { return }
            withAnimation(animation) { selection = tab }
        }
        let targetIndex = Self.tabs.firstIndex(of: selection) ?? 0
        // Reassigning selectedSegment while a click is pending or on unrelated updates interrupts
        // AppKit's main-thread Liquid Glass tab indicator & icon animation.
        if context.coordinator.pendingTab == nil, view.selectedSegment != targetIndex {
            view.selectedSegment = targetIndex
        }
        if !view.isTrackObserved {
            view.attachAndSuppressTrack()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TracklessTabSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: Self.baseWidth, height: Self.controlHeight)
    }

    @MainActor final class Coordinator: NSObject {
        var onSelection: ((MainTab) -> Void)?
        var pendingTab: MainTab?
        private var pendingSelection: DispatchWorkItem?

        @objc func select(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard MainTabSegments.tabs.indices.contains(index) else { return }
            let tab = MainTabSegments.tabs[index]
            // Yield one display frame (~16ms) so CoreAnimation commits Frame 0 of the Liquid Glass
            // capsule spring animation to WindowServer before SwiftUI updates the target page.
            pendingSelection?.cancel()
            pendingTab = tab
            let work = DispatchWorkItem { [weak self] in
                self?.pendingSelection = nil
                self?.pendingTab = nil
                self?.onSelection?(tab)
            }
            pendingSelection = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
        }
    }
}

/// Keeps `NSSegmentedControl`'s macOS 27 Liquid Glass sliding/elastic lens while hiding the
/// standalone track layers (both leaf gray tracks and nested `SDFLayer` glass tracks) so the
/// enclosing `FloatingNavigationBar` glass capsule serves as the single shared background.
private final class TracklessTabSegmentedControl: NSSegmentedControl {
    private var sublayersObservation: NSKeyValueObservation?
    private weak var observedHostLayer: CALayer?
    private var layerObservations: [ObjectIdentifier: [NSKeyValueObservation]] = [:]

    var isTrackObserved: Bool { observedHostLayer != nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        attachAndSuppressTrack()
    }

    override func layout() {
        super.layout()
        if observedHostLayer !== subviews.first?.layer {
            attachAndSuppressTrack()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        attachAndSuppressTrack()
    }

    func attachAndSuppressTrack() {
        guard let hostLayer = subviews.first?.layer else { return }
        if observedHostLayer !== hostLayer {
            observedHostLayer = hostLayer
            layerObservations.removeAll()
            sublayersObservation = hostLayer.observe(\.sublayers, options: [.initial, .new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.suppressTrackLayers() }
            }
        }
        suppressTrackLayers()
    }

    private func suppressTrackLayers() {
        guard let hostLayer = subviews.first?.layer, let sublayers = hostLayer.sublayers else { return }
        guard bounds.width > 0, bounds.height > 0 else { return }
        var trackIDs = Set<ObjectIdentifier>()
        var needsMutation = false
        var tracksToSuppress: [CALayer] = []
        for layer in sublayers {
            // The track spans all segments (>65% width), whereas the selection pill spans one (~33%).
            guard layer.bounds.width > bounds.width * 0.65 else { continue }
            let id = ObjectIdentifier(layer)
            if layerObservations[id] != nil && layer.isHidden && layer.opacity == 0 {
                // Fast path: already-suppressed track layer unchanged across tab animation sublayer updates.
                collectObservedIDs(layer, into: &trackIDs)
                continue
            }
            let children = layer.sublayers ?? []
            let hasContent = children.contains {
                let name = String(describing: type(of: $0))
                return name.contains("Drawing") || name.contains("Image")
            }
            if hasContent { continue }
            let isLeafBackground = children.isEmpty && layer.backgroundColor != nil
            let isGlassTrack = children.contains { String(describing: type(of: $0)).contains("SDF") }
            if isLeafBackground || isGlassTrack {
                tracksToSuppress.append(layer)
                needsMutation = true
            }
        }
        if needsMutation {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for layer in tracksToSuppress {
                suppressRecursively(layer, collecting: &trackIDs)
            }
            CATransaction.commit()
        }
        if layerObservations.count != trackIDs.count {
            layerObservations = layerObservations.filter { trackIDs.contains($0.key) }
        }
    }

    private func collectObservedIDs(_ layer: CALayer, into ids: inout Set<ObjectIdentifier>) {
        ids.insert(ObjectIdentifier(layer))
        for child in layer.sublayers ?? [] {
            collectObservedIDs(child, into: &ids)
        }
    }

    private func suppressRecursively(_ layer: CALayer, collecting trackIDs: inout Set<ObjectIdentifier>) {
        let id = ObjectIdentifier(layer)
        trackIDs.insert(id)
        if !layer.isHidden { layer.isHidden = true }
        if layer.opacity != 0 { layer.opacity = 0 }
        if layerObservations[id] == nil {
            let hiddenObs = layer.observe(\.isHidden, options: [.new]) { target, _ in
                if !target.isHidden {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    target.isHidden = true
                    CATransaction.commit()
                }
            }
            let opacityObs = layer.observe(\.opacity, options: [.new]) { target, _ in
                if target.opacity != 0 {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    target.opacity = 0
                    CATransaction.commit()
                }
            }
            layerObservations[id] = [hiddenObs, opacityObs]
        }
        for child in layer.sublayers ?? [] {
            suppressRecursively(child, collecting: &trackIDs)
        }
    }
}

/// Caches the 3 stacked icon+label template images once so NSSegmentedControl can tint, refract,
/// and animate them natively across Light/Dark Mode without re-rendering per frame.
@MainActor
private enum MainTabArtwork {
    private static var cache: [MainTab: NSImage] = [:]

    static func image(for tab: MainTab) -> NSImage {
        if let cached = cache[tab] { return cached }
        // Unscaled canvas inside AppKit's 44 x 28pt segment; scaled uniformly by 1.45x on screen
        // to give a 63.8 x 40.6pt Liquid Glass pill with ~15.2pt icon, ~10.1pt label, and ~5.2pt
        // top/bottom padding. Rasterized at 4x (exceeding 2.9x effective Retina density) for crispness.
        let size = NSSize(width: 40, height: 28)
        let verticalInset: CGFloat = 3.6
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .semibold)
        let symbol = NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        let font = NSFont.systemFont(ofSize: 7.0, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black,
        ]
        let title = NSAttributedString(string: tab.rawValue, attributes: attributes)
        let titleSize = title.size()

        let scale: CGFloat = 4
        let pixelWidth = Int(size.width * scale)
        let pixelHeight = Int(size.height * scale)
        let image: NSImage
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelWidth, pixelsHigh: pixelHeight,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        {
            rep.size = size
            NSGraphicsContext.saveGraphicsState()
            if let baseContext = NSGraphicsContext(bitmapImageRep: rep) {
                let graphics = baseContext.cgContext
                graphics.translateBy(x: 0, y: size.height)
                graphics.scaleBy(x: 1, y: -1)
                NSGraphicsContext.current = NSGraphicsContext(cgContext: graphics, flipped: true)
                let textVisualHeight = font.ascender
                let textTopY = (size.height - verticalInset) - textVisualHeight
                if let symbol {
                    let iconSize = symbol.size
                    let zoneTop = verticalInset
                    let zoneBottom = textTopY - 1.2
                    let drawHeight = min(iconSize.height, max(1, zoneBottom - zoneTop))
                    let drawWidth = iconSize.width * (drawHeight / max(iconSize.height, 0.1))
                    let iconRect = NSRect(
                        x: (size.width - drawWidth) * 0.5,
                        y: zoneTop + (zoneBottom - zoneTop - drawHeight) * 0.5,
                        width: drawWidth,
                        height: drawHeight)
                    symbol.draw(
                        in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
                        respectFlipped: true, hints: nil)
                }
                let titleRect = NSRect(
                    x: (size.width - titleSize.width) * 0.5,
                    y: textTopY - 0.35,
                    width: titleSize.width,
                    height: titleSize.height)
                title.draw(in: titleRect)
            }
            NSGraphicsContext.restoreGraphicsState()
            if let cgImage = rep.cgImage {
                image = NSImage(cgImage: cgImage, size: size)
            } else {
                image = NSImage(size: size)
                image.addRepresentation(rep)
            }
        } else {
            image = NSImage(size: size)
        }
        image.isTemplate = true
        image.accessibilityDescription = tab.rawValue
        cache[tab] = image
        return image
    }
}

private struct NavigationGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.35), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.10), radius: 18, y: 8)
        }
    }
}
