import AppKit
import MusicCore
import QuartzCore

/// Pure AppKit Playback Details View Controller replacing `PlaybackDetailView`, `PlaybackDetailHost`,
/// `SynchronizedLyricsView`, `PlaybackCommentsPanel`, `PlaybackDetailActions`, and `PlayerQueuePopover`.
@MainActor
final class AppKitPlaybackDetailViewController: NSViewController {
    private let store: AppStore
    private let presentation: PlaybackDetailPresentation
    var onRetryLyrics: (() -> Void)?
    var onClose: (() -> Void)?

    private let rootView = FlippedView()
    private let lyricsContainer = FlippedView()
    private let lyricScrollView = TimedLyricScrollView()
    private let plainScrollView = NSScrollView()
    private let plainTextView = NSTextView()
    private let lyricStatusView = AppKitEmptyStateView()
    private let lyricSpinner = NSProgressIndicator()
    private let lyricFollowGlass = NativeGlassContainer(shape: .capsule, interactive: true)
    private let lyricFollowButton = AppKitLayerButton()

    // Comments side panel
    private let commentsDivider = CALayer()
    private let commentsPanel = AppKitCommentsPanelView()
    private let commentsModel = PlaybackCommentsModel()
    private var showComments = false
    private var lastCommentsVisible = false
    private var lastLyricsHostSize = CGSize.zero
    private var lastCommentsSymbol: String?

    // Bottom floating dark Liquid Glass playback bar (restored from PlaybackDetailView)
    private let barGlass = NativeGlassContainer(shape: .rounded(22))
    private let barContainer = DetailBarContainerView()
    private let coverButton = DetailBarTapView()
    private let coverView = AppKitCoverView(size: 38, cornerRadius: 6)
    private let coverHoverLayer = CALayer()
    private let coverHoverIcon = CALayer()
    private var coverTrackingArea: NSTrackingArea?
    private let titleLabel = NSTextField(labelWithString: "")
    private let artistLabel = NSTextField(labelWithString: "")

    private let centerControlsContainer = FlippedView()
    private let modeButton = AppKitLayerButton()
    private let prevButton = AppKitLayerButton()
    private let toggleButton = DetailBarTapView(dimsOnPress: true)
    private let toggleBgLayer = CALayer()
    private let toggleSurface = PlaybackToggleSurface()
    private let toggleErrorIcon = NSImageView()
    private let nextButton = AppKitLayerButton()
    private let favButton = DetailBarTapView()
    private let favSurface = FavoriteHeartbeatSurface()

    private let elapsedLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let progressSlider = NSSlider()
    private var isSeeking = false
    private var seekTrackID: String?

    private let qualityButton = AppKitLayerButton()
    private let qualityGlass = NativeGlassContainer(shape: .capsule)
    private let qualityClipHost = FlippedView()
    private let qualityContentView = DetailBarContainerView()
    private let qualitySegmented = TracklessTabSegmentedControl(
        labels: PlaybackQuality.allCases.map(\.appKitShortTitle), trackingMode: .selectOne, target: nil, action: nil)
    private let qualityDismissAnchor = PlaybackQualityScrollAnchor()
    private var qualityExpanded = false
    private var qualityGlassMounted = false
    private let qualityAnimator = InlineExpansionAnimator()
    private var qualityAnimRevision = 0
    private var previewQuality: PlaybackQuality?
    private var pendingQuality: PlaybackQuality?
    private var qualitySelectionTask: Task<Void, Never>?
    private var qualitySelectionRevision = UUID()
    private var qualityTask: Task<Void, Never>?
    private var qualityFailure: String?
    private var lastQualitySymbol: String?

    private let commentsButtonGroup = FlippedView()
    private let commentsButton = AppKitLayerButton()
    private let commentsBadgeBg = CALayer()
    private let commentsBadge = NSTextField(labelWithString: "")

    private let volumeButton = AppKitLayerButton()
    private let volumeGlass = NativeGlassContainer(shape: .capsule)
    private let volumeClipHost = FlippedView()
    private let volumeContentView = DetailBarContainerView()
    private let volumeSlider = NSSlider()
    private let volumePercentLabel = NSTextField(labelWithString: "100%")
    private let volumeScrollAnchor = VolumeScrollAnchor()
    private var volumeExpanded = false
    private var volumeGlassMounted = false
    private let volumeAnimator = InlineExpansionAnimator()
    private var volumeAnimRevision = 0
    private var lastVolumeSymbol: String?
    private var lastModeSymbol: String?

    private let shareButton = AppKitLayerButton()
    private let queueButton = AppKitLayerButton()

    private let errorLabel = NSTextField(labelWithString: "")
    private let noticeLabel = NSTextField(labelWithString: "")

    private var artwork: PlaybackArtworkSnapshot?
    private var lyrics: PlaybackLyricsContent = .loading
    private var followingLyrics = true
    private var lastTrackIdentity = ""
    private var lastBoundaryKey = ""
    private var stopCueObserver: (() -> Void)?
    nonisolated(unsafe) private var escapeMonitor: Any?
    private var observation: ObservationSubscription?
    private var activePopover: NSPopover?
    private var qualityAvailability: [PlaybackQuality: Bool] = [:]

    init(store: AppStore, presentation: PlaybackDetailPresentation) {
        self.store = store
        self.presentation = presentation
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    func tearDown() {
        stopCueObserver?()
        stopCueObserver = nil
        qualityTask?.cancel()
        qualityTask = nil
        qualitySelectionTask?.cancel()
        qualitySelectionTask = nil
        volumeScrollAnchor.isEnabled = false
        qualityDismissAnchor.isEnabled = false
        volumeAnimator.stop()
        qualityAnimator.stop()
        observation?.invalidate()
        observation = nil
        if let escapeMonitor {
            NSEvent.removeMonitor(escapeMonitor)
            self.escapeMonitor = nil
        }
        lyricScrollView.stopFollowingAnimation()
        commentsPanel.stop()
    }

    override func loadView() {
        view = rootView
        rootView.wantsLayer = true
        rootView.appearance = NSAppearance(named: .darkAqua)

        setupLyricsArea()
        setupCommentsArea()
        setupBottomBar()

        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, event.keyCode == 53,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      !self.rootView.isHidden, let window = self.rootView.window,
                      event.window === window, window.attachedSheet == nil, NSApp.modalWindow == nil
                else { return false }
                if self.volumeExpanded {
                    self.setVolumeExpanded(false)
                    return true
                }
                if self.qualityExpanded {
                    self.setQualityExpanded(false)
                    return true
                }
                self.onClose?()
                return true
            }
            return handled ? nil : event
        }

        observation = ObservationSubscription { [weak self] in
            self?.syncAll()
        }
    }

    private func setupLyricsArea() {
        lyricsContainer.wantsLayer = true
        lyricsContainer.appearance = NSAppearance(named: .darkAqua)
        rootView.addSubview(lyricsContainer)

        lyricScrollView.appearance = NSAppearance(named: .darkAqua)
        lyricsContainer.addSubview(lyricScrollView)

        plainScrollView.drawsBackground = false
        plainScrollView.borderType = .noBorder
        plainScrollView.hasVerticalScroller = true
        plainScrollView.autohidesScrollers = true
        plainScrollView.isHidden = true
        plainTextView.drawsBackground = false
        plainTextView.isEditable = false
        plainTextView.isSelectable = true
        plainTextView.alignment = .center
        plainTextView.textColor = .white
        plainTextView.font = NSFont.systemFont(ofSize: 20, weight: .medium)
        plainTextView.textContainerInset = NSSize(width: 40, height: 60)
        plainScrollView.documentView = plainTextView
        lyricsContainer.addSubview(plainScrollView)

        lyricStatusView.isHidden = true
        lyricsContainer.addSubview(lyricStatusView)

        lyricSpinner.style = .spinning
        lyricSpinner.isDisplayedWhenStopped = false
        lyricsContainer.addSubview(lyricSpinner)

        lyricFollowGlass.isHidden = true
        lyricFollowButton.title = "回到当前句"
        lyricFollowButton.symbolName = "scope"
        lyricFollowButton.symbolPointSize = 12
        lyricFollowButton.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        lyricFollowButton.foregroundColorProvider = { .white }
        lyricFollowButton.toolTip = "恢复自动跟随，不改变播放进度"
        lyricFollowButton.setAccessibilityIdentifier("lyrics-follow.resume")
        lyricFollowButton.onTap = { [weak self] in
            self?.followingLyrics = true
            self?.syncLyrics()
        }
        lyricFollowGlass.contentContainer.addSubview(lyricFollowButton)
        lyricsContainer.addSubview(lyricFollowGlass)
    }

    private func setupCommentsArea() {
        commentsDivider.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        commentsDivider.isHidden = true
        rootView.layer?.addSublayer(commentsDivider)

        commentsPanel.isHidden = true
        commentsPanel.appearance = NSAppearance(named: .darkAqua)
        rootView.addSubview(commentsPanel)
    }

    private func setupBottomBar() {
        barGlass.appearance = NSAppearance(named: .darkAqua)
        rootView.addSubview(barGlass)

        barContainer.wantsLayer = true
        barContainer.appearance = NSAppearance(named: .darkAqua)
        barGlass.contentContainer.addSubview(barContainer)

        // Left: 38x38 cover with chevron.down hover overlay + title/artist
        coverButton.toolTip = "收起播放详情"
        coverButton.setAccessibilityElement(true)
        coverButton.setAccessibilityRole(.button)
        coverButton.setAccessibilityIdentifier("player-details.artwork")
        coverButton.onTap = { [weak self] in self?.onClose?() }
        coverButton.addSubview(coverView)
        barContainer.addSubview(coverButton)

        coverHoverLayer.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        coverHoverLayer.cornerRadius = 6
        coverHoverLayer.opacity = 0
        coverButton.layer?.addSublayer(coverHoverLayer)

        coverHoverIcon.contentsGravity = .center
        coverHoverIcon.opacity = 0
        coverButton.layer?.addSublayer(coverHoverIcon)
        renderCoverHoverChevron()

        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityIdentifier("player-details.title")
        barContainer.addSubview(titleLabel)

        artistLabel.font = NSFont.systemFont(ofSize: 10, weight: .regular)
        artistLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        artistLabel.lineBreakMode = .byTruncatingTail
        artistLabel.setAccessibilityIdentifier("player-details.artist")
        barContainer.addSubview(artistLabel)

        // Center: transport row (hidden when inline volume/quality is open) + mini progress bar
        centerControlsContainer.wantsLayer = true
        barContainer.addSubview(centerControlsContainer)

        configureBarIcon(modeButton, in: centerControlsContainer, symbol: "list.number", size: 14, weight: .medium, tip: "播放模式") { [weak self] in
            guard let self else { return }
            self.store.player.cyclePlaybackMode()
            self.syncAll()
        }
        modeButton.dimsWhenDisabled = false
        modeButton.setAccessibilityIdentifier("player-details.playback-mode")

        configureBarIcon(prevButton, in: centerControlsContainer, symbol: "backward.end.fill", size: 20, weight: .semibold, tip: "上一首") { [weak self] in
            guard let self else { return }
            Task { await self.store.player.previous() }
        }
        prevButton.setAccessibilityIdentifier("player-details.previous")

        toggleButton.wantsLayer = true
        toggleBgLayer.cornerRadius = 25
        toggleBgLayer.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor
        toggleButton.layer?.addSublayer(toggleBgLayer)
        toggleButton.addSubview(toggleSurface)
        toggleErrorIcon.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 20, weight: .semibold))
        toggleErrorIcon.contentTintColor = .systemRed
        toggleErrorIcon.isHidden = true
        toggleButton.addSubview(toggleErrorIcon)
        toggleButton.setAccessibilityElement(true)
        toggleButton.setAccessibilityRole(.button)
        toggleButton.setAccessibilityIdentifier("player-details.toggle")
        toggleButton.onTap = { [weak self] in
            guard let self else { return }
            Task { await self.store.player.togglePlayPause() }
        }
        centerControlsContainer.addSubview(toggleButton)

        configureBarIcon(nextButton, in: centerControlsContainer, symbol: "forward.end.fill", size: 20, weight: .semibold, tip: "下一首") { [weak self] in
            guard let self else { return }
            Task { await self.store.player.next() }
        }
        nextButton.setAccessibilityIdentifier("player-details.next")

        favButton.wantsLayer = true
        favButton.clipsToBounds = false
        favButton.addSubview(favSurface)
        favButton.setAccessibilityElement(true)
        favButton.setAccessibilityRole(.button)
        favButton.setAccessibilityIdentifier("player-details.favorite")
        favButton.onTap = { [weak self] in
            guard let self, let track = self.store.player.currentTrack else { return }
            Task { await self.store.toggleFavorite(track) }
        }
        centerControlsContainer.addSubview(favButton)

        let mono = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        elapsedLabel.font = mono
        elapsedLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        durationLabel.font = mono
        durationLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        durationLabel.alignment = .right
        barContainer.addSubview(elapsedLabel)
        barContainer.addSubview(durationLabel)

        progressSlider.controlSize = .mini
        progressSlider.minValue = 0
        progressSlider.maxValue = 1
        progressSlider.isContinuous = true
        progressSlider.target = self
        progressSlider.action = #selector(progressChanged(_:))
        progressSlider.setAccessibilityLabel("播放进度")
        progressSlider.setAccessibilityIdentifier("player-details.progress")
        barContainer.addSubview(progressSlider)

        // Right tools: Quality, Comments, Volume, Share, Queue
        // Inline expanding glass pills sit behind their respective buttons and smoothly reveal leftward.
        qualityGlass.appearance = NSAppearance(named: .darkAqua)
        qualityGlass.isHidden = true
        qualityGlass.alphaValue = 0
        barContainer.addSubview(qualityGlass)

        qualityClipHost.wantsLayer = true
        qualityClipHost.clipsToBounds = true
        qualityClipHost.isHidden = true
        qualityContentView.wantsLayer = true
        qualityContentView.appearance = NSAppearance(named: .darkAqua)
        qualitySegmented.wantsLayer = true
        qualitySegmented.target = self
        qualitySegmented.action = #selector(qualitySegmentChanged(_:))
        qualitySegmented.segmentStyle = .automatic
        qualitySegmented.segmentDistribution = .fillEqually
        #if canImport(AppKit, _version: 2775)
        if #available(macOS 27.0, *) {
            qualitySegmented.role = .tabs
        }
        #endif
        if #available(macOS 26.0, *) {
            qualitySegmented.controlSize = .extraLarge
        } else {
            qualitySegmented.controlSize = .large
        }
        qualitySegmented.font = .systemFont(ofSize: 13)
        qualitySegmented.setAccessibilityLabel("音质")
        qualitySegmented.setAccessibilityIdentifier("player-details.quality.segments")
        for idx in PlaybackQuality.allCases.indices {
            qualitySegmented.setWidth(72, forSegment: idx)
        }
        qualityContentView.addSubview(qualitySegmented)
        qualityClipHost.addSubview(qualityContentView)
        barContainer.addSubview(qualityClipHost)

        qualityDismissAnchor.expandedLeadingWidth = 252
        qualityDismissAnchor.onDismiss = { [weak self] in self?.setQualityExpanded(false, animated: true) }
        qualityDismissAnchor.onStep = { [weak self] direction in
            self?.previewQualityStep(direction: direction)
        }
        qualityDismissAnchor.onCommit = { [weak self] in
            self?.commitPreviewQuality()
        }
        barContainer.addSubview(qualityDismissAnchor)

        configureBarIcon(qualityButton, in: barContainer, symbol: "waveform", size: 14, weight: .medium, tip: "音质") { [weak self] in
            guard let self else { return }
            self.setQualityExpanded(!self.qualityExpanded, animated: true)
        }
        qualityButton.setAccessibilityIdentifier("player-details.quality")

        commentsButtonGroup.wantsLayer = true
        commentsButtonGroup.clipsToBounds = false
        barContainer.addSubview(commentsButtonGroup)

        configureBarIcon(commentsButton, in: commentsButtonGroup, symbol: "text.bubble", size: 14, weight: .medium, tip: "歌曲评论") { [weak self] in
            self?.toggleComments()
        }
        commentsButton.setAccessibilityIdentifier("player-details.comments")

        commentsBadgeBg.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        commentsBadgeBg.cornerRadius = 5.5
        commentsBadgeBg.isHidden = true
        commentsButtonGroup.layer?.addSublayer(commentsBadgeBg)

        let badgeFontDesc = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold).fontDescriptor.withDesign(.rounded)
        commentsBadge.font = badgeFontDesc.flatMap { NSFont(descriptor: $0, size: 8) }
            ?? NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        commentsBadge.textColor = .white
        commentsBadge.alignment = .center
        commentsBadge.isHidden = true
        commentsButtonGroup.addSubview(commentsBadge)

        volumeGlass.appearance = NSAppearance(named: .darkAqua)
        volumeGlass.isHidden = true
        volumeGlass.alphaValue = 0
        barContainer.addSubview(volumeGlass)

        volumeClipHost.wantsLayer = true
        volumeClipHost.clipsToBounds = true
        volumeClipHost.isHidden = true
        volumeContentView.wantsLayer = true
        volumeContentView.appearance = NSAppearance(named: .darkAqua)
        volumeSlider.controlSize = .small
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged(_:))
        volumeSlider.setAccessibilityLabel("音量")
        volumeSlider.setAccessibilityIdentifier("player-details.volume-slider")
        volumePercentLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        volumePercentLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        volumePercentLabel.alignment = .right
        volumeContentView.addSubview(volumeSlider)
        volumeContentView.addSubview(volumePercentLabel)
        volumeClipHost.addSubview(volumeContentView)
        barContainer.addSubview(volumeClipHost)

        volumeScrollAnchor.expandedLeadingWidth = 198
        volumeScrollAnchor.onDismiss = { [weak self] in self?.setVolumeExpanded(false, animated: true) }
        volumeScrollAnchor.onAdjustment = { [weak self] delta in
            guard let self else { return }
            let next = min(1, max(0, self.store.player.volume + delta))
            if next != self.store.player.volume { self.store.player.volume = next }
        }
        barContainer.addSubview(volumeScrollAnchor)

        configureBarIcon(volumeButton, in: barContainer, symbol: "speaker.wave.3.fill", size: 14, weight: .medium, tip: "音量") { [weak self] in
            guard let self else { return }
            self.setVolumeExpanded(!self.volumeExpanded, animated: true)
        }
        volumeButton.setAccessibilityIdentifier("player-details.volume")

        configureBarIcon(shareButton, in: barContainer, symbol: "square.and.arrow.up", size: 14, weight: .medium, tip: "分享歌曲") { [weak self] in
            self?.presentShare()
        }
        shareButton.setAccessibilityIdentifier("player-details.share")

        configureBarIcon(queueButton, in: barContainer, symbol: "list.bullet", size: 14, weight: .medium, tip: "播放队列") { [weak self] in
            self?.toggleQueuePopover()
        }
        queueButton.setAccessibilityIdentifier("player-details.queue")

        // Optional error / notice caption beneath the 80pt control row
        errorLabel.font = NSFont.systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.alignment = .center
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.isHidden = true
        barContainer.addSubview(errorLabel)

        noticeLabel.font = NSFont.systemFont(ofSize: 11)
        noticeLabel.textColor = NSColor.white.withAlphaComponent(0.65)
        noticeLabel.alignment = .center
        noticeLabel.lineBreakMode = .byTruncatingTail
        noticeLabel.isHidden = true
        barContainer.addSubview(noticeLabel)
    }

    private func renderCoverHoverChevron() {
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        guard let sym = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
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
        let rect = CGRect(
            x: (size.width - sym.size.width) * 0.5, y: (size.height - sym.size.height) * 0.5,
            width: sym.size.width, height: sym.size.height)
        sym.draw(in: rect)
        NSColor.white.set(); rect.fill(using: .sourceAtop)
        coverHoverIcon.contentsScale = scale
        coverHoverIcon.contents = rep.cgImage
    }

    private func configureBarIcon(
        _ btn: AppKitLayerButton, in parent: NSView, symbol: String, size: CGFloat,
        weight: NSFont.Weight = .semibold, tip: String, onTap: @escaping () -> Void
    ) {
        btn.symbolName = symbol
        btn.symbolPointSize = size
        btn.symbolWeight = weight
        btn.foregroundColorProvider = { .white }
        btn.toolTip = tip
        btn.setAccessibilityLabel(tip)
        btn.onTap = onTap
        parent.addSubview(btn)
    }

    func updateContent(artwork: PlaybackArtworkSnapshot?, lyrics: PlaybackLyricsContent) {
        self.artwork = artwork
        self.lyrics = lyrics
        syncAll()
    }

    private var commentBinding: LibraryBinding? {
        guard let track = store.player.currentTrack else { return nil }
        return playbackBindings(track: track, sources: store.sources).first { binding in
            store.sources.contains { $0.id == binding.sourceConnectionID && $0.kind == "qq" }
        }
    }

    private var trackIdentity: String {
        playbackPresentationIdentity(userID: store.user?.id, track: store.player.currentTrack, sources: store.sources)
    }

    private func syncAll() {
        let player = store.player
        let identity = trackIdentity
        if identity != lastTrackIdentity {
            lastTrackIdentity = identity
            followingLyrics = true
            qualitySelectionRevision = UUID()
            qualitySelectionTask?.cancel()
            qualitySelectionTask = nil
            previewQuality = nil
            pendingQuality = nil
            qualityTask?.cancel()
            qualityTask = nil
            qualityAvailability = [:]
            qualityFailure = nil
            setQualityExpanded(false, animated: false)
            setVolumeExpanded(false, animated: false)
            commentsModel.prepare(identity: identity)
            if let binding = commentBinding {
                let api = store.api
                let model = commentsModel
                Task { await model.loadInitial(api: api, binding: binding) }
            }
        }
        if !presentation.isPresented {
            followingLyrics = true
            qualitySelectionRevision = UUID()
            qualitySelectionTask?.cancel()
            qualitySelectionTask = nil
            previewQuality = nil
            pendingQuality = nil
            setVolumeExpanded(false, animated: false)
            setQualityExpanded(false, animated: false)
            activePopover?.close()
        }

        coverView.setDirectImage(artwork?.image?.cgImage)
        if let track = player.currentTrack {
            titleLabel.stringValue = track.title
            titleLabel.toolTip = track.title
            artistLabel.stringValue = track.artists.isEmpty ? "未知歌手" : track.artists.joined(separator: " / ")
            coverButton.setAccessibilityLabel("收起播放详情：\(track.title)")
        }

        let duration = max(player.duration, 1)
        let pos = min(max(isSeeking ? progressSlider.doubleValue : (presentation.isPresented ? player.progressDisplayPosition : presentation.standbyPosition), 0), duration)
        elapsedLabel.stringValue = durationText(pos)
        durationLabel.stringValue = durationText(player.duration)
        progressSlider.maxValue = duration
        if !isSeeking { progressSlider.doubleValue = pos }
        progressSlider.isEnabled = player.canSeek

        let hideVolumeCovered = volumeExpanded || volumeGlassMounted
        let hideCenter = hideVolumeCovered || qualityExpanded || qualityGlassMounted
        centerControlsContainer.isHidden = hideCenter

        let mode = player.playbackMode
        let modeSym = mode.appKitSymbol
        if let prev = lastModeSymbol, prev != modeSym, !AppKitAccessibility.reduceMotion {
            addSymbolCrossfade(to: modeButton.layer)
        }
        lastModeSymbol = modeSym
        modeButton.symbolName = modeSym
        modeButton.isEnabled = !player.isPersonalRadio
        modeButton.toolTip = player.isPersonalRadio
            ? "猜你喜欢会自动续播"
            : "当前为\(mode.appKitTitle)，点按切换为\(mode.next.appKitTitle)"
        modeButton.setAccessibilityValue(mode.appKitTitle)
        modeButton.setAccessibilityHelp("切换为\(mode.next.appKitTitle)")

        let hasError = player.error != nil
        toggleErrorIcon.isHidden = !hasError
        toggleSurface.isHidden = hasError
        toggleSurface.update(
            isPlaying: player.showsPauseControl, pointSize: 20,
            animate: !AppKitAccessibility.reduceMotion,
            isActive: presentation.isPresented && !hideCenter)
        toggleButton.toolTip = player.error ?? (player.showsPauseControl ? "暂停" : "继续播放")

        let tid = player.currentTrack?.id
        favSurface.configure(
            pointSize: 16,
            state: FavoriteSymbolState(
                itemID: tid,
                isFavorite: tid.map { store.isFavorite($0) } ?? false,
                isAdding: tid.map { store.isAddingFavorite($0) } ?? false,
                isUpdating: tid.map { store.isUpdatingFavorite($0) } ?? false,
                isActive: presentation.isPresented && !hideCenter,
                reduceMotion: AppKitAccessibility.reduceMotion,
                usesWhiteOutline: true, usesBlackOutline: false))

        let hasTrack = player.currentTrack != nil
        qualityButton.isHidden = !hasTrack || hideVolumeCovered
        let qualSym = player.playbackQuality.appKitSymbol
        if let prev = lastQualitySymbol, prev != qualSym, !AppKitAccessibility.reduceMotion {
            addSymbolCrossfade(to: qualityButton.layer)
        }
        lastQualitySymbol = qualSym
        qualityButton.symbolName = qualSym
        qualityButton.toolTip = qualityFailure ?? "音质 · \(player.playbackQuality.appKitTitle)"
        qualityButton.setAccessibilityValue(player.playbackQuality.appKitTitle)
        syncQualitySegments()

        let hasComments = commentBinding != nil
        commentsButtonGroup.isHidden = !hasTrack || hideVolumeCovered
        commentsButton.isEnabled = hasComments
        let commSym = showComments ? "text.bubble.fill" : "text.bubble"
        if let prev = lastCommentsSymbol, prev != commSym, !AppKitAccessibility.reduceMotion {
            addSymbolCrossfade(to: commentsButton.layer)
        }
        lastCommentsSymbol = commSym
        commentsButton.symbolName = commSym
        commentsButton.toolTip = showComments ? "收起评论" : "歌曲评论"
        if !commentsButtonGroup.isHidden, let total = commentsModel.total {
            commentsBadge.stringValue = total > 999 ? "999+" : "\(total)"
            commentsBadge.isHidden = false
            commentsBadgeBg.isHidden = false
        } else {
            commentsBadge.isHidden = true
            commentsBadgeBg.isHidden = true
        }

        volumeSlider.doubleValue = player.volume
        volumePercentLabel.stringValue = "\(Int(player.volume * 100))%"
        let v = player.volume
        let volSym = v == 0 ? "speaker.slash.fill" : (v < 1.0 / 3 ? "speaker.wave.1.fill" : (v < 2.0 / 3 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"))
        if let prev = lastVolumeSymbol, prev != volSym, !AppKitAccessibility.reduceMotion {
            addSymbolCrossfade(to: volumeButton.layer)
        }
        lastVolumeSymbol = volSym
        volumeButton.symbolName = volSym
        volumeButton.setAccessibilityValue("\(Int(v * 100))%")
        if !volumeAnimator.isAnimating {
            volumeGlass.isHidden = !volumeGlassMounted
            volumeClipHost.isHidden = !volumeGlassMounted
        }
        volumeScrollAnchor.isEnabled = volumeExpanded && presentation.isPresented && !qualityExpanded

        if !qualityAnimator.isAnimating {
            qualityGlass.isHidden = !qualityGlassMounted
            qualityClipHost.isHidden = !qualityGlassMounted
        }
        qualityDismissAnchor.isEnabled = qualityExpanded && presentation.isPresented && !volumeExpanded

        shareButton.isHidden = !hasTrack
        queueButton.isHidden = player.isPersonalRadio

        if let err = player.error, !err.isEmpty {
            errorLabel.stringValue = err
            errorLabel.isHidden = false
        } else {
            errorLabel.isHidden = true
        }
        if let notice = player.playbackNotice, !notice.isEmpty {
            noticeLabel.stringValue = notice
            noticeLabel.isHidden = false
        } else {
            noticeLabel.isHidden = true
        }

        // Comments panel visibility
        let commentsVisible = showComments && presentation.isPresented && commentBinding != nil
        commentsPanel.isHidden = !commentsVisible
        commentsDivider.isHidden = !commentsVisible
        if commentsVisible, let binding = commentBinding {
            commentsPanel.configure(
                model: commentsModel, api: store.api, binding: binding,
                trackTitle: player.currentTrack?.title ?? "")
        }

        syncLyrics()
        viewDidLayout()
    }

    private func syncLyrics() {
        let player = store.player
        let isPresented = presentation.isPresented
        let dismissComments: () -> Void = { [weak self] in
            if self?.showComments == true { self?.showComments = false; self?.syncAll() }
        }

        switch lyrics {
        case .loading:
            lyricScrollView.isHidden = true; plainScrollView.isHidden = true; lyricStatusView.isHidden = true; lyricFollowGlass.isHidden = true
            lyricSpinner.startAnimation(nil)
            stopCueObserver?(); stopCueObserver = nil; lastBoundaryKey = ""
        case .failed:
            lyricScrollView.isHidden = true; plainScrollView.isHidden = true; lyricSpinner.stopAnimation(nil); lyricFollowGlass.isHidden = true
            lyricStatusView.isHidden = false
            lyricStatusView.configure(symbol: "wifi.exclamationmark", title: "歌词加载失败", detail: "请检查网络后重试。", buttonTitle: "重试") { [weak self] in
                self?.onRetryLyrics?()
            }
            stopCueObserver?(); stopCueObserver = nil; lastBoundaryKey = ""
        case .unavailable:
            lyricScrollView.isHidden = true; plainScrollView.isHidden = true; lyricSpinner.stopAnimation(nil); lyricFollowGlass.isHidden = true
            lyricStatusView.isHidden = false
            lyricStatusView.configure(symbol: "text.quote", title: "这首歌暂时没有歌词", detail: "", buttonTitle: nil)
            stopCueObserver?(); stopCueObserver = nil; lastBoundaryKey = ""
        case .loaded(let timeline):
            lyricSpinner.stopAnimation(nil)
            if timeline.sungCues.isEmpty {
                lyricScrollView.isHidden = true; lyricFollowGlass.isHidden = true
                stopCueObserver?(); stopCueObserver = nil; lastBoundaryKey = ""
                if timeline.plainText.isEmpty {
                    plainScrollView.isHidden = true; lyricStatusView.isHidden = false
                    lyricStatusView.configure(symbol: "text.quote", title: "这首歌暂时没有歌词", detail: "", buttonTitle: nil)
                } else {
                    lyricStatusView.isHidden = true; plainScrollView.isHidden = false
                    var full = timeline.plainText
                    if let trans = timeline.plainTranslation, !trans.isEmpty { full += "\n\n" + trans }
                    if plainTextView.string != full { plainTextView.string = full }
                }
            } else {
                lyricStatusView.isHidden = true; plainScrollView.isHidden = true; lyricScrollView.isHidden = false
                lyricFollowGlass.isHidden = followingLyrics
                let cues = timeline.sungCues
                let time = player.isPlaying ? player.lyricPlaybackPosition() : (isPresented ? player.progressDisplayPosition : presentation.standbyPosition)
                let clockID = player.lyricClockID
                let boundaryKey = "\(trackIdentity):\(clockID.debugDescription):\(cues.count)"
                if boundaryKey != lastBoundaryKey {
                    lastBoundaryKey = boundaryKey
                    stopCueObserver?()
                    let starts = cues.map { $0.time + 0.008 }.filter { $0 > 0 }
                    stopCueObserver = starts.isEmpty ? nil : player.observeLyricBoundaries(starts) { [weak self] in
                        self?.syncLyrics()
                    }
                }
                let config = TimedLyricsViewport(
                    cues: cues,
                    activeRow: timeline.activeSungCueIndex(at: time),
                    position: time,
                    isPlaying: player.isPlaying,
                    clock: { [weak player] in player?.lyricPlaybackPosition() ?? 0 },
                    canSeek: player.canSeek,
                    centered: true,
                    following: followingLyrics,
                    isPresented: isPresented,
                    onManualScroll: { [weak self] in
                        if self?.followingLyrics == true { self?.followingLyrics = false; self?.syncLyrics() }
                    },
                    onSeek: { [weak self] target in
                        self?.followingLyrics = true
                        self?.store.player.seek(to: target)
                        self?.syncLyrics()
                    },
                    onBackgroundClick: dismissComments)
                lyricScrollView.configure(config, animated: !AppKitAccessibility.reduceMotion)
            }
        }
    }

    private func addSymbolCrossfade(to layer: CALayer?, duration: CFTimeInterval = 0.18) {
        guard let layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "symbol-crossfade")
    }

    private static func centeredTransform(
        tx: CGFloat = 0, ty: CGFloat = 0, scale: CGFloat = 1, degrees: CGFloat = 0, size: CGSize
    ) -> CATransform3D {
        let cx = size.width * 0.5
        let cy = size.height * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx + tx, cy + ty, 0)
        if degrees != 0 { t = CATransform3DRotate(t, degrees * .pi / 180, 0, 0, 1) }
        if scale != 1 { t = CATransform3DScale(t, scale, scale, 1) }
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }

    private func toggleComments() {
        guard commentBinding != nil else { return }
        showComments.toggle()
        if !AppKitAccessibility.reduceMotion {
            animateCommentsButton()
        }
        syncAll()
    }

    private func animateCommentsButton() {
        guard let layer = commentsButtonGroup.layer else { return }
        let size = commentsButtonGroup.bounds.size.width > 1 ? commentsButtonGroup.bounds.size : CGSize(width: 32, height: 32)
        let rest = CATransform3DIdentity
        let peak = Self.centeredTransform(tx: 8, ty: -3.5, degrees: 12, size: size)
        let anim = CAKeyframeAnimation(keyPath: "transform")
        anim.values = [
            NSValue(caTransform3D: rest),
            NSValue(caTransform3D: peak),
            NSValue(caTransform3D: peak),
            NSValue(caTransform3D: rest),
        ]
        anim.keyTimes = [0.0, NSNumber(value: 0.14 / 0.43), NSNumber(value: 0.23 / 0.43), 1.0]
        anim.timingFunctions = [
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .linear),
            CAMediaTimingFunction(name: .easeInEaseOut),
        ]
        anim.duration = 0.43
        anim.isRemovedOnCompletion = true
        layer.removeAnimation(forKey: "comments-hop")
        layer.add(anim, forKey: "comments-hop")
    }

    private func animateVolumeButtonScale(expanded: Bool, animated: Bool) {
        guard let layer = volumeButton.layer else { return }
        let size = volumeButton.bounds.size.width > 1 ? volumeButton.bounds.size : CGSize(width: 32, height: 32)
        let target = (expanded && !AppKitAccessibility.reduceMotion)
            ? Self.centeredTransform(scale: 1.08, size: size)
            : CATransform3DIdentity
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
        let y = round(volumeButton.frame.midY - 18)
        let maxW: CGFloat = 32 + 198
        let revealW: CGFloat = 190
        let w = maxW * p
        let clipW = max(0, min(revealW, w - 40))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        volumeGlass.isHidden = (p <= 0.001)
        volumeGlass.alphaValue = p
        volumeGlass.frame = CGRect(x: rightX - w, y: y, width: w, height: 36)
        volumeClipHost.isHidden = (clipW <= 0.5)
        volumeClipHost.frame = CGRect(x: rightX - 40 - clipW, y: y, width: clipW, height: 36)
        volumeContentView.frame = CGRect(x: 0, y: 0, width: revealW, height: 36)
        volumeSlider.frame = CGRect(x: 12, y: 9, width: 132, height: 18)
        volumePercentLabel.frame = CGRect(x: 150, y: 10, width: 34, height: 16)
        CATransaction.commit()
    }

    private func applyQualityExpansion(_ p: CGFloat) {
        let rightX = qualityButton.frame.maxX
        let y = round(qualityButton.frame.midY - 18)
        let maxW: CGFloat = 32 + 252
        let revealW: CGFloat = 244
        let w = maxW * p
        let clipW = max(0, min(revealW, w - 40))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        qualityGlass.isHidden = (p <= 0.001)
        qualityGlass.alphaValue = p
        qualityGlass.frame = CGRect(x: rightX - w, y: y, width: w, height: 36)
        qualityClipHost.clipsToBounds = (p < 0.999)
        qualityClipHost.isHidden = (clipW <= 0.5)
        qualityClipHost.frame = CGRect(x: rightX - 40 - clipW, y: y, width: clipW, height: 36)
        qualityContentView.frame = CGRect(x: 0, y: 0, width: revealW, height: 36)
        layoutQualitySegmented()
        CATransaction.commit()
    }

    private func setVolumeExpanded(_ expanded: Bool, animated: Bool = true) {
        guard expanded != volumeExpanded || (!animated && (volumeGlassMounted || volumeAnimator.isAnimating || volumeAnimator.progress > 0)) else { return }
        if expanded && (qualityExpanded || qualityGlassMounted) {
            setQualityExpanded(false, animated: false)
        }
        volumeAnimRevision &+= 1
        let rev = volumeAnimRevision
        volumeExpanded = expanded
        animateVolumeButtonScale(expanded: expanded, animated: animated)

        let canAnimate = animated && !AppKitAccessibility.reduceMotion && volumeButton.frame.width > 1 && barContainer.window != nil
        if !canAnimate {
            volumeGlassMounted = expanded
            volumeAnimator.snap(to: expanded ? 1 : 0) { [weak self] p in
                self?.applyVolumeExpansion(p)
            }
            syncAll()
            return
        }

        if expanded {
            volumeGlassMounted = true
            syncAll()
            volumeAnimator.animate(in: barContainer, to: 1, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyVolumeExpansion(p)
            }, onComplete: { [weak self] in
                guard let self, self.volumeAnimRevision == rev else { return }
                self.syncAll()
            })
        } else {
            volumeScrollAnchor.isEnabled = false
            volumeAnimator.animate(in: barContainer, to: 0, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyVolumeExpansion(p)
            }, onComplete: { [weak self] in
                guard let self, self.volumeAnimRevision == rev, !self.volumeExpanded else { return }
                self.volumeGlassMounted = false
                self.syncAll()
            })
        }
    }

    private func setQualityExpanded(_ expanded: Bool, animated: Bool = true) {
        guard expanded != qualityExpanded || (!animated && (qualityGlassMounted || qualityAnimator.isAnimating || qualityAnimator.progress > 0)) else { return }
        if expanded && (volumeExpanded || volumeGlassMounted) {
            setVolumeExpanded(false, animated: false)
        }
        qualityAnimRevision &+= 1
        let rev = qualityAnimRevision
        qualityExpanded = expanded

        if expanded {
            qualityFailure = nil
            qualityTask?.cancel()
            let player = store.player
            let identity = trackIdentity
            qualityTask = Task { @MainActor [weak self] in
                do {
                    let result = try await player.playbackQualityAvailability()
                    try Task.checkCancellation()
                    guard let self, self.trackIdentity == identity else { return }
                    self.qualityAvailability = result
                    if result.count < PlaybackQuality.allCases.count {
                        self.qualityFailure = "部分音质暂时无法确认，请稍后重新打开。"
                    }
                    self.syncQualitySegments()
                } catch is CancellationError {
                } catch {
                    guard let self, self.trackIdentity == identity else { return }
                    self.qualityFailure = "暂时无法获取音质，请稍后重新打开。"
                    self.syncQualitySegments()
                }
            }
        }

        if !expanded {
            previewQuality = nil
        }

        let canAnimate = animated && !AppKitAccessibility.reduceMotion && qualityButton.frame.width > 1 && barContainer.window != nil
        if !canAnimate {
            qualityGlassMounted = expanded
            qualityAnimator.snap(to: expanded ? 1 : 0) { [weak self] p in
                self?.applyQualityExpansion(p)
            }
            syncAll()
            return
        }

        if expanded {
            qualityGlassMounted = true
            syncAll()
            qualityAnimator.animate(in: barContainer, to: 1, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyQualityExpansion(p)
            }, onComplete: { [weak self] in
                guard let self, self.qualityAnimRevision == rev else { return }
                self.syncAll()
            })
        } else {
            qualityDismissAnchor.isEnabled = false
            qualityAnimator.animate(in: barContainer, to: 0, duration: 0.22, onUpdate: { [weak self] p in
                self?.applyQualityExpansion(p)
            }, onComplete: { [weak self] in
                guard let self, self.qualityAnimRevision == rev, !self.qualityExpanded else { return }
                self.qualityGlassMounted = false
                self.syncAll()
            })
        }
    }

    private func layoutQualitySegmented() {
        let fit = qualitySegmented.fittingSize
        let minW: CGFloat = CGFloat(PlaybackQuality.allCases.count) * 72
        let segW = min(240, max(minW, ceil(fit.width)))
        let segH = min(36, max(28, ceil(fit.height)))
        let frame = CGRect(x: round((244 - segW) * 0.5), y: round((36 - segH) * 0.5), width: segW, height: segH)
        if qualitySegmented.frame != frame {
            qualitySegmented.frame = frame
        }
        if !qualitySegmented.isTrackObserved {
            qualitySegmented.attachAndSuppressTrack()
        }
    }

    private func syncQualitySegments() {
        let qualities = PlaybackQuality.allCases
        let active = previewQuality ?? pendingQuality ?? store.player.playbackQuality
        let selectedIndex = qualities.firstIndex(of: active) ?? 0
        // Reassigning unchanged values interrupts AppKit's native sliding Liquid Glass pill animation.
        if qualitySegmented.selectedSegment != selectedIndex {
            qualitySegmented.selectedSegment = selectedIndex
        }
        for (idx, q) in qualities.enumerated() {
            let enabled = qualityAvailability[q] == true
            if qualitySegmented.isEnabled(forSegment: idx) != enabled {
                qualitySegmented.setEnabled(enabled, forSegment: idx)
            }
            let tip: String
            switch qualityAvailability[q] {
            case true: tip = q.appKitTitle
            case false: tip = "这首歌暂不支持\(q.appKitShortTitle)或当前账号无播放权限"
            case nil: tip = qualityFailure ?? "正在确认\(q.appKitShortTitle)是否可用"
            }
            if qualitySegmented.toolTip(forSegment: idx) != tip {
                qualitySegmented.setToolTip(tip, forSegment: idx)
            }
            if qualitySegmented.width(forSegment: idx) != 72 {
                qualitySegmented.setWidth(72, forSegment: idx)
            }
        }
    }

    private func previewQualityStep(direction: Int) {
        let qualities = PlaybackQuality.allCases
        let current = previewQuality ?? pendingQuality ?? store.player.playbackQuality
        let selected = qualities.firstIndex(of: current) ?? 0
        let enabled = qualities.map { qualityAvailability[$0] == true }
        if let index = nextEnabledQualityIndex(from: selected, direction: direction, enabled: enabled) {
            previewQuality = qualities[index]
            syncQualitySegments()
        }
    }

    private func commitPreviewQuality() {
        guard let target = previewQuality else { return }
        previewQuality = nil
        commitQualitySelection(target)
    }

    @objc private func qualitySegmentChanged(_ sender: NSSegmentedControl) {
        previewQuality = nil
        let qualities = PlaybackQuality.allCases
        let idx = sender.selectedSegment
        guard qualities.indices.contains(idx), qualityAvailability[qualities[idx]] == true else {
            syncQualitySegments()
            return
        }
        // NSSegmentedControl fires action on mouseUp, committing right when the user releases.
        commitQualitySelection(qualities[idx])
    }

    private func commitQualitySelection(_ quality: PlaybackQuality) {
        let player = store.player
        guard qualityAvailability[quality] == true else {
            syncQualitySegments()
            return
        }
        if quality == pendingQuality { return }
        if pendingQuality == nil, quality == player.playbackQuality, quality == player.preferredQuality {
            syncQualitySegments()
            return
        }
        qualitySelectionTask?.cancel()
        let revision = UUID()
        qualitySelectionRevision = revision
        pendingQuality = quality
        qualityFailure = nil
        syncQualitySegments()
        let trackID = player.currentTrack?.id
        qualitySelectionTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.qualitySelectionRevision == revision {
                    self.pendingQuality = nil
                    self.qualitySelectionTask = nil
                    self.syncAll()
                }
            }
            do {
                try Task.checkCancellation()
                guard let self, self.store.player.currentTrack?.id == trackID else { return }
                try await self.store.player.selectPlaybackQuality(quality)
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled, self.qualitySelectionRevision == revision,
                      self.store.player.currentTrack?.id == trackID else { return }
                let unavailable = (error as? MusicAPIError)?.code == "NO_PLAYBACK"
                if unavailable {
                    self.qualityAvailability[quality] = false
                    self.store.player.invalidatePlaybackQualityAvailability()
                }
                self.qualityFailure = unavailable
                    ? "当前音乐源暂未提供这首歌的\(quality.appKitShortTitle)。"
                    : "暂时无法切换音质。\(error.localizedDescription)"
            }
        }
    }

    private func presentShare() {
        guard let track = store.player.currentTrack,
              let payload = TrackSharePayload(track: track, sources: store.sources)
        else { return }
        TrackShareService.presentPicker(for: payload, from: shareButton) { [weak self] message in
            self?.store.notice = message
        }
    }

    private func toggleQueuePopover() {
        if let existing = activePopover, existing.isShown {
            existing.close(); activePopover = nil; return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        let vc = AppKitQueuePopoverViewController(store: store) { [weak popover] in popover?.close() }
        popover.contentViewController = vc
        popover.contentSize = NSSize(width: 340, height: 420)
        popover.show(relativeTo: queueButton.bounds, of: queueButton, preferredEdge: .maxY)
        activePopover = popover
    }

    @objc private func progressChanged(_ sender: NSSlider) {
        let event = NSApp.currentEvent
        if event?.type == .leftMouseDown {
            isSeeking = true
            seekTrackID = store.player.currentTrack?.id
        }
        elapsedLabel.stringValue = durationText(sender.doubleValue)
        if event?.type == .leftMouseUp {
            let target = sender.doubleValue
            let expected = seekTrackID
            isSeeking = false; seekTrackID = nil
            if expected == nil || expected == store.player.currentTrack?.id {
                store.player.seek(to: target)
            }
        }
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        store.player.volume = sender.doubleValue
        volumePercentLabel.stringValue = "\(Int(sender.doubleValue * 100))%"
    }

    override func mouseEntered(with event: NSEvent) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(AppKitAccessibility.reduceMotion ? 0 : 0.15)
        coverHoverLayer.opacity = 1
        coverHoverIcon.opacity = 1
        CATransaction.commit()
    }

    override func mouseExited(with event: NSEvent) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(AppKitAccessibility.reduceMotion ? 0 : 0.15)
        coverHoverLayer.opacity = 0
        coverHoverIcon.opacity = 0
        CATransaction.commit()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        guard w > 1, h > 1 else { return }

        // Floating centered Liquid Glass playback bar (maxWidth 800, 18pt horiz / 8pt vert padding, 20pt bottom margin)
        let hasError = !errorLabel.isHidden
        let hasNotice = !noticeLabel.isHidden
        let extraLinesH: CGFloat = (hasError ? 24 : 0) + (hasNotice ? 22 : 0)
        let stageH: CGFloat = 80
        let barW = max(560, min(800, w - 56))
        let barH: CGFloat = 8 + stageH + extraLinesH + 8
        let barY = h - 20 - barH
        let topH = max(120, barY - 18)

        let commentsVisible = !commentsPanel.isHidden
        let commentW: CGFloat = commentsVisible ? min(400, (w - 56) * 0.38) : 0
        let lyricW = commentsVisible ? max(200, w - commentW - 1) : w
        let newLyricsFrame = CGRect(x: 0, y: 0, width: lyricW, height: topH)
        let hostSize = CGSize(width: w, height: h)
        let stableSize = lastLyricsHostSize == hostSize
        let commentsToggled = commentsVisible != lastCommentsVisible
        let oldLyricsMidX: CGFloat = {
            if let layer = lyricsContainer.layer, layer.animation(forKey: "lyrics-comment-slide") != nil {
                return lyricsContainer.frame.midX + (layer.presentation()?.transform.m41 ?? 0)
            }
            return lyricsContainer.frame.midX
        }()
        lastLyricsHostSize = hostSize
        lastCommentsVisible = commentsVisible

        if lyricsContainer.frame != newLyricsFrame {
            lyricsContainer.layer?.removeAnimation(forKey: "lyrics-comment-slide")
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            lyricsContainer.frame = newLyricsFrame
            CATransaction.commit()
            if commentsToggled, stableSize, presentation.isPresented, !AppKitAccessibility.reduceMotion,
               rootView.window != nil, abs(oldLyricsMidX - newLyricsFrame.midX) > 0.5
            {
                let slide = CABasicAnimation(keyPath: "transform.translation.x")
                slide.fromValue = oldLyricsMidX - newLyricsFrame.midX
                slide.toValue = 0
                slide.duration = 0.32
                slide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                lyricsContainer.layer?.add(slide, forKey: "lyrics-comment-slide")
            }
        }
        lyricScrollView.frame = CGRect(x: 0, y: 44, width: lyricW, height: max(0, topH - 44))
        plainScrollView.frame = lyricScrollView.frame
        lyricStatusView.frame = lyricsContainer.bounds
        lyricSpinner.frame = CGRect(x: lyricW * 0.5 - 16, y: topH * 0.5 - 16, width: 32, height: 32)
        lyricFollowGlass.frame = CGRect(x: (lyricW - 116) * 0.5, y: topH - 46, width: 116, height: 34)
        lyricFollowButton.frame = CGRect(x: 0, y: 0, width: 116, height: 34)

        if commentsVisible {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            commentsDivider.frame = CGRect(x: lyricW, y: 12, width: 1, height: max(0, topH - 24))
            CATransaction.commit()
            commentsPanel.frame = CGRect(x: lyricW + 1, y: 0, width: commentW, height: topH)
            if commentsToggled, stableSize, presentation.isPresented, !AppKitAccessibility.reduceMotion {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.24
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                commentsPanel.layer?.add(fade, forKey: "comments-panel-fade")
                commentsDivider.add(fade, forKey: "comments-divider-fade")
            }
        }

        // Bottom floating glass card
        barGlass.frame = CGRect(x: round((w - barW) * 0.5), y: barY, width: barW, height: barH)
        barContainer.frame = CGRect(x: 0, y: 0, width: barW, height: barH)

        let padX: CGFloat = 18
        let stageTop: CGFloat = 8
        let stageMidY = stageTop + stageH * 0.5

        // Left: 38x38 cover + 11pt gap + 142pt title/artist stack
        coverButton.frame = CGRect(x: padX, y: round(stageMidY - 19), width: 38, height: 38)
        coverView.frame = coverButton.bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverHoverLayer.frame = coverButton.bounds
        coverHoverIcon.frame = coverButton.bounds
        CATransaction.commit()
        if let oldArea = coverTrackingArea { coverButton.removeTrackingArea(oldArea) }
        let area = NSTrackingArea(
            rect: coverButton.bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self, userInfo: nil)
        coverButton.addTrackingArea(area)
        coverTrackingArea = area

        let infoX = padX + 38 + 11
        let titleH: CGFloat = 15
        let artistH: CGFloat = 13
        let infoTop = round(stageMidY - (titleH + 4 + artistH) * 0.5)
        titleLabel.frame = CGRect(x: infoX, y: infoTop, width: 142, height: titleH)
        artistLabel.frame = CGRect(x: infoX, y: infoTop + titleH + 4, width: 142, height: artistH)

        // Center: 280pt column dead-center inside barContainer (transport row 50pt + 4pt + compact progress 26pt)
        let centerW: CGFloat = 280
        let centerLeft = round((barW - centerW) * 0.5)
        centerControlsContainer.frame = CGRect(x: centerLeft, y: stageTop, width: centerW, height: 50)
        let cx = centerW * 0.5
        toggleButton.frame = CGRect(x: round(cx - 25), y: 0, width: 50, height: 50)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        toggleBgLayer.frame = toggleButton.bounds
        CATransaction.commit()
        toggleSurface.frame = CGRect(x: 11, y: 11, width: 28, height: 28)
        toggleErrorIcon.frame = CGRect(x: 13, y: 13, width: 24, height: 24)

        prevButton.frame = CGRect(x: toggleButton.frame.minX - 16 - 42, y: 2, width: 42, height: 46)
        nextButton.frame = CGRect(x: toggleButton.frame.maxX + 16, y: 2, width: 42, height: 46)
        modeButton.frame = CGRect(x: prevButton.frame.minX - 18 - 26, y: 9, width: 26, height: 32)
        favButton.frame = CGRect(x: nextButton.frame.maxX + 18, y: 9, width: 26, height: 32)
        favSurface.frame = CGRect(x: (26 - 20) * 0.5, y: (32 - 18) * 0.5, width: 20, height: 18)

        let progTop = stageTop + 54
        elapsedLabel.frame = CGRect(x: centerLeft, y: progTop, width: 60, height: 11)
        durationLabel.frame = CGRect(x: centerLeft + centerW - 60, y: progTop, width: 60, height: 11)
        progressSlider.frame = CGRect(x: centerLeft, y: progTop + 11, width: centerW, height: 15)

        // Right cluster (right-to-left: Queue, Share, Volume, Comments, Quality; 8pt spacing)
        let toolY = round(stageMidY - 16)
        var rx = barW - padX
        if !queueButton.isHidden {
            rx -= 32
            queueButton.frame = CGRect(x: rx, y: toolY, width: 32, height: 32)
            rx -= 8
        }
        rx -= 32
        shareButton.frame = CGRect(x: rx, y: toolY, width: 32, height: 32)
        rx -= 8

        rx -= 32
        let volBtnFrame = CGRect(x: rx, y: toolY, width: 32, height: 32)
        if volumeButton.frame != volBtnFrame { volumeButton.frame = volBtnFrame }
        volumeScrollAnchor.frame = volBtnFrame
        applyVolumeExpansion(volumeAnimator.progress)
        rx -= 8

        rx -= 32
        let commGroupFrame = CGRect(x: rx, y: toolY, width: 32, height: 32)
        if commentsButtonGroup.frame != commGroupFrame { commentsButtonGroup.frame = commGroupFrame }
        if commentsButton.frame != CGRect(x: 0, y: 0, width: 32, height: 32) {
            commentsButton.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
        }
        if !commentsBadge.isHidden {
            let badgeTextW = max(14, ceil((commentsBadge.stringValue as NSString).size(withAttributes: [.font: commentsBadge.font!]).width) + 6)
            let badgeRect = CGRect(x: 4, y: 21, width: badgeTextW, height: 11)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            commentsBadgeBg.frame = badgeRect
            CATransaction.commit()
            commentsBadge.frame = badgeRect
        }
        rx -= 8

        rx -= 32
        let qualBtnFrame = CGRect(x: rx, y: toolY, width: 32, height: 32)
        if qualityButton.frame != qualBtnFrame { qualityButton.frame = qualBtnFrame }
        qualityDismissAnchor.frame = qualBtnFrame
        applyQualityExpansion(qualityAnimator.progress)

        // Optional error / notice lines below the 80pt stage
        var capY = stageTop + stageH + 6
        if hasError {
            errorLabel.frame = CGRect(x: padX, y: capY, width: barW - padX * 2, height: 16)
            capY += 22
        }
        if hasNotice {
            noticeLabel.frame = CGRect(x: padX, y: capY, width: barW - padX * 2, height: 16)
        }
    }
}

// MARK: - Pure AppKit Queue Popover

@MainActor
final class AppKitQueuePopoverViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let store: AppStore
    private let onDismiss: () -> Void
    private let rootView = FlippedView()
    private let titleLabel = NSTextField(labelWithString: "播放队列")
    private let clearButton = NSButton(title: "清空", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private var observation: ObservationSubscription?

    init(store: AppStore, onDismiss: @escaping () -> Void) {
        self.store = store
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootView
        rootView.frame = CGRect(x: 0, y: 0, width: 340, height: 420)
        titleLabel.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        rootView.addSubview(titleLabel)

        clearButton.bezelStyle = .inline
        clearButton.target = self
        clearButton.action = #selector(clearQueue)
        rootView.addSubview(clearButton)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("track"))
        col.width = 320
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 46
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(playClickedRow)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.documentView = tableView
        rootView.addSubview(scrollView)

        observation = ObservationSubscription { [weak self] in
            self?.tableView.reloadData()
            self?.clearButton.isEnabled = !(self?.store.player.queue.isEmpty ?? true)
        }
    }

    @objc private func clearQueue() { store.player.setQueue([]) }

    @objc private func playClickedRow() {
        let row = tableView.clickedRow
        guard store.player.queue.indices.contains(row) else { return }
        let track = store.player.queue[row]
        Task { await store.player.play(track, inQueue: store.player.queue) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { store.player.queue.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard store.player.queue.indices.contains(row) else { return nil }
        let track = store.player.queue[row]
        let isCurrent = store.player.currentTrack?.id == track.id
        let cell = NSTableCellView(frame: CGRect(x: 0, y: 0, width: 320, height: 46))
        let title = NSTextField(labelWithString: track.title)
        title.font = NSFont.systemFont(ofSize: 13, weight: isCurrent ? .semibold : .regular)
        title.textColor = isCurrent ? .controlAccentColor : .labelColor
        title.lineBreakMode = .byTruncatingTail
        title.frame = CGRect(x: 12, y: 22, width: 290, height: 18)
        cell.addSubview(title)

        let artist = NSTextField(labelWithString: track.artists.joined(separator: " / "))
        artist.font = NSFont.systemFont(ofSize: 11)
        artist.textColor = .secondaryLabelColor
        artist.lineBreakMode = .byTruncatingTail
        artist.frame = CGRect(x: 12, y: 6, width: 290, height: 15)
        cell.addSubview(artist)
        return cell
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        titleLabel.frame = CGRect(x: 14, y: 12, width: w - 90, height: 20)
        clearButton.frame = CGRect(x: w - 64, y: 10, width: 50, height: 22)
        scrollView.frame = CGRect(x: 0, y: 40, width: w, height: max(0, h - 40))
    }
}

private extension PlaybackMode {
    var appKitSymbol: String {
        switch self {
        case .sequential: "list.number"
        case .shuffle: "shuffle"
        case .repeatOne: "repeat.1"
        }
    }

    var appKitTitle: String {
        switch self {
        case .sequential: "顺序播放"
        case .shuffle: "随机播放"
        case .repeatOne: "单曲循环"
        }
    }
}

private extension PlaybackQuality {
    var appKitSymbol: String {
        switch self {
        case .standard: "waveform"
        case .high: "waveform.badge.plus"
        case .lossless: "waveform.path"
        }
    }

    var appKitShortTitle: String {
        switch self {
        case .standard: "标准"
        case .high: "高品质"
        case .lossless: "无损"
        }
    }

    var appKitTitle: String {
        switch self {
        case .standard: "标准 · 128 kbps"
        case .high: "高品质 · 320 kbps"
        case .lossless: "无损 · FLAC"
        }
    }
}


/// Direct-hit container view for custom layer-backed buttons inside `NSGlassEffectView`,
/// handling clicks locally without relying on responder bubbling across glass boundaries.
private final class DetailBarTapView: NSView {
    var onTap: (() -> Void)?
    private let dimsOnPress: Bool
    private var trackingPress = false

    init(dimsOnPress: Bool = false) {
        self.dimsOnPress = dimsOnPress
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        return frame.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        trackingPress = true
        if dimsOnPress { layer?.opacity = 0.72 }
    }

    override func mouseDragged(with event: NSEvent) {
        guard trackingPress, dimsOnPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        layer?.opacity = inside ? 0.72 : 1.0
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            trackingPress = false
            if dimsOnPress { layer?.opacity = 1.0 }
        }
        guard trackingPress else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if inside { onTap?() }
    }
}

/// Consumes stray clicks on empty bar space inside the floating glass control card.
private final class DetailBarContainerView: FlippedView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
}

/// Observes clicks outside and horizontal trackpad swipes across the expanded quality control.
private final class PlaybackQualityScrollAnchor: NSView {
    var expandedLeadingWidth: CGFloat = 0
    var onDismiss: (() -> Void)?
    var onStep: ((Int) -> Void)?
    var onCommit: (() -> Void)?
    var isEnabled = false { didSet { updateMonitor() } }
    private var monitor: Any?
    private var gesture = QualitySwipeAccumulator()
    private var hasActiveSwipe = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    private func updateMonitor() {
        guard isEnabled, window != nil else {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            gesture = QualitySwipeAccumulator()
            hasActiveSwipe = false
            return
        }
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            let handled = MainActor.assumeIsolated {
                guard let self, self.isEnabled, !self.isHiddenOrHasHiddenAncestor,
                      let window = self.window, event.window === window else { return false }
                if event.type == .keyDown {
                    guard event.keyCode == 53 else { return false }
                    self.hasActiveSwipe = false
                    self.onDismiss?()
                    return true
                }
                let point = self.convert(event.locationInWindow, from: nil)
                let area = self.bounds.insetBy(dx: 0, dy: -2).union(
                    CGRect(x: -self.expandedLeadingWidth, y: -2,
                           width: self.expandedLeadingWidth, height: self.bounds.height + 4))
                guard event.type == .scrollWheel else {
                    if !area.contains(point) {
                        self.hasActiveSwipe = false
                        self.onDismiss?()
                    }
                    return false
                }
                if self.hasActiveSwipe, (event.phase.contains(.ended) || event.phase.contains(.cancelled)) {
                    self.hasActiveSwipe = false
                    self.gesture = QualitySwipeAccumulator()
                    self.onCommit?()
                    return true
                }
                guard area.contains(point) else { return false }
                let step = self.gesture.step(
                    x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                    inverted: event.isDirectionInvertedFromDevice, precise: event.hasPreciseScrollingDeltas,
                    phase: event.phase, momentum: event.momentumPhase, timestamp: event.timestamp)
                if step != 0 {
                    if event.phase.isEmpty {
                        self.onStep?(step)
                        self.onCommit?()
                    } else {
                        self.hasActiveSwipe = true
                        self.onStep?(step)
                    }
                }
                return abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            }
            return handled ? nil : event
        }
    }
}

/// Accumulates horizontal finger travel continuously without momentum overshoot.
private struct QualitySwipeAccumulator {
    private var accumulated: CGFloat = 0
    private var lastTimestamp: TimeInterval = 0

    mutating func step(
        x: CGFloat, y: CGFloat, inverted: Bool, precise: Bool,
        phase: NSEvent.Phase, momentum: NSEvent.Phase, timestamp: TimeInterval
    ) -> Int {
        guard momentum.isEmpty else { return 0 }
        if phase.contains(.began) || phase.contains(.mayBegin)
            || (phase.isEmpty && timestamp - lastTimestamp > 0.18)
        {
            accumulated = 0
        }
        lastTimestamp = timestamp
        if phase.contains(.ended) || phase.contains(.cancelled) {
            accumulated = 0
            return 0
        }
        guard x.isFinite, y.isFinite, abs(x) > abs(y) else { return 0 }
        let horizontal = -x * (inverted ? -1 : 1)
        if !precise { return horizontal > 0 ? 1 : -1 }
        if accumulated * horizontal < 0 { accumulated = 0 }
        accumulated += horizontal
        let distance: CGFloat = 18
        guard abs(accumulated) >= distance else { return 0 }
        let direction = accumulated > 0 ? 1 : -1
        let steps = Int(min(32, abs(accumulated) / distance))
        accumulated.formTruncatingRemainder(dividingBy: distance)
        return steps * direction
    }
}

private func nextEnabledQualityIndex(from selected: Int, direction: Int, enabled: [Bool]) -> Int? {
    guard enabled.indices.contains(selected), direction != 0 else { return nil }
    var index = selected
    let step = direction > 0 ? 1 : -1
    var remaining = direction.magnitude
    while remaining > 0 {
        var next = index + step
        while enabled.indices.contains(next), !enabled[next] { next += step }
        guard enabled.indices.contains(next) else { break }
        index = next
        remaining -= 1
    }
    return index == selected ? nil : index
}
