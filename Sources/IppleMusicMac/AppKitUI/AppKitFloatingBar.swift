import AppKit
import MusicCore
import QuartzCore

/// Pure AppKit floating bottom Liquid Glass navigation bar + compact playback controls.
/// Replaces SwiftUI `FloatingNavigationBar` + `CompactPlaybackControls` with zero `NSHostingView`
/// and complete isolation from vertical scroll views.
final class AppKitFloatingNavigationBar: NSView {
    static weak var activeBar: AppKitFloatingNavigationBar?

    static func containsWindowPoint(_ pointInWindow: NSPoint, in window: NSWindow?) -> Bool {
        guard let bar = activeBar, !bar.isHidden, !bar.isHiddenOrHasHiddenAncestor,
              let barWindow = bar.window, barWindow === window
        else { return false }
        let local = bar.convert(pointInWindow, from: nil)
        return bar.containsCapsulePoint(local)
    }

    private let store: AppStore
    private let glass = NativeGlassContainer(shape: .capsule)
    private let tabsControl: TracklessTabSegmentedControl
    private let tabsContainer = NSView()
    private let divider = CALayer()
    private let compactControls: AppKitCompactPlaybackControls

    private var selectedTab: MainTab = .recommendations
    private var pendingTab: MainTab?
    private var pendingSelectionWork: DispatchWorkItem?
    private var observation: ObservationSubscription?
    private var lastTrackPresent = false
    private var occlusionTrackingArea: NSTrackingArea?

    var onSelectTab: ((MainTab) -> Void)?
    var onPreferredSizeChanged: (() -> Void)?
    var onOpenDetails: (() -> Void)? {
        didSet { compactControls.onOpenDetails = onOpenDetails }
    }
    var onArtworkFrame: ((CGRect) -> Void)? {
        didSet { compactControls.onArtworkFrame = onArtworkFrame }
    }

    private static let tabs = MainTab.allCases
    private static let visualScale: CGFloat = 1.45
    private static let segmentWidth: CGFloat = 44
    private static let controlHeight: CGFloat = 36
    private static let baseWidth: CGFloat = CGFloat(tabs.count) * segmentWidth + 18
    private static let tabsLayoutWidth: CGFloat = (baseWidth * visualScale - 6).rounded()
    private static let tabsLayoutHeight: CGFloat = (controlHeight * visualScale - 6).rounded()

    static let barHeight: CGFloat = tabsLayoutHeight + 10 // 56pt
    static let bottomMargin: CGFloat = 18
    static let totalBottomClearance: CGFloat = 86

    init(store: AppStore) {
        self.store = store
        let images = Self.tabs.map(MainTabArtwork.image(for:))
        self.tabsControl = TracklessTabSegmentedControl(
            images: images, trackingMode: .selectOne, target: nil, action: nil)
        self.compactControls = AppKitCompactPlaybackControls(store: store)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.zPosition = 500
        addSubview(glass)

        tabsControl.target = self
        tabsControl.action = #selector(tabSegmentChanged(_:))
        tabsControl.segmentStyle = .automatic
        tabsControl.segmentDistribution = .fillEqually
        #if canImport(AppKit, _version: 2775)
        if #available(macOS 27.0, *) {
            tabsControl.role = .tabs
        }
        #endif
        if #available(macOS 26.0, *) {
            tabsControl.controlSize = .extraLarge
        } else {
            tabsControl.controlSize = .large
        }
        tabsControl.selectedSegment = 0
        for (index, tab) in Self.tabs.enumerated() {
            tabsControl.setWidth(Self.segmentWidth, forSegment: index)
            tabsControl.setImageScaling(.scaleNone, forSegment: index)
            tabsControl.setToolTip(tab.rawValue, forSegment: index)
        }
        tabsControl.setAccessibilityLabel("导航")
        tabsControl.setAccessibilityIdentifier("nav.tabs")

        tabsContainer.wantsLayer = true
        tabsContainer.clipsToBounds = false
        tabsControl.wantsLayer = true
        tabsContainer.addSubview(tabsControl)
        glass.contentContainer.addSubview(tabsContainer)

        glass.contentContainer.layer?.addSublayer(divider)
        glass.contentContainer.addSubview(compactControls)

        updateDividerColor()
        observation = ObservationSubscription { [weak self] in
            self?.syncTrackPresence()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func containsCapsulePoint(_ local: NSPoint) -> Bool {
        guard bounds.contains(local), bounds.width > 0, bounds.height > 0 else { return false }
        let radius = min(bounds.width, bounds.height) * 0.5
        let path = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        return path.contains(local)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            Self.activeBar = self
        } else if Self.activeBar === self {
            Self.activeBar = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let occlusionTrackingArea { removeTrackingArea(occlusionTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeInActiveApp],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        occlusionTrackingArea = area
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard containsCapsulePoint(local) else { return nil }
        return super.hitTest(point) ?? self
    }

    // Explicitly consume all unhandled pointer/scroll events inside the capsule so nothing
    // ever passes through to the page behind the floating navigation bar.
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }

    func setSelectedTab(_ tab: MainTab) {
        selectedTab = tab
        if pendingTab == nil, let idx = Self.tabs.firstIndex(of: tab), tabsControl.selectedSegment != idx {
            tabsControl.selectedSegment = idx
        }
    }

    func updatePlaybackPresentation(artwork: PlaybackArtworkSnapshot?, detailsExpanded: Bool, isActive: Bool) {
        compactControls.updatePresentation(artwork: artwork, detailsExpanded: detailsExpanded, isActive: isActive)
    }

    var preferredSize: CGSize {
        let hasTrack = store.player.currentTrack != nil
        let tabsW = Self.tabsLayoutWidth
        let width: CGFloat
        if hasTrack {
            width = 5 + tabsW + 19 + compactControls.preferredWidth + 7 + 5
        } else {
            width = 5 + tabsW + 5
        }
        return CGSize(width: width, height: Self.barHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateDividerColor()
    }

    private func updateDividerColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            divider.backgroundColor = NSColor.separatorColor.cgColor
            CATransaction.commit()
        }
    }

    private func syncTrackPresence() {
        let hasTrack = store.player.currentTrack != nil
        if hasTrack != lastTrackPresent {
            lastTrackPresent = hasTrack
            divider.isHidden = !hasTrack
            compactControls.isHidden = !hasTrack
            onPreferredSizeChanged?()
            superview?.needsLayout = true
            needsLayout = true
        }
    }

    @objc private func tabSegmentChanged(_ sender: NSSegmentedControl) {
        let index = sender.selectedSegment
        guard Self.tabs.indices.contains(index) else { return }
        let tab = Self.tabs[index]
        pendingSelectionWork?.cancel()
        pendingTab = tab
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingSelectionWork = nil
            self.pendingTab = nil
            self.selectedTab = tab
            self.onSelectTab?(tab)
        }
        pendingSelectionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        glass.layoutSubtreeIfNeeded()
        let inner = bounds
        let pad: CGFloat = 5
        let tabsW = Self.tabsLayoutWidth
        let tabsH = Self.tabsLayoutHeight
        tabsContainer.frame = CGRect(x: pad, y: (inner.height - tabsH) * 0.5, width: tabsW, height: tabsH)

        // Uniformly scale NSSegmentedControl by 1.45x centered inside tabsContainer (matching MainTabSegments)
        tabsControl.frame = CGRect(
            x: (tabsW - Self.baseWidth) * 0.5,
            y: (tabsH - Self.controlHeight) * 0.5,
            width: Self.baseWidth,
            height: Self.controlHeight)
        if let layer = tabsControl.layer {
            let cx = Self.baseWidth * 0.5
            let cy = Self.controlHeight * 0.5
            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, cx, cy, 0)
            transform = CATransform3DScale(transform, Self.visualScale, Self.visualScale, 1)
            transform = CATransform3DTranslate(transform, -cx, -cy, 0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            CATransaction.commit()
        }
        if !tabsControl.isTrackObserved {
            tabsControl.attachAndSuppressTrack()
        }

        let hasTrack = store.player.currentTrack != nil
        divider.isHidden = !hasTrack
        compactControls.isHidden = !hasTrack
        if hasTrack {
            let divX = pad + tabsW + 9
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            divider.frame = CGRect(x: divX, y: (inner.height - 28) * 0.5, width: 1, height: 28)
            CATransaction.commit()

            let compactX = divX + 10
            let compactW = max(0, inner.width - compactX - 12)
            compactControls.frame = CGRect(x: compactX, y: 0, width: compactW, height: inner.height)
        }
    }
}

/// Pure AppKit compact playback strip inside `AppKitFloatingNavigationBar`.
final class AppKitCompactPlaybackControls: NSView {
    private let store: AppStore
    var onArtworkFrame: ((CGRect) -> Void)?
    var onOpenDetails: (() -> Void)?

    private let artworkView = AppKitCoverView(size: 38, cornerRadius: 8)
    private let artworkHoverLayer = CALayer()
    private let artworkHoverIcon = CALayer()
    private var artworkTrackingArea: NSTrackingArea?
    private var isHoveringArtwork = false

    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")

    private let progressContainer = NSView()
    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let progressSlider = NSSlider()
    private var isSeeking = false
    private var seekTrackID: String?

    private let transportContainer = NSView()
    private let prevButton = AppKitLayerButton()
    private let toggleButton = NSView()
    private let toggleBgLayer = CALayer()
    private let toggleSurface = PlaybackToggleSurface()
    private let toggleErrorIcon = NSImageView()
    private let nextButton = AppKitLayerButton()

    private let favoriteButton = NSView()
    private let favoriteSurface = FavoriteHeartbeatSurface()

    private let volumeButton = AppKitLayerButton()
    private let volumeScrollAnchor = VolumeScrollAnchor()
    private let volumeOverlayGlass = NativeGlassContainer(shape: .capsule)
    private let volumeClipHost = NSView()
    private let volumeContentView = NSView()
    private let volumeSlider = NSSlider()
    private let volumePercentLabel = NSTextField(labelWithString: "100%")
    private var showingVolume = false
    private var volumeGlassMounted = false
    private let volumeAnimator = InlineExpansionAnimator()
    private var volumeAnimRevision = 0
    private var lastVolumeSymbol: String?

    private var detailsExpanded = false
    private var workspaceActive = true
    private var lastArtworkID: String?
    private var lastReportedArtworkFrame: CGRect = .zero
    private var observation: ObservationSubscription?
    private var mouseDownTarget: NSView?

    let preferredWidth: CGFloat = 38 + 9 + 124 + 12 + 116 + 12 + 90 + 12 + 28 + 12 + 28

    init(store: AppStore) {
        self.store = store
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false

        // Artwork + hover expand icon
        artworkView.setAccessibilityElement(true)
        artworkView.setAccessibilityRole(.button)
        artworkView.setAccessibilityIdentifier("compact-player.artwork")
        artworkView.toolTip = "展开播放详情"
        addSubview(artworkView)

        artworkHoverLayer.backgroundColor = NSColor.black.withAlphaComponent(0.36).cgColor
        artworkHoverLayer.cornerRadius = 8
        artworkHoverLayer.opacity = 0
        artworkView.layer?.addSublayer(artworkHoverLayer)

        artworkHoverIcon.contentsGravity = .center
        artworkHoverIcon.opacity = 0
        artworkView.layer?.addSublayer(artworkHoverIcon)
        renderHoverChevron()

        // Title + Artist
        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        artistLabel.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        artistLabel.textColor = .secondaryLabelColor
        artistLabel.lineBreakMode = .byTruncatingTail
        addSubview(artistLabel)

        // Progress view
        let monoFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        elapsedLabel.font = monoFont
        elapsedLabel.textColor = .secondaryLabelColor
        durationLabel.font = monoFont
        durationLabel.textColor = .secondaryLabelColor
        durationLabel.alignment = .right
        progressSlider.controlSize = .mini
        progressSlider.minValue = 0
        progressSlider.maxValue = 1
        progressSlider.isContinuous = true
        progressSlider.target = self
        progressSlider.action = #selector(progressSliderChanged(_:))
        progressSlider.setAccessibilityLabel("播放进度")
        progressSlider.setAccessibilityIdentifier("compact-player.progress")
        progressContainer.addSubview(elapsedLabel)
        progressContainer.addSubview(durationLabel)
        progressContainer.addSubview(progressSlider)
        addSubview(progressContainer)

        // Transport controls
        prevButton.symbolName = "backward.end.fill"
        prevButton.symbolPointSize = 13
        prevButton.symbolWeight = .semibold
        prevButton.foregroundColorProvider = { .labelColor }
        prevButton.toolTip = "上一首"
        prevButton.setAccessibilityLabel("上一首")
        prevButton.setAccessibilityIdentifier("compact-player.previous")
        prevButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.store.player.previous() }
        }
        transportContainer.addSubview(prevButton)

        toggleButton.wantsLayer = true
        toggleBgLayer.cornerRadius = 15
        toggleButton.layer?.addSublayer(toggleBgLayer)
        toggleButton.addSubview(toggleSurface)
        toggleErrorIcon.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
        toggleErrorIcon.contentTintColor = .systemRed
        toggleErrorIcon.isHidden = true
        toggleButton.addSubview(toggleErrorIcon)
        toggleButton.setAccessibilityElement(true)
        toggleButton.setAccessibilityRole(.button)
        toggleButton.setAccessibilityIdentifier("compact-player.toggle")
        transportContainer.addSubview(toggleButton)

        nextButton.symbolName = "forward.end.fill"
        nextButton.symbolPointSize = 13
        nextButton.symbolWeight = .semibold
        nextButton.foregroundColorProvider = { .labelColor }
        nextButton.toolTip = "下一首"
        nextButton.setAccessibilityLabel("下一首")
        nextButton.setAccessibilityIdentifier("compact-player.next")
        nextButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.store.player.next() }
        }
        transportContainer.addSubview(nextButton)
        addSubview(transportContainer)

        // Favorite heart
        favoriteButton.wantsLayer = true
        favoriteButton.clipsToBounds = false
        favoriteButton.addSubview(favoriteSurface)
        favoriteButton.setAccessibilityElement(true)
        favoriteButton.setAccessibilityRole(.button)
        favoriteButton.setAccessibilityIdentifier("compact-player.favorite")
        addSubview(favoriteButton)

        // Volume button + expandable inline slider (glass sits behind clipHost & volumeButton)
        volumeOverlayGlass.isHidden = true
        volumeOverlayGlass.alphaValue = 0
        addSubview(volumeOverlayGlass)

        volumeClipHost.wantsLayer = true
        volumeClipHost.clipsToBounds = true
        volumeClipHost.isHidden = true
        volumeContentView.wantsLayer = true
        volumeSlider.controlSize = .small
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged(_:))
        volumeSlider.setAccessibilityLabel("音量")
        volumeSlider.setAccessibilityIdentifier("compact-player.volume-slider")
        volumePercentLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        volumePercentLabel.textColor = .secondaryLabelColor
        volumePercentLabel.alignment = .right
        volumeContentView.addSubview(volumeSlider)
        volumeContentView.addSubview(volumePercentLabel)
        volumeClipHost.addSubview(volumeContentView)
        addSubview(volumeClipHost)

        volumeScrollAnchor.expandedLeadingWidth = 198
        volumeScrollAnchor.onDismiss = { [weak self] in self?.setVolumeExpanded(false, animated: true) }
        volumeScrollAnchor.onAdjustment = { [weak self] delta in
            guard let self else { return }
            let next = min(1, max(0, self.store.player.volume + delta))
            if next != self.store.player.volume { self.store.player.volume = next }
        }
        addSubview(volumeScrollAnchor)

        volumeButton.symbolName = "speaker.wave.3.fill"
        volumeButton.symbolPointSize = 13
        volumeButton.symbolWeight = .medium
        volumeButton.foregroundColorProvider = { .labelColor }
        volumeButton.toolTip = "音量"
        volumeButton.setAccessibilityLabel("音量")
        volumeButton.setAccessibilityIdentifier("compact-player.volume")
        volumeButton.onTap = { [weak self] in
            guard let self else { return }
            self.setVolumeExpanded(!self.showingVolume, animated: true)
        }
        addSubview(volumeButton)

        updateAppearanceColors()
        observation = ObservationSubscription { [weak self] in
            self?.syncPlayerState()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updatePresentation(artwork: PlaybackArtworkSnapshot?, detailsExpanded: Bool, isActive: Bool) {
        self.detailsExpanded = detailsExpanded
        self.workspaceActive = isActive
        if (detailsExpanded || !isActive), (showingVolume || volumeGlassMounted) {
            setVolumeExpanded(false, animated: false)
        }

        let artID = artwork?.identity ?? ""
        if artID != lastArtworkID || (artwork?.image != nil) {
            lastArtworkID = artID
            artworkView.setDirectImage(artwork?.image?.cgImage)
        }
        syncPlayerState()
        reportArtworkFrameIfNeeded()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            toggleBgLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
            CATransaction.commit()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
        syncPlayerState()
    }

    private func renderHoverChevron() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        guard let sym = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        else { return }
        let scale: CGFloat = 2
        let size = CGSize(width: 24, height: 24)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.current = ctx
        let rect = CGRect(x: (size.width - sym.size.width) * 0.5, y: (size.height - sym.size.height) * 0.5, width: sym.size.width, height: sym.size.height)
        sym.draw(in: rect)
        NSColor.white.set(); rect.fill(using: .sourceAtop)
        artworkHoverIcon.contentsScale = scale
        artworkHoverIcon.contents = rep.cgImage
    }

    private func syncPlayerState() {
        let player = store.player
        if let track = player.currentTrack {
            if titleLabel.stringValue != track.title { titleLabel.stringValue = track.title }
            let artists = track.artists.isEmpty ? "未知歌手" : track.artists.joined(separator: " / ")
            if artistLabel.stringValue != artists { artistLabel.stringValue = artists }
            artworkView.setAccessibilityLabel("展开播放详情：\(track.title)")
        }

        let duration = max(player.duration, 1)
        let pos = min(max(isSeeking ? progressSlider.doubleValue : player.progressDisplayPosition, 0), duration)
        let elapsedStr = durationText(pos)
        let durationStr = durationText(player.duration)
        if elapsedLabel.stringValue != elapsedStr { elapsedLabel.stringValue = elapsedStr }
        if durationLabel.stringValue != durationStr { durationLabel.stringValue = durationStr }
        progressSlider.maxValue = duration
        if !isSeeking { progressSlider.doubleValue = pos }
        progressSlider.isEnabled = player.canSeek

        let hasError = player.error != nil
        toggleErrorIcon.isHidden = !hasError
        toggleSurface.isHidden = hasError
        toggleSurface.update(
            isPlaying: player.showsPauseControl, pointSize: 13,
            animate: !AppKitAccessibility.reduceMotion, isActive: workspaceActive && !detailsExpanded && !showingVolume)
        let toggleLabel = hasError ? "重试播放" : (player.showsPauseControl ? "暂停" : "继续播放")
        toggleButton.toolTip = player.error ?? toggleLabel
        toggleButton.setAccessibilityLabel(toggleLabel)

        let trackID = player.currentTrack?.id
        let isFav = trackID.map { store.isFavorite($0) } ?? false
        let isUpdating = trackID.map { store.isUpdatingFavorite($0) } ?? false
        let isAdding = trackID.map { store.isAddingFavorite($0) } ?? false
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        favoriteSurface.configure(
            pointSize: 15,
            state: FavoriteSymbolState(
                itemID: trackID, isFavorite: isFav, isAdding: isAdding, isUpdating: isUpdating,
                isActive: workspaceActive && !detailsExpanded, reduceMotion: AppKitAccessibility.reduceMotion,
                usesWhiteOutline: isDark, usesBlackOutline: !isDark))
        favoriteButton.toolTip = isFav ? "取消收藏" : "收藏歌曲"

        let vol = player.volume
        let symName: String
        if vol == 0 { symName = "speaker.slash.fill" }
        else if vol < 1.0 / 3 { symName = "speaker.wave.1.fill" }
        else if vol < 2.0 / 3 { symName = "speaker.wave.2.fill" }
        else { symName = "speaker.wave.3.fill" }
        if let prev = lastVolumeSymbol, prev != symName, !AppKitAccessibility.reduceMotion, let layer = volumeButton.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.18
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(fade, forKey: "symbol-crossfade")
        }
        lastVolumeSymbol = symName
        volumeButton.symbolName = symName
        volumeSlider.doubleValue = vol
        volumePercentLabel.stringValue = "\(Int(vol * 100))%"
        volumeScrollAnchor.isEnabled = showingVolume && workspaceActive && !detailsExpanded
    }

    private func animateVolumeButtonScale(expanded: Bool, animated: Bool) {
        guard let layer = volumeButton.layer else { return }
        let size = volumeButton.bounds.size.width > 1 ? volumeButton.bounds.size : CGSize(width: 28, height: 32)
        let target: CATransform3D
        if expanded && !AppKitAccessibility.reduceMotion {
            let cx = size.width * 0.5
            let cy = size.height * 0.5
            var t = CATransform3DIdentity
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, 1.08, 1.08, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            target = t
        } else {
            target = CATransform3DIdentity
        }
        layer.removeAnimation(forKey: "volume-scale")
        guard animated && !AppKitAccessibility.reduceMotion else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            return
        }
        let from = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        let spring = CASpringAnimation(keyPath: "transform")
        spring.mass = 1.0
        spring.stiffness = 260
        spring.damping = 22
        spring.fromValue = NSValue(caTransform3D: from)
        spring.toValue = NSValue(caTransform3D: target)
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "volume-scale")
    }

    private func applyVolumeExpansion(_ p: CGFloat) {
        let rightX = volumeButton.frame.maxX
        let y = round((bounds.height - 36) * 0.5)
        let maxW: CGFloat = 28 + 198
        let revealW: CGFloat = 190
        let w = maxW * p
        let clipW = max(0, min(revealW, w - 36))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        volumeOverlayGlass.isHidden = (p <= 0.001)
        volumeOverlayGlass.alphaValue = p
        volumeOverlayGlass.frame = CGRect(x: rightX - w, y: y, width: w, height: 36)
        volumeClipHost.isHidden = (clipW <= 0.5)
        volumeClipHost.frame = CGRect(x: rightX - 36 - clipW, y: y, width: clipW, height: 36)
        volumeContentView.frame = CGRect(x: 0, y: 0, width: revealW, height: 36)
        volumeSlider.frame = CGRect(x: 12, y: 9, width: revealW - 62, height: 18)
        volumePercentLabel.frame = CGRect(x: revealW - 46, y: 10, width: 34, height: 16)
        CATransaction.commit()
    }

    private func setVolumeExpanded(_ expanded: Bool, animated: Bool = true) {
        guard showingVolume != expanded || (!animated && (volumeGlassMounted || volumeAnimator.isAnimating || volumeAnimator.progress > 0)) else { return }
        volumeAnimRevision &+= 1
        let rev = volumeAnimRevision
        showingVolume = expanded
        animateVolumeButtonScale(expanded: expanded, animated: animated)

        let canAnimate = animated && !AppKitAccessibility.reduceMotion && volumeButton.frame.width > 1 && window != nil
        if !canAnimate {
            volumeGlassMounted = expanded
            progressContainer.isHidden = expanded
            transportContainer.isHidden = expanded
            favoriteButton.isHidden = expanded
            volumeAnimator.snap(to: expanded ? 1 : 0) { [weak self] p in
                self?.applyVolumeExpansion(p)
            }
            volumeScrollAnchor.isEnabled = expanded && workspaceActive && !detailsExpanded
            return
        }

        if expanded {
            volumeGlassMounted = true
            progressContainer.isHidden = true
            transportContainer.isHidden = true
            favoriteButton.isHidden = true
            volumeScrollAnchor.isEnabled = workspaceActive && !detailsExpanded
            volumeAnimator.animate(in: self, to: 1, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyVolumeExpansion(p)
            }, onComplete: {})
        } else {
            volumeScrollAnchor.isEnabled = false
            volumeAnimator.animate(in: self, to: 0, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyVolumeExpansion(p)
            }, onComplete: { [weak self] in
                guard let self, self.volumeAnimRevision == rev, !self.showingVolume else { return }
                self.volumeGlassMounted = false
                self.progressContainer.isHidden = false
                self.transportContainer.isHidden = false
                self.favoriteButton.isHidden = false
            })
        }
    }

    @objc private func progressSliderChanged(_ sender: NSSlider) {
        let event = NSApp.currentEvent
        if event?.type == .leftMouseDown {
            isSeeking = true
            seekTrackID = store.player.currentTrack?.id
        }
        elapsedLabel.stringValue = durationText(sender.doubleValue)
        if event?.type == .leftMouseUp {
            let target = sender.doubleValue
            let expected = seekTrackID
            isSeeking = false
            seekTrackID = nil
            if expected == nil || expected == store.player.currentTrack?.id {
                store.player.seek(to: target)
            }
        }
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        store.player.volume = sender.doubleValue
        volumePercentLabel.stringValue = "\(Int(sender.doubleValue * 100))%"
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let artworkTrackingArea { removeTrackingArea(artworkTrackingArea) }
        let area = NSTrackingArea(
            rect: artworkView.frame,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        artworkTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !detailsExpanded else { return }
        isHoveringArtwork = true
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        artworkHoverLayer.opacity = 1
        artworkHoverIcon.opacity = 1
        CATransaction.commit()
    }

    override func mouseExited(with event: NSEvent) {
        isHoveringArtwork = false
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.14)
        artworkHoverLayer.opacity = 0
        artworkHoverIcon.opacity = 0
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        if artworkView.frame.contains(local) {
            mouseDownTarget = artworkView
        } else if !transportContainer.isHidden,
                  toggleButton.frame.contains(convert(local, to: transportContainer))
        {
            mouseDownTarget = toggleButton
            toggleButton.layer?.opacity = 0.72
        } else if !favoriteButton.isHidden, favoriteButton.frame.contains(local) {
            mouseDownTarget = favoriteButton
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            toggleButton.layer?.opacity = 1.0
            mouseDownTarget = nil
        }
        guard let target = mouseDownTarget else { return }
        let local = convert(event.locationInWindow, from: nil)
        if target === artworkView, artworkView.frame.contains(local) {
            onOpenDetails?()
        } else if target === toggleButton, toggleButton.frame.contains(convert(local, to: transportContainer)) {
            Task { await store.player.togglePlayPause() }
        } else if target === favoriteButton, favoriteButton.frame.contains(local) {
            if let track = store.player.currentTrack {
                Task { await store.toggleFavorite(track) }
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    private func reportArtworkFrameIfNeeded() {
        guard let window, let contentView = window.contentView else { return }
        let inContent = artworkView.convert(artworkView.bounds, to: contentView)
        // NativePlaybackBackdrop expects top-left (flipped) global viewport coordinates
        let flippedY = contentView.bounds.height - inContent.maxY
        let rect = CGRect(x: inContent.minX, y: flippedY, width: inContent.width, height: inContent.height)
        if abs(rect.minX - lastReportedArtworkFrame.minX) > 0.5
            || abs(rect.minY - lastReportedArtworkFrame.minY) > 0.5
            || abs(rect.width - lastReportedArtworkFrame.width) > 0.5
        {
            lastReportedArtworkFrame = rect
            onArtworkFrame?(rect)
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        var x: CGFloat = 0

        artworkView.frame = CGRect(x: x, y: (h - 38) * 0.5, width: 38, height: 38)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        artworkHoverLayer.frame = artworkView.bounds
        artworkHoverIcon.frame = artworkView.bounds
        CATransaction.commit()
        x += 38 + 9

        let titleH: CGFloat = 14
        let artistH: CGFloat = 13
        let textTop = (h - (titleH + 4 + artistH)) * 0.5
        artistLabel.frame = CGRect(x: x, y: textTop, width: 124, height: artistH)
        titleLabel.frame = CGRect(x: x, y: textTop + artistH + 4, width: 124, height: titleH)
        x += 124 + 12

        // Progress (116pt)
        progressContainer.frame = CGRect(x: x, y: (h - 30) * 0.5, width: 116, height: 30)
        progressSlider.frame = CGRect(x: 0, y: 0, width: 116, height: 15)
        elapsedLabel.frame = CGRect(x: 0, y: 16, width: 56, height: 13)
        durationLabel.frame = CGRect(x: 60, y: 16, width: 56, height: 13)
        x += 116 + 12

        // Transport (28 + 2 + 30 + 2 + 28 = 90pt)
        transportContainer.frame = CGRect(x: x, y: (h - 32) * 0.5, width: 90, height: 32)
        prevButton.frame = CGRect(x: 0, y: 0, width: 28, height: 32)
        toggleButton.frame = CGRect(x: 30, y: 1, width: 30, height: 30)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        toggleBgLayer.frame = toggleButton.bounds
        CATransaction.commit()
        toggleSurface.frame = CGRect(x: 6, y: 6, width: 18, height: 18)
        toggleErrorIcon.frame = CGRect(x: 7, y: 7, width: 16, height: 16)
        nextButton.frame = CGRect(x: 62, y: 0, width: 28, height: 32)
        x += 90 + 12

        // Favorite (28pt hit area, 18x16pt heart visually matching filled transport/volume symbols)
        favoriteButton.frame = CGRect(x: x, y: (h - 32) * 0.5, width: 28, height: 32)
        favoriteSurface.frame = CGRect(x: (28 - 18) * 0.5, y: (32 - 16) * 0.5, width: 18, height: 16)
        x += 28 + 12

        // Volume (28pt)
        let volBtnFrame = CGRect(x: x, y: (h - 32) * 0.5, width: 28, height: 32)
        if volumeButton.frame != volBtnFrame { volumeButton.frame = volBtnFrame }
        volumeScrollAnchor.frame = volBtnFrame
        applyVolumeExpansion(volumeAnimator.progress)

        reportArtworkFrameIfNeeded()
    }
}
