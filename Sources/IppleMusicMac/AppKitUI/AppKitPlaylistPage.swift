import AppKit
import MusicCore
import QuartzCore

/// Pure AppKit playlist/collection page layout matching `PlaylistPage` + `PlaylistActionBar`.
@MainActor
final class AppKitPlaylistActionBarView: FlippedView, NSTextFieldDelegate {
    private let playButton = AppKitLayerButton()
    private let favoriteGlass = NativeGlassContainer(shape: .circle, interactive: true)
    private let filterGlass = NativeGlassContainer(shape: .circle, interactive: true)
    private let filterButton = AppKitLayerButton()
    private let searchGlass = NativeGlassContainer(shape: .capsule, interactive: true)
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let clearButton = AppKitLayerButton()

    private var favoriteView: NSView?
    private var playableOnly = false
    private var onRefresh: (() -> Void)?
    var onPlay: (() -> Void)?
    var onQueryChanged: ((String) -> Void)?
    var onPlayableOnlyChanged: ((Bool) -> Void)?

    var query: String {
        get { searchField.stringValue }
        set {
            if searchField.stringValue != newValue {
                searchField.stringValue = newValue
                clearButton.isHidden = newValue.isEmpty
            }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        playButton.title = "全部播放"
        playButton.symbolName = "play.fill"
        playButton.symbolPointSize = 12
        playButton.symbolWeight = .semibold
        playButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        playButton.foregroundColorProvider = { .white }
        playButton.backgroundColorProvider = { .controlAccentColor }
        playButton.setAccessibilityIdentifier("playlist.play-all")
        playButton.onTap = { [weak self] in self?.onPlay?() }
        addSubview(playButton)

        favoriteGlass.isHidden = true
        addSubview(favoriteGlass)

        filterButton.symbolName = "line.3.horizontal.decrease"
        filterButton.symbolPointSize = 13
        filterButton.foregroundColorProvider = { [weak self] in
            self?.playableOnly == true ? .controlAccentColor : .labelColor
        }
        filterButton.toolTip = "筛选歌曲"
        filterButton.setAccessibilityLabel("筛选歌曲")
        filterButton.onTap = { [weak self] in self?.showFilterMenu() }
        filterGlass.contentContainer.addSubview(filterButton)
        addSubview(filterGlass)

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        searchIcon.imageScaling = .scaleProportionallyDown
        searchIcon.contentTintColor = .secondaryLabelColor
        searchGlass.contentContainer.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        searchField.cell?.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.lineBreakMode = .byClipping
        searchField.placeholderString = "搜索本歌单"
        searchField.delegate = self
        searchField.setAccessibilityIdentifier("playlist.search.query")
        searchGlass.contentContainer.addSubview(searchField)

        clearButton.symbolName = "xmark.circle.fill"
        clearButton.symbolPointSize = 12
        clearButton.foregroundColorProvider = { .secondaryLabelColor }
        clearButton.isHidden = true
        clearButton.setAccessibilityLabel("清除搜索")
        clearButton.onTap = { [weak self] in
            guard let self else { return }
            self.searchField.stringValue = ""
            self.clearButton.isHidden = true
            self.onQueryChanged?("")
        }
        searchGlass.contentContainer.addSubview(clearButton)
        addSubview(searchGlass)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func configure(searchPrompt: String = "搜索本歌单", canPlay: Bool, playableOnly: Bool, onRefresh: (() -> Void)? = nil) {
        searchField.placeholderString = searchPrompt
        playButton.isEnabled = canPlay
        self.playableOnly = playableOnly
        self.onRefresh = onRefresh
        filterButton.refreshAppearance()
    }

    func setFavoriteControl(_ view: NSView?) {
        favoriteView?.removeFromSuperview()
        favoriteView = view
        if let view {
            favoriteGlass.isHidden = false
            view.frame = favoriteGlass.contentContainer.bounds
            view.autoresizingMask = [.width, .height]
            favoriteGlass.contentContainer.addSubview(view)
        } else {
            favoriteGlass.isHidden = true
        }
        needsLayout = true
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = searchField.stringValue
        clearButton.isHidden = text.isEmpty
        onQueryChanged?(text)
    }

    private func showFilterMenu() {
        let menu = NSMenu()
        let playableItem = NSMenuItem(title: "仅可播放", action: #selector(togglePlayableOnly), keyEquivalent: "")
        playableItem.target = self
        playableItem.state = playableOnly ? .on : .off
        menu.addItem(playableItem)
        if onRefresh != nil {
            menu.addItem(.separator())
            let refreshItem = NSMenuItem(title: "刷新", action: #selector(triggerRefresh), keyEquivalent: "")
            refreshItem.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
            refreshItem.target = self
            menu.addItem(refreshItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: filterGlass.bounds.height + 4), in: filterGlass)
    }

    @objc private func togglePlayableOnly() {
        playableOnly.toggle()
        filterButton.refreshAppearance()
        onPlayableOnlyChanged?(playableOnly)
    }

    @objc private func triggerRefresh() {
        onRefresh?()
    }

    override func layout() {
        super.layout()
        let h: CGFloat = 36
        playButton.frame = CGRect(x: 0, y: 0, width: 108, height: h)
        if !favoriteGlass.isHidden {
            favoriteGlass.frame = CGRect(x: 118, y: 0, width: h, height: h)
            favoriteView?.frame = CGRect(x: 0, y: 0, width: h, height: h)
        }

        let searchW: CGFloat = 210
        searchGlass.frame = CGRect(x: max(168, bounds.width - searchW), y: 0, width: searchW, height: h)
        searchIcon.frame = CGRect(x: 11, y: round((h - 16) * 0.5), width: 16, height: 16)
        clearButton.frame = CGRect(x: searchW - 26, y: round((h - 20) * 0.5), width: 20, height: 20)
        let fieldH: CGFloat = 17
        searchField.frame = CGRect(x: 31, y: round((h - fieldH) * 0.5), width: searchW - 59, height: fieldH)

        filterGlass.frame = CGRect(x: searchGlass.frame.minX - 10 - h, y: 0, width: h, height: h)
        filterButton.frame = CGRect(x: 0, y: 0, width: h, height: h)
    }
}

/// Pre-blurs playlist covers and static fallback wallpapers once at compact resolution via Accelerate.
@MainActor
private enum AppKitPlaylistArtworkBlurCache {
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

/// Pure AppKit Playlist/Collection page shell matching original `PlaylistPage`:
/// full-bleed pre-blurred cover/wallpaper backdrop, 12-step cosine-eased surface opacity transition
/// from airy header (0.28) to legible list body (0.76), and seamless top-header live variable blur
/// meeting the table column header's blur with zero seam.
@MainActor
final class AppKitPlaylistPageView: FlippedView {
    private let bgView = WorkspaceBackgroundView()
    private let backdropHostView = FlippedView()
    private let backdropImageLayer = CALayer()
    private let surfaceGradientLayer = CAGradientLayer()
    private let blurBackdrop = PlaylistHeaderBlurEffectView()
    private let coverView = AppKitCoverView(size: 164, cornerRadius: 12)
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")
    private let descriptionScroll = NSScrollView()
    private let descriptionLabel = NSTextField(wrappingLabelWithString: "")
    let actionBar = AppKitPlaylistActionBarView()
    let contentContainer = FlippedView()

    private var toolbarClearance: CGFloat = 52
    private var isAlbum = false
    private var isActive = true
    private var currentBackground: PlaylistBackground = .standard
    private var currentCoverIdentity: DecodedCoverCache.Identity?
    private var loadedCover: (id: DecodedCoverCache.Identity, blurred: CGImage)?
    private var backdropTask: Task<Void, Never>?
    private var lastSurfaceKey: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(bgView)

        backdropHostView.wantsLayer = true
        backdropHostView.layer?.masksToBounds = true
        backdropHostView.isHidden = true
        backdropImageLayer.contentsGravity = .resizeAspectFill
        backdropImageLayer.masksToBounds = true
        backdropHostView.layer?.addSublayer(backdropImageLayer)
        surfaceGradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
        surfaceGradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        backdropHostView.layer?.addSublayer(surfaceGradientLayer)
        addSubview(backdropHostView)

        blurBackdrop.isHidden = true
        addSubview(blurBackdrop)
        addSubview(coverView)

        titleLabel.font = NSFont.systemFont(ofSize: 24, weight: .bold)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = 2
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.cell?.wraps = true
        titleLabel.cell?.isScrollable = false
        titleLabel.cell?.truncatesLastVisibleLine = true
        addSubview(titleLabel)

        metaLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingTail
        addSubview(metaLabel)

        descriptionLabel.font = NSFont.preferredFont(forTextStyle: .callout)
        descriptionLabel.textColor = .secondaryLabelColor
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.lineBreakMode = .byWordWrapping
        descriptionLabel.cell?.wraps = true
        descriptionLabel.cell?.isScrollable = false
        descriptionLabel.cell?.truncatesLastVisibleLine = false
        descriptionLabel.isSelectable = true

        let descClip = AppKitFlippedClipView()
        descClip.drawsBackground = false
        descriptionScroll.contentView = descClip
        descriptionScroll.drawsBackground = false
        descriptionScroll.borderType = .noBorder
        descriptionScroll.hasHorizontalScroller = false
        descriptionScroll.hasVerticalScroller = true
        descriptionScroll.autohidesScrollers = true
        descriptionScroll.scrollerStyle = .overlay
        descriptionScroll.documentView = descriptionLabel
        addSubview(descriptionScroll)

        addSubview(actionBar)
        addSubview(contentContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { backdropTask?.cancel() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        lastSurfaceKey = nil
        updateSurfaceGradient(contentY: contentContainer.frame.minY)
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        if abs(toolbarClearance - clearance) > 0.5 {
            toolbarClearance = clearance
            needsLayout = true
        }
    }

    func setContentView(_ view: NSView) {
        for sub in contentContainer.subviews { sub.removeFromSuperview() }
        view.frame = contentContainer.bounds
        view.autoresizingMask = [.width, .height]
        contentContainer.addSubview(view)
    }

    func configure(sourceID: String, info: PlaylistPageInfo, store: AppStore, isActive: Bool, isAlbum: Bool = false) {
        self.isAlbum = isAlbum
        self.isActive = isActive
        self.currentBackground = info.background

        titleLabel.stringValue = info.title
        var metaParts: [String] = []
        if let owner = info.owner, !owner.isEmpty { metaParts.append(owner) }
        for tag in info.tags { metaParts.append("#\(tag)") }
        if let count = info.trackCount { metaParts.append("\(count) 首歌曲") }
        metaLabel.stringValue = metaParts.joined(separator: "   ")

        let desc = info.description ?? ""
        descriptionLabel.stringValue = desc
        descriptionLabel.maximumNumberOfLines = 0
        descriptionLabel.cell?.truncatesLastVisibleLine = false
        descriptionLabel.isSelectable = true
        descriptionScroll.hasVerticalScroller = true
        descriptionScroll.isHidden = desc.isEmpty
        descriptionScroll.toolTip = desc.isEmpty ? nil : desc
        descriptionScroll.contentView.scroll(to: .zero)

        coverView.configure(sourceID: sourceID, coverID: info.thumbnailCoverID, store: store, isActive: isActive, maximumPixelSize: 384)

        let nextIdentity: DecodedCoverCache.Identity? = {
            guard let coverID = info.effectiveBackdropCoverID, !coverID.isEmpty, !sourceID.isEmpty else { return nil }
            return store.coverIdentity(sourceID: sourceID, coverID: coverID)
        }()
        if currentCoverIdentity != nextIdentity {
            currentCoverIdentity = nextIdentity
            loadedCover = nil
            loadBackdrop(identity: nextIdentity, store: store)
        } else if isActive, let nextIdentity, loadedCover?.id != nextIdentity, backdropTask == nil {
            loadBackdrop(identity: nextIdentity, store: store)
        }

        syncBackdropAppearance()
        needsLayout = true
    }

    private func loadBackdrop(identity: DecodedCoverCache.Identity?, store: AppStore) {
        backdropTask?.cancel()
        backdropTask = nil
        guard isActive, let identity else { return }
        if let cached = store.cachedCoverImage(sourceID: identity.sourceID, coverID: identity.coverID, maximumPixelSize: 640) {
            let blurred = AppKitPlaylistArtworkBlurCache.blurred(for: identity, source: cached.cgImage)
            loadedCover = (identity, blurred)
            return
        }
        backdropTask = Task { @MainActor [weak self] in
            let bitmap = await store.coverImage(
                sourceID: identity.sourceID, coverID: identity.coverID, maximumPixelSize: 640, timing: .immediate)
            guard let self, !Task.isCancelled, self.currentCoverIdentity == identity else { return }
            self.backdropTask = nil
            if let bitmap {
                let blurred = AppKitPlaylistArtworkBlurCache.blurred(for: identity, source: bitmap.cgImage)
                self.loadedCover = (identity, blurred)
                self.syncBackdropAppearance()
            }
        }
    }

    private func resolvedBackdropImage() -> CGImage? {
        if let loadedCover, loadedCover.id == currentCoverIdentity {
            return loadedCover.blurred
        }
        return AppKitPlaylistArtworkBlurCache.blurred(fallback: currentBackground)
    }

    private func computedContentY(forWidth w: CGFloat) -> CGFloat {
        let topPad = max(20, toolbarClearance)
        let coverSide: CGFloat = w >= 720 ? 176 : 144
        return topPad + coverSide + 18 + 36 + 24
    }

    private func syncBackdropAppearance() {
        let image = resolvedBackdropImage()
        let hasBackdrop = image != nil
        let w = bounds.width
        let h = bounds.height
        let contentY = contentContainer.frame.minY > 0 ? contentContainer.frame.minY : computedContentY(forWidth: w)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if w > 1, h > 1 {
            backdropHostView.frame = bounds
            backdropImageLayer.frame = bounds
            surfaceGradientLayer.frame = bounds
            updateSurfaceGradient(contentY: contentY)
        }
        backdropImageLayer.contents = image
        backdropHostView.isHidden = !hasBackdrop
        let hideBlur = !hasBackdrop || !isActive
        blurBackdrop.isHidden = hideBlur
        blurBackdrop.backdropLayer?.isHidden = hideBlur
        if !hideBlur, w > 1, contentY > 0 {
            blurBackdrop.frame = CGRect(x: 0, y: 0, width: w, height: contentY)
            blurBackdrop.configure(
                fadeStart: contentY + PlaylistHeaderBlurMetrics.seamOverscan,
                bottomOverscan: PlaylistHeaderBlurMetrics.seamOverscan)
        }
        CATransaction.commit()
    }

    private func updateSurfaceGradient(contentY: CGFloat) {
        let h = bounds.height
        guard h > 1 else { return }
        let increased = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let headerOpacity: Double = increased ? 0.72 : 0.28
        let bodyOpacity: Double = increased ? 0.92 : 0.76
        let key = "\(effectiveAppearance.name.rawValue):\(increased):\(Int(h.rounded())):\(Int(contentY.rounded()))"
        guard key != lastSurfaceKey else { return }
        lastSurfaceKey = key

        let bottom = contentY + AppKitVirtualTrackListView.headerHeight
        let fadeStart = max(0, bottom - PlaylistHeaderBlurMetrics.surfaceFadeInset)
        let fadeEnd = min(h, bottom + PlaylistHeaderBlurMetrics.surfaceFadeExtension)
        let startFraction = max(0, min(1, fadeStart / h))
        let endFraction = max(startFraction, min(1, fadeEnd / h))

        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let surface = isDark ? NSColor.windowBackgroundColor : NSColor.underPageBackgroundColor
            let steps = 12
            var colors: [CGColor] = [surface.withAlphaComponent(headerOpacity).cgColor]
            var locations: [NSNumber] = [0]
            if endFraction > startFraction {
                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let ease = 1 - PlaylistHeaderBlurMetrics.cosineAlpha(progress: t)
                    let opacity = headerOpacity + (bodyOpacity - headerOpacity) * Double(ease)
                    let loc = startFraction + (endFraction - startFraction) * t
                    colors.append(surface.withAlphaComponent(opacity).cgColor)
                    locations.append(NSNumber(value: Double(loc)))
                }
            }
            if endFraction < 1 {
                colors.append(surface.withAlphaComponent(bodyOpacity).cgColor)
                locations.append(1)
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surfaceGradientLayer.colors = colors
            surfaceGradientLayer.locations = locations
            CATransaction.commit()
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        bgView.frame = bounds
        backdropHostView.frame = bounds

        let topPad = max(20, toolbarClearance)
        let padX: CGFloat = 28
        let coverSide: CGFloat = w >= 720 ? 176 : 144

        coverView.frame = CGRect(x: padX, y: topPad, width: coverSide, height: coverSide)
        let textX = padX + coverSide + 20
        let textW = max(120, w - textX - padX)

        titleLabel.preferredMaxLayoutWidth = textW
        let titleH = titleLabel.cell.map {
            ceil($0.cellSize(forBounds: CGRect(x: 0, y: 0, width: textW, height: 64)).height)
        } ?? ceil(titleLabel.sizeThatFits(NSSize(width: textW, height: 64)).height)
        titleLabel.frame = CGRect(x: textX, y: topPad, width: textW, height: min(64, titleH))
        let metaY = titleLabel.frame.maxY + 9
        metaLabel.frame = CGRect(x: textX, y: metaY, width: textW, height: 20)

        let descY = metaY + 29
        let descH = max(0, coverView.frame.maxY - descY)
        let descW = max(120, min(520, textW))
        descriptionScroll.frame = CGRect(x: textX, y: descY, width: descW, height: descH)
        let contentDescW = max(80, descW - 8)
        descriptionLabel.preferredMaxLayoutWidth = contentDescW
        let measuredDescH = descriptionLabel.cell.map {
            ceil($0.cellSize(forBounds: CGRect(x: 0, y: 0, width: contentDescW, height: 10_000)).height)
        } ?? ceil(descriptionLabel.sizeThatFits(NSSize(width: contentDescW, height: 10_000)).height)
        descriptionLabel.frame = CGRect(x: 0, y: 0, width: contentDescW, height: max(descH, measuredDescH))

        let actionY = coverView.frame.maxY + 18
        actionBar.frame = CGRect(x: padX, y: actionY, width: max(200, w - padX * 2), height: 36)

        let contentY = actionY + 36 + 24
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backdropImageLayer.frame = bounds
        surfaceGradientLayer.frame = bounds
        CATransaction.commit()
        updateSurfaceGradient(contentY: contentY)

        let topHeight = max(0, contentY)
        blurBackdrop.frame = CGRect(x: 0, y: 0, width: w, height: topHeight)
        if !blurBackdrop.isHidden, topHeight > 0 {
            blurBackdrop.configure(
                fadeStart: topHeight + PlaylistHeaderBlurMetrics.seamOverscan,
                bottomOverscan: PlaylistHeaderBlurMetrics.seamOverscan)
        }
        contentContainer.frame = CGRect(x: 0, y: contentY, width: w, height: max(0, h - contentY))
    }
}

/// Pure AppKit floating "回到正在播放" button (replaces `PlaybackFollowButton`).
final class AppKitFollowPlaybackButton: NSView {
    private let glass = NativeGlassContainer(shape: .capsule, interactive: true)
    private let button = AppKitLayerButton()
    var onTap: (() -> Void)? {
        didSet { button.onTap = onTap }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 132, height: 34))
        addSubview(glass)
        button.title = "回到当前播放"
        button.symbolName = "dot.radiowaves.left.and.right"
        button.symbolPointSize = 12
        button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        button.foregroundColorProvider = { .labelColor }
        button.toolTip = "恢复列表自动跟随，不改变播放进度"
        glass.contentContainer.addSubview(button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        glass.frame = bounds
        button.frame = bounds
    }
}
