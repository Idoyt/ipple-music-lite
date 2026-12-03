import AppKit
import MusicCore
import QuartzCore

/// Pure AppKit Main Window Controller replacing SwiftUI `WindowGroup` + `RootView` + `MainWorkspaceView`.
@MainActor
final class AppKitMainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private static let toolbarID = NSToolbar.Identifier("IppleMusicMainToolbar")
    private static let favoritesBackItemID = NSToolbarItem.Identifier("favorites.back")
    private static let favoritesTabsItemID = NSToolbarItem.Identifier("favorites.tabs")
    private static let discoveryBackItemID = NSToolbarItem.Identifier("discovery.back")
    private static let searchItemID = NSToolbarItem.Identifier("main.search")

    let store: AppStore
    private let topZoomCoordinator = WindowTopZoom.Coordinator()

    // Root views
    private let rootView = NSView()
    private let workspaceContainer = NSView()
    private let workspaceBg = WorkspaceBackgroundView()
    private let tabContainer = NSView()
    private let floatingBar: AppKitFloatingNavigationBar
    private let backdropView = NativePlaybackBackdrop()
    private let detailCloseGlass = NativeGlassContainer(
        shape: .circle, interactive: true, tintColor: NSColor.black.withAlphaComponent(0.12))
    private let detailCloseButton = AppKitLayerButton()
    private let toastBanner = AppKitToastBannerView()

    // Tabs & pure AppKit controllers
    private let discoveryController: AppKitDiscoveryWorkspaceController
    private var favoritesController: AppKitFavoritesViewController?
    private var profileController: AppKitSettingsViewController?
    private var loginController: AppKitLoginViewController?
    private var detailController: AppKitPlaybackDetailViewController?

    // Toolbar controls (pure AppKit)
    private let favoritesBackButton = NSButton()
    private let favoritesSegmentedControl: NSSegmentedControl
    private let discoveryBackButton = NSButton()
    private let searchButton = NSButton()
    private var activePopover: NSPopover?
    private var currentToolbarItemIDs: [NSToolbarItem.Identifier] = []

    // State
    private var currentTab: MainTab = .recommendations
    private var fallbackFavoritesSection: FavoritesSection = .songs
    private var lastUserID: String?
    private var compactArtworkFrame: CGRect = .zero
    private let artworkCache = PlaybackArtworkCache()
    private var playbackArtwork: PlaybackArtworkSnapshot?
    private var playbackLyrics: (request: LyricsRequest, content: PlaybackLyricsContent)?
    private var lyricsRetry = 0
    private let detailPresentation = PlaybackDetailPresentation()
    private var backdropExpanded = false
    private var playbackDetailMounted = false
    private var showingAlert = false

    private var lastArtworkTaskKey = ""
    private var lastPreloadTaskKey = ""
    private var lastLyricsRequest: LyricsRequest?
    private var lastNotice: String?

    private var rootObservation: ObservationSubscription?
    private var syncTask: Task<Void, Never>?
    private var warmupTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var lyricsTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?

    private struct LyricsRequest: Equatable {
        let identity: String
        let cacheVersion: Int
        let retry: Int
        let active: Bool
    }

    init(store: AppStore) {
        self.store = store
        self.floatingBar = AppKitFloatingNavigationBar(store: store)
        self.favoritesSegmentedControl = NSSegmentedControl(
            labels: FavoritesSection.allCases.map(\.rawValue),
            trackingMode: .selectOne, target: nil, action: nil)
        self.discoveryController = AppKitDiscoveryWorkspaceController(store: store, onManageSources: {})

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1260, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Ipple Music"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 980, height: 680)
        window.center()
        window.setFrameAutosaveName("IppleMusicMainWindow")

        super.init(window: window)
        window.delegate = self

        // Rebind onManageSources cleanly now that self is initialized
        setupDiscoveryCallbacks()
        setupToolbar(for: window)
        setupViewHierarchy(in: window)
        topZoomCoordinator.attach(window)

        rootObservation = ObservationSubscription { [weak self] in
            self?.syncAll()
        }
        startPeriodicSync()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        syncTask?.cancel()
        warmupTask?.cancel()
        artworkTask?.cancel()
        preloadTask?.cancel()
        lyricsTask?.cancel()
        noticeTask?.cancel()
    }

    private func setupDiscoveryCallbacks() {
        discoveryController.onManageSources = { [weak self] in
            self?.store.selection = nil
            self?.selectTab(.profile)
        }
        discoveryController.onPageChanged = { [weak self] _ in
            self?.updateToolbarState()
        }
    }

    private func setupToolbar(for window: NSWindow) {
        let toolbar = NSToolbar(identifier: Self.toolbarID)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.centeredItemIdentifiers = [Self.favoritesTabsItemID]
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        currentToolbarItemIDs = [.flexibleSpace, Self.searchItemID]

        // Back button for Favorites playlist detail
        favoritesBackButton.title = "歌单"
        favoritesBackButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "返回收藏的歌单")
        favoritesBackButton.imagePosition = .imageLeading
        favoritesBackButton.bezelStyle = .texturedRounded
        favoritesBackButton.toolTip = "返回收藏的歌单"
        favoritesBackButton.target = self
        favoritesBackButton.action = #selector(favoritesBackTapped)

        // Favorites segmented control inside Liquid Glass pill
        favoritesSegmentedControl.target = self
        favoritesSegmentedControl.action = #selector(favoritesSectionChanged(_:))
        favoritesSegmentedControl.segmentStyle = .automatic
        #if canImport(AppKit, _version: 2775)
        if #available(macOS 27.0, *) {
            favoritesSegmentedControl.role = .tabs
        }
        #endif
        if #available(macOS 26.0, *) {
            favoritesSegmentedControl.controlSize = .extraLarge
        } else {
            favoritesSegmentedControl.controlSize = .large
        }
        favoritesSegmentedControl.selectedSegment = 0
        favoritesSegmentedControl.setAccessibilityLabel("收藏分类")
        favoritesSegmentedControl.setAccessibilityIdentifier("favorites.tabs")
        favoritesSegmentedControl.sizeToFit()

        // Trailing native Liquid Glass toolbar buttons (Discovery Back / Search)
        discoveryBackButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "返回发现")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        discoveryBackButton.bezelStyle = .toolbar
        discoveryBackButton.imagePosition = .imageOnly
        discoveryBackButton.toolTip = "返回发现"
        discoveryBackButton.setAccessibilityLabel("返回发现")
        discoveryBackButton.setAccessibilityIdentifier("discovery.playlist.back")
        discoveryBackButton.target = self
        discoveryBackButton.action = #selector(discoveryBackTapped)
        discoveryBackButton.sizeToFit()

        searchButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "搜索")?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        searchButton.bezelStyle = .toolbar
        searchButton.imagePosition = .imageOnly
        searchButton.toolTip = "搜索 (⌘F)"
        searchButton.setAccessibilityLabel("搜索")
        searchButton.setAccessibilityIdentifier("recommendations.search")
        searchButton.target = self
        searchButton.action = #selector(searchToolbarTapped)
        searchButton.sizeToFit()
    }

    private func setupViewHierarchy(in window: NSWindow) {
        rootView.wantsLayer = true
        window.contentView = rootView

        workspaceContainer.wantsLayer = true
        rootView.addSubview(workspaceContainer)
        workspaceContainer.addSubview(workspaceBg)
        workspaceContainer.addSubview(tabContainer)

        // Mount pure AppKit Discovery immediately
        tabContainer.addSubview(discoveryController.view)

        // Pure AppKit floating navigation bar
        floatingBar.onSelectTab = { [weak self] tab in
            self?.selectTab(tab)
        }
        floatingBar.onPreferredSizeChanged = { [weak self] in
            self?.layoutAll()
        }
        floatingBar.onOpenDetails = { [weak self] in
            self?.openPlaybackDetails()
        }
        floatingBar.onArtworkFrame = { [weak self] rect in
            self?.compactArtworkFrame = rect
            self?.syncBackdrop()
        }
        workspaceContainer.addSubview(floatingBar)

        // Native playback detail backdrop (existing pure AppKit NSView)
        backdropView.isHidden = true
        rootView.addSubview(backdropView)

        // Circular dark glass close button for playback details
        detailCloseGlass.appearance = NSAppearance(named: .darkAqua)
        detailCloseGlass.isHidden = true
        detailCloseButton.symbolName = "chevron.down"
        detailCloseButton.symbolPointSize = 17
        detailCloseButton.symbolWeight = .medium
        detailCloseButton.foregroundColorProvider = { .white }
        detailCloseButton.toolTip = "收起播放详情"
        detailCloseButton.setAccessibilityLabel("收起")
        detailCloseButton.setAccessibilityIdentifier("player-details.close")
        detailCloseButton.onTap = { [weak self] in self?.closePlaybackDetails() }
        detailCloseGlass.contentContainer.addSubview(detailCloseButton)
        rootView.addSubview(detailCloseGlass)

        // Top-center toast banner
        rootView.addSubview(toastBanner)

        layoutAll()
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.favoritesBackItemID, Self.favoritesTabsItemID, .flexibleSpace, Self.discoveryBackItemID, Self.searchItemID]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.searchItemID]
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.favoritesBackItemID:
            item.view = favoritesBackButton
            item.isBordered = true
        case Self.favoritesTabsItemID:
            item.view = favoritesSegmentedControl
            item.isBordered = false
        case Self.discoveryBackItemID:
            item.view = discoveryBackButton
            item.isBordered = true
        case Self.searchItemID:
            item.view = searchButton
            item.isBordered = true
        default:
            return nil
        }
        return item
    }

    // MARK: - NSWindowDelegate

    func windowDidResize(_ notification: Notification) {
        layoutAll()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        layoutAll()
    }

    // MARK: - Layout

    private var toolbarClearance: CGFloat {
        guard let window else { return 52 }
        return max(28, window.frame.height - window.contentLayoutRect.maxY)
    }

    private func layoutAll() {
        let bounds = rootView.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }

        loginController?.view.frame = bounds
        workspaceContainer.frame = bounds
        workspaceBg.frame = bounds
        tabContainer.frame = bounds

        let clearance = toolbarClearance
        discoveryController.setToolbarClearance(clearance)
        discoveryController.view.frame = tabContainer.bounds
        favoritesController?.setToolbarClearance(clearance)
        favoritesController?.view.frame = tabContainer.bounds
        profileController?.setToolbarClearance(clearance)
        profileController?.view.frame = tabContainer.bounds

        let barSize = floatingBar.preferredSize
        floatingBar.frame = CGRect(
            x: round((bounds.width - barSize.width) * 0.5),
            y: AppKitFloatingNavigationBar.bottomMargin,
            width: barSize.width,
            height: barSize.height)

        backdropView.frame = bounds
        detailController?.view.frame = bounds

        let closeSide = WindowControlMetrics.toolbarButtonSide
        detailCloseGlass.frame = CGRect(
            x: bounds.width - 10 - closeSide,
            y: bounds.height - 8 - closeSide,
            width: closeSide, height: closeSide)
        detailCloseButton.frame = CGRect(x: 0, y: 0, width: closeSide, height: closeSide)

        if !toastBanner.isHidden {
            let bannerSize = toastBanner.fittingBannerSize(maxWidth: bounds.width - 80)
            toastBanner.frame = CGRect(
                x: round((bounds.width - bannerSize.width) * 0.5),
                y: bounds.height - clearance - bannerSize.height - 10,
                width: bannerSize.width, height: bannerSize.height)
        }

        syncBackdrop()
    }

    // MARK: - State Synchronization

    private func syncAll() {
        let userID = store.user?.id
        if userID != lastUserID {
            handleUserChanged(from: lastUserID, to: userID)
            lastUserID = userID
        }

        // Deep-link store.selection
        if let sel = store.selection {
            switch sel {
            case .sources, .source:
                if currentTab != .profile { selectTab(.profile) }
            case .favorites:
                if currentTab != .favorites { selectTab(.favorites) }
            default:
                break
            }
        }

        // Track cleared -> dismiss playback details
        if store.player.currentTrack == nil, detailPresentation.isPresented || backdropExpanded || playbackDetailMounted {
            detailPresentation.isPresented = false
            backdropExpanded = false
            playbackDetailMounted = false
            destroyDetailHost()
        }

        // Notice toast
        let notice = store.notice
        if notice != lastNotice {
            lastNotice = notice
            toastBanner.setMessage(notice)
            noticeTask?.cancel()
            if let notice {
                noticeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self, !Task.isCancelled else { return }
                    if self.store.notice == notice { self.store.notice = nil }
                }
            }
            layoutAll()
        }

        // Error alert
        if let err = store.error, !showingAlert {
            presentErrorAlert(err)
        }

        // Login vs Workspace visibility
        let loggedIn = store.user != nil
        if loggedIn {
            teardownLoginHost()
            workspaceContainer.isHidden = detailPresentation.isPresented
        } else {
            workspaceContainer.isHidden = true
            ensureLoginHost()
        }

        // Artwork & lyrics loading triggers
        let playbackID = playbackPresentationIdentity(userID: userID, track: store.player.currentTrack, sources: store.sources)
        let cacheToken = store.mediaCache.token()
        let artKey = "\(playbackID)|\(cacheToken)"
        if artKey != lastArtworkTaskKey {
            lastArtworkTaskKey = artKey
            startArtworkLoad(identity: playbackID, cacheVersion: cacheToken)
        }

        let preloads: [(track: LibraryTrack, identity: String)] = userID.map { uid in
            store.player.artworkPreloadTracks.map {
                ($0, playbackPresentationIdentity(userID: uid, track: $0, sources: store.sources))
            }
        } ?? []
        let preloadKey = artKey + "|" + preloads.map(\.identity).joined(separator: ",")
        if preloadKey != lastPreloadTaskKey {
            lastPreloadTaskKey = preloadKey
            startArtworkPreload(currentIdentity: playbackID, preloads: preloads)
        }

        let lyrReq = LyricsRequest(
            identity: playbackID, cacheVersion: cacheToken, retry: lyricsRetry,
            active: playbackDetailMounted || detailPresentation.isPresented || backdropExpanded)
        if lyrReq != lastLyricsRequest {
            lastLyricsRequest = lyrReq
            if lyrReq.active { startLyricsLoad(request: lyrReq) }
        }

        // Update floating bar, backdrop, detail host, toolbar
        floatingBar.updatePlaybackPresentation(
            artwork: currentArtwork, detailsExpanded: detailPresentation.isPresented, isActive: !detailPresentation.isPresented)
        updateTabVisibility()
        updateToolbarState()
        syncBackdrop()
        syncDetailHost()
        layoutAll()
    }

    private func handleUserChanged(from old: String?, to new: String?) {
        currentTab = .recommendations
        floatingBar.setSelectedTab(.recommendations)
        discoveryController.resetToHome()
        detailPresentation.isPresented = false
        backdropExpanded = false
        playbackDetailMounted = false
        detailPresentation.standbyPosition = 0
        artworkCache.reset()
        DecodedCoverCache.shared.reset()
        playbackArtwork = nil
        playbackLyrics = nil
        destroyDetailHost()

        // Reset lazy tab controllers on account switch
        favoritesController?.view.removeFromSuperview(); favoritesController = nil
        profileController?.view.removeFromSuperview(); profileController = nil
        warmupTask?.cancel()

        if new != nil {
            warmupTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard let self, !Task.isCancelled, self.store.user != nil else { return }
                self.ensureFavoritesController()
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, self.store.user != nil else { return }
                self.ensureProfileController()
            }
        }
    }

    // MARK: - Tabs & Toolbar Actions

    func selectTab(_ tab: MainTab) {
        guard currentTab != tab else { return }
        currentTab = tab
        floatingBar.setSelectedTab(tab)
        activePopover?.close()
        if tab == .favorites { ensureFavoritesController() }
        if tab == .profile { ensureProfileController() }
        updateTabVisibility()
        updateToolbarState()
    }

    private func updateTabVisibility() {
        let workspaceActive = store.user != nil && !detailPresentation.isPresented
        discoveryController.view.isHidden = currentTab != .recommendations
        discoveryController.setWorkspaceActive(workspaceActive && currentTab == .recommendations)

        favoritesController?.view.isHidden = currentTab != .favorites
        favoritesController?.setActive(workspaceActive && currentTab == .favorites)
        profileController?.view.isHidden = currentTab != .profile
        profileController?.setActive(workspaceActive && currentTab == .profile)
    }

    private func applyToolbarItemIDs(_ desired: [NSToolbarItem.Identifier]) {
        guard desired != currentToolbarItemIDs, let toolbar = window?.toolbar else { return }
        currentToolbarItemIDs = desired
        while !toolbar.items.isEmpty {
            toolbar.removeItem(at: toolbar.items.count - 1)
        }
        for (idx, id) in desired.enumerated() {
            toolbar.insertItem(withItemIdentifier: id, at: idx)
        }
    }

    private func updateToolbarState() {
        let loggedIn = store.user != nil
        window?.toolbar?.isVisible = loggedIn && !backdropExpanded

        let showsFavTabs = loggedIn && !backdropExpanded && currentTab == .favorites
        favoritesSegmentedControl.isHidden = !showsFavTabs

        var showBack = false
        if let collections = store.qqCollections {
            if let idx = FavoritesSection.allCases.firstIndex(of: collections.section),
               favoritesSegmentedControl.selectedSegment != idx
            {
                favoritesSegmentedControl.selectedSegment = idx
            }
            showBack = showsFavTabs && collections.section == .playlists && collections.selectedPlaylist != nil
        }
        favoritesBackButton.isHidden = !showBack

        var trailingItem: NSToolbarItem.Identifier?
        if loggedIn && !backdropExpanded && currentTab == .recommendations {
            trailingItem = discoveryController.currentPage != nil ? Self.discoveryBackItemID : Self.searchItemID
        } else if showsFavTabs, let collections = store.qqCollections,
                  let active = activeFavoritesCollection(collections), active.kind == .playlists
        {
            trailingItem = Self.searchItemID
        }
        if trailingItem != Self.searchItemID {
            activePopover?.close()
            activePopover = nil
        }

        var desired: [NSToolbarItem.Identifier] = []
        if loggedIn && !backdropExpanded {
            if showBack { desired.append(Self.favoritesBackItemID) }
            if showsFavTabs {
                desired.append(.flexibleSpace)
                desired.append(Self.favoritesTabsItemID)
            }
            if let trailingItem {
                desired.append(.flexibleSpace)
                desired.append(trailingItem)
            } else if showsFavTabs {
                desired.append(.flexibleSpace)
            }
        }
        applyToolbarItemIDs(desired)
    }

    private func activeFavoritesCollection(_ collections: QQFavoritesCollections) -> QQCollectionState? {
        switch collections.section {
        case .songs: return collections.songs
        case .playlists: return collections.selectedPlaylist.flatMap { collections.details[$0.id] } ?? collections.playlists
        case .history: return nil
        }
    }

    @objc private func favoritesBackTapped() {
        store.qqCollections?.selectedPlaylist = nil
        updateToolbarState()
    }

    @objc private func favoritesSectionChanged(_ sender: NSSegmentedControl) {
        let sections = FavoritesSection.allCases
        guard sections.indices.contains(sender.selectedSegment) else { return }
        let section = sections[sender.selectedSegment]
        if let collections = store.qqCollections {
            collections.section = section
        } else {
            fallbackFavoritesSection = section
            favoritesController?.setFallbackSection(section)
        }
        updateToolbarState()
    }

    @objc private func discoveryBackTapped() {
        discoveryController.navigateBack()
    }

    @objc private func searchToolbarTapped() {
        toggleSearchPopover()
    }

    func triggerSearch() {
        guard store.user != nil, !backdropExpanded else { return }
        if currentTab == .recommendations, discoveryController.currentPage != nil {
            discoveryController.resetToHome()
            updateToolbarState()
        }
        toggleSearchPopover()
    }

    private func toggleSearchPopover() {
        if let existing = activePopover, existing.isShown {
            existing.close()
            activePopover = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !AppKitAccessibility.reduceMotion

        if currentTab == .recommendations {
            let vc = AppKitDiscoverySearchViewController(store: store)
            vc.onManageSources = { [weak self] in
                self?.activePopover?.close()
                self?.selectTab(.profile)
            }
            vc.onOpenAlbum = { [weak self] id in
                self?.discoveryController.presentAlbumSheet(id: id)
            }
            vc.onOpenArtist = { [weak self] id in
                self?.discoveryController.presentArtistSheet(id: id)
            }
            vc.onDismiss = { [weak self] in self?.activePopover?.close() }
            popover.contentViewController = vc
            popover.contentSize = NSSize(width: 440, height: 480)
        } else if currentTab == .favorites, let collections = store.qqCollections,
                  let activeCollection = activeFavoritesCollection(collections)
        {
            let vc = AppKitFavoritesSearchViewController(
                store: store, collection: activeCollection, sourceID: collections.source.id)
            vc.onOpenPlaylist = { [weak self] item in
                collections.openPlaylist(item)
                collections.section = .playlists
                self?.activePopover?.close()
            }
            vc.onDismiss = { [weak self] in self?.activePopover?.close() }
            popover.contentViewController = vc
            popover.contentSize = NSSize(width: 360, height: 420)
        } else {
            return
        }
        guard searchButton.window != nil else { return }
        popover.show(relativeTo: searchButton.bounds, of: searchButton, preferredEdge: .minY)
        activePopover = popover
    }

    // MARK: - Playback Details & Backdrop

    private var currentArtwork: PlaybackArtworkSnapshot? {
        let id = playbackPresentationIdentity(userID: store.user?.id, track: store.player.currentTrack, sources: store.sources)
        return playbackArtwork?.identity == id ? playbackArtwork : nil
    }

    private var currentLyrics: PlaybackLyricsContent {
        guard let playbackLyrics, let req = lastLyricsRequest, playbackLyrics.request == req else { return .loading }
        return playbackLyrics.content
    }

    private func openPlaybackDetails() {
        guard store.player.currentTrack != nil, !backdropExpanded else { return }
        playbackDetailMounted = true
        if case .failed = currentLyrics { lyricsRetry &+= 1 }
        backdropExpanded = true
        ensureDetailHost()
        syncAll()
    }

    private func closePlaybackDetails() {
        detailPresentation.standbyPosition = store.player.lyricPlaybackPosition()
        backdropExpanded = false
        detailPresentation.isPresented = false
        syncAll()
    }

    private func syncBackdrop() {
        let hasTrack = store.user != nil && store.player.currentTrack != nil
        backdropView.isHidden = !hasTrack
        guard hasTrack else { return }
        let viewport = CGRect(origin: .zero, size: rootView.bounds.size)
        backdropView.update(
            artwork: currentArtwork, viewport: viewport, cover: compactArtworkFrame,
            expanded: backdropExpanded, reduceMotion: AppKitAccessibility.reduceMotion
        ) { [weak self] expanded in
            guard let self, expanded, self.backdropExpanded, self.store.player.currentTrack != nil else { return }
            self.detailPresentation.isPresented = true
            self.syncAll()
        }
    }

    private func ensureDetailHost() {
        guard detailController == nil else { return }
        let dc = AppKitPlaybackDetailViewController(store: store, presentation: detailPresentation)
        dc.onRetryLyrics = { [weak self] in self?.lyricsRetry &+= 1; self?.syncAll() }
        dc.onClose = { [weak self] in self?.closePlaybackDetails() }
        dc.view.frame = rootView.bounds
        rootView.addSubview(dc.view, positioned: .below, relativeTo: detailCloseGlass)
        detailController = dc
    }

    private func syncDetailHost() {
        let shouldShow = store.user != nil && store.player.currentTrack != nil
            && (playbackDetailMounted || detailPresentation.isPresented || backdropExpanded)
        detailCloseGlass.isHidden = !detailPresentation.isPresented
        guard shouldShow else {
            detailController?.view.isHidden = true
            return
        }
        ensureDetailHost()
        guard let detailController else { return }
        let presented = detailPresentation.isPresented
        detailController.view.isHidden = !presented
        if presented || backdropExpanded {
            detailController.updateContent(artwork: currentArtwork, lyrics: currentLyrics)
            detailController.view.frame = rootView.bounds
        }
    }

    private func destroyDetailHost() {
        detailController?.tearDown()
        detailController?.view.removeFromSuperview()
        detailController = nil
        detailCloseGlass.isHidden = true
    }

    // MARK: - Pure AppKit Tab & Login Controllers

    private func ensureLoginHost() {
        guard loginController == nil else { return }
        let lc = AppKitLoginViewController(store: store)
        lc.view.frame = rootView.bounds
        rootView.addSubview(lc.view, positioned: .below, relativeTo: toastBanner)
        loginController = lc
    }

    private func teardownLoginHost() {
        loginController?.tearDown()
        loginController?.view.removeFromSuperview()
        loginController = nil
    }

    private func ensureFavoritesController() {
        guard favoritesController == nil else { return }
        let fc = AppKitFavoritesViewController(store: store) { [weak self] in
            self?.selectTab(.profile)
        }
        fc.setToolbarClearance(toolbarClearance)
        fc.view.frame = tabContainer.bounds
        fc.view.isHidden = currentTab != .favorites
        tabContainer.addSubview(fc.view)
        favoritesController = fc
        fc.setActive(store.user != nil && !detailPresentation.isPresented && currentTab == .favorites)
    }

    private func ensureProfileController() {
        guard profileController == nil else { return }
        let pc = AppKitSettingsViewController(store: store)
        pc.setToolbarClearance(toolbarClearance)
        pc.view.frame = tabContainer.bounds
        pc.view.isHidden = currentTab != .profile
        tabContainer.addSubview(pc.view)
        profileController = pc
        pc.setActive(store.user != nil && !detailPresentation.isPresented && currentTab == .profile)
    }

    // MARK: - Background Sync, Artwork & Lyrics Tasks

    private func startPeriodicSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.store.user != nil && !self.detailPresentation.isPresented {
                    await self.store.synchronize()
                }
            }
        }
    }

    private func startArtworkLoad(identity: String, cacheVersion: Int) {
        artworkTask?.cancel()
        guard let track = store.player.currentTrack, store.user != nil else {
            playbackArtwork = nil
            return
        }
        let direction = store.player.artworkDirection
        let bindings = playbackBindings(track: track, sources: store.sources)
        artworkTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let decoded = await Self.loadCover(identity: identity, bindings: bindings, store: self.store, cache: self.artworkCache)
            guard !Task.isCancelled,
                  identity == playbackPresentationIdentity(userID: self.store.user?.id, track: self.store.player.currentTrack, sources: self.store.sources),
                  cacheVersion == self.store.mediaCache.token()
            else { return }
            self.playbackArtwork = PlaybackArtworkSnapshot(
                identity: identity, title: track.title, direction: direction,
                image: decoded?.image, blurredImage: decoded?.blurredImage)
            self.syncAll()
        }
    }

    private func startArtworkPreload(currentIdentity: String, preloads: [(track: LibraryTrack, identity: String)]) {
        preloadTask?.cancel()
        let token = store.mediaCache.token()
        artworkCache.cancelRequests(except: Set(([currentIdentity] + preloads.map(\.identity)).map { $0 + "|cache:\(token)" }))
        guard !preloads.isEmpty else { return }
        let requests = preloads.map { ($0.identity, playbackBindings(track: $0.track, sources: store.sources)) }
        preloadTask = Task(priority: .utility) { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            for (identity, bindings) in requests {
                guard !Task.isCancelled else { return }
                _ = await Self.loadCover(identity: identity, bindings: bindings, store: self.store, cache: self.artworkCache)
            }
        }
    }

    private static func loadCover(
        identity: String, bindings: [LibraryBinding], store: AppStore, cache: PlaybackArtworkCache
    ) async -> DecodedPlaybackArtwork? {
        guard !Task.isCancelled else { return nil }
        return await cache.artwork(for: identity + "|cache:\(store.mediaCache.token())") {
            for binding in bindings {
                do {
                    let sourceTrack = try await store.api.sourceTrack(id: binding.sourceConnectionID, resourceID: binding.sourceTrackID)
                    try Task.checkCancellation()
                    guard let coverID = sourceTrack.coverID, !coverID.isEmpty else { continue }
                    if let artwork = await store.playbackCover(sourceID: binding.sourceConnectionID, coverID: coverID) {
                        return artwork
                    }
                } catch { if Task.isCancelled { return nil } }
            }
            return nil
        }
    }

    private func startLyricsLoad(request: LyricsRequest) {
        lyricsTask?.cancel()
        guard let track = store.player.currentTrack, store.user != nil else {
            playbackLyrics = nil
            return
        }
        let bindings = playbackBindings(track: track, sources: store.sources)
        lyricsTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var content = PlaybackLyricsContent.unavailable
            for binding in bindings {
                do {
                    let timeline = try await self.store.sourceLyricsTimeline(
                        sourceID: binding.sourceConnectionID, trackID: binding.sourceTrackID)
                    if !timeline.plainText.isEmpty || !timeline.sungCues.isEmpty {
                        content = .loaded(timeline)
                        break
                    }
                } catch let failure as MusicAPIError where failure.status == 404 {
                    continue
                } catch {
                    content = .failed
                }
                guard !Task.isCancelled, request == self.lastLyricsRequest else { return }
            }
            guard !Task.isCancelled, request == self.lastLyricsRequest else { return }
            self.detailPresentation.standbyPosition = self.store.player.lyricPlaybackPosition()
            self.playbackLyrics = (request, content)
            self.syncDetailHost()
        }
    }

    private func presentErrorAlert(_ message: String) {
        guard let window else { store.error = nil; return }
        showingAlert = true
        let alert = NSAlert()
        alert.messageText = "无法完成操作"
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.beginSheetModal(for: window) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.showingAlert = false
                self?.store.error = nil
            }
        }
    }
}

/// Pure AppKit Settings Window Controller (`⌘,`).
@MainActor
final class AppKitSettingsWindowController: NSWindowController {
    private let topZoomCoordinator = WindowTopZoom.Coordinator()

    init(store: AppStore) {
        let vc = AppKitSettingsViewController(store: store, bottomClearance: 16)
        vc.setToolbarClearance(16)
        let window = NSWindow(contentViewController: vc)
        window.title = "设置"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 600, height: 620))
        window.center()
        super.init(window: window)
        topZoomCoordinator.attach(window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
