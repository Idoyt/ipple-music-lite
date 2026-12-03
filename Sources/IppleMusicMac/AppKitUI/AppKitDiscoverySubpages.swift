import AppKit
import MusicCore
import QuartzCore

// MARK: - Chart List View ("排行榜" All Charts)

@MainActor
final class AppKitChartListView: FlippedView {
    private let store: AppStore
    private let source: SourceConnection
    var onSelectChart: ((DiscoveryItem) -> Void)?

    private let headerView = AppKitDiscoveryHeaderView()
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var cards: [AppKitChartCardView] = []
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private var observation: ObservationSubscription?
    private var refreshTask: Task<Void, Never>?
    private var failure: String?

    init(store: AppStore, source: SourceConnection, toolbarClearance: CGFloat) {
        self.store = store
        self.source = source
        super.init(frame: .zero)
        wantsLayer = true

        headerView.toolbarClearance = toolbarClearance
        addSubview(headerView)
        // Override header text for charts
        for sub in headerView.subviews {
            if let tf = sub as? NSTextField {
                if tf.stringValue == "发现" { tf.stringValue = "排行榜" }
                else if tf.stringValue.contains("好音乐") { tf.stringValue = "热度风向，此刻正在流行。" }
            }
        }

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.contentView.drawsBackground = false
        scrollView.documentView = docView
        addSubview(scrollView)

        emptyView.isHidden = true
        addSubview(emptyView)

        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { refreshTask?.cancel() }

    func setToolbarClearance(_ clearance: CGFloat) {
        headerView.toolbarClearance = clearance
        needsLayout = true
    }

    private func refresh() {
        refreshTask?.cancel()
        let src = source
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.store.refreshDiscovery(from: src, mode: .recommendations, force: false)
                self.failure = nil
            } catch {
                if !Task.isCancelled { self.failure = error.localizedDescription }
            }
            self.syncUI()
        }
    }

    private func syncUI() {
        let charts = store.discoveryPage(from: source, mode: .recommendations)?.charts ?? []
        if charts.isEmpty, let failure {
            spinner.stopAnimation(nil)
            scrollView.isHidden = true
            emptyView.isHidden = false
            emptyView.configure(symbol: "wifi.exclamationmark", title: "暂时无法读取音乐", detail: failure, buttonTitle: "重试") { [weak self] in
                self?.failure = nil
                self?.refresh()
            }
        } else if charts.isEmpty {
            emptyView.isHidden = true
            scrollView.isHidden = true
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            emptyView.isHidden = true
            scrollView.isHidden = false
            while cards.count < charts.count {
                let card = AppKitChartCardView()
                card.onSelect = { [weak self] item in self?.onSelectChart?(item) }
                docView.addSubview(card)
                cards.append(card)
            }
            for (idx, card) in cards.enumerated() {
                if idx < charts.count {
                    card.isHidden = false
                    card.configure(sourceID: source.id, chart: charts[idx], store: store, isActive: true)
                } else {
                    card.isHidden = true
                }
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let hH = headerView.preferredHeight
        headerView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: hH)
        let bodyRect = CGRect(x: 0, y: hH, width: bounds.width, height: max(0, bounds.height - hH))
        scrollView.frame = bodyRect
        emptyView.frame = bodyRect
        spinner.frame = CGRect(x: bodyRect.midX - 16, y: bodyRect.midY - 16, width: 32, height: 32)

        let visible = cards.filter { !$0.isHidden }
        let padX: CGFloat = 28
        let contentW = max(200, bodyRect.width - padX * 2)
        let minColW: CGFloat = 290
        let gap: CGFloat = 16
        let cols = max(1, Int(((contentW + gap) / (minColW + gap)).rounded(.down)))
        let itemW = (contentW - CGFloat(cols - 1) * gap) / CGFloat(cols)
        for (idx, card) in visible.enumerated() {
            let r = idx / cols
            let c = idx % cols
            card.frame = CGRect(
                x: padX + CGFloat(c) * (itemW + gap),
                y: 8 + CGFloat(r) * (AppKitChartCardView.height + gap),
                width: itemW, height: AppKitChartCardView.height)
        }
        let rows = (visible.count + cols - 1) / cols
        let totalH = 8 + CGFloat(rows) * AppKitChartCardView.height + CGFloat(max(0, rows - 1)) * gap + 108
        docView.frame = CGRect(x: 0, y: 0, width: bodyRect.width, height: max(bodyRect.height, totalH))
    }
}

// MARK: - Chart Tracks View

@MainActor
final class AppKitChartTracksView: FlippedView {
    private let store: AppStore
    private let source: SourceConnection
    private let chart: DiscoveryItem
    var onOpenSimilar: ((SourceTrack) -> Void)?

    private let pageView = AppKitPlaylistPageView()
    private let trackList = AppKitVirtualTrackListView()
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private let scrollState = QQCollectionScrollState()

    private var tracks: [SourceTrack] = []
    private var offset = 0
    private var hasMore = false
    private var loading = false
    private var preparing = false
    private var failure: String?
    private var query = ""
    private var playableOnly = false
    private var followRequest = UUID()
    private var observation: ObservationSubscription?
    private var loadTask: Task<Void, Never>?

    init(store: AppStore, source: SourceConnection, chart: DiscoveryItem, toolbarClearance: CGFloat) {
        self.store = store
        self.source = source
        self.chart = chart
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(pageView)
        pageView.setToolbarClearance(toolbarClearance)

        let bodyHost = FlippedView()
        bodyHost.addSubview(trackList)
        emptyView.isHidden = true
        bodyHost.addSubview(emptyView)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        bodyHost.addSubview(spinner)
        pageView.setContentView(bodyHost)

        pageView.actionBar.onPlay = { [weak self] in
            guard let self else { return }
            self.play(self.tracks)
        }
        pageView.actionBar.onQueryChanged = { [weak self] q in
            self?.query = q
            self?.syncUI()
        }
        pageView.actionBar.onPlayableOnlyChanged = { [weak self] flag in
            self?.playableOnly = flag
            self?.syncUI()
        }

        trackList.onFindSimilar = { [weak self] track in self?.onOpenSimilar?(track) }
        trackList.onNearEnd = { [weak self] in
            guard let self, self.hasMore, !self.loading, !self.isFiltering else { return }
            self.load(reset: false)
        }

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        load(reset: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { loadTask?.cancel() }

    private var isFiltering: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || playableOnly
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        pageView.setToolbarClearance(clearance)
    }

    private func load(reset: Bool) {
        guard !loading else { return }
        loading = true
        failure = nil
        syncUI()
        let src = source
        let cid = chart.id
        let nextOffset = reset ? 0 : offset
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.loading = false; self.syncUI() }
            do {
                let page = try await self.store.api.discoverSource(
                    id: src.id, mode: .chart, chartID: cid, offset: nextOffset, limit: 30)
                guard !Task.isCancelled else { return }
                if reset {
                    var seen = Set<String>()
                    self.tracks = page.tracks.filter { seen.insert($0.id).inserted }
                } else {
                    let known = Set(self.tracks.map(\.id))
                    self.tracks.append(contentsOf: page.tracks.filter { !known.contains($0.id) })
                }
                self.offset = page.offset + page.tracks.count
                self.hasMore = page.hasMore
            } catch {
                if !Task.isCancelled { self.failure = error.localizedDescription }
            }
        }
    }

    private func play(_ all: [SourceTrack], startingWith id: String? = nil) {
        let queue = all.filter(\.isPlayable)
        guard !preparing, !queue.isEmpty else { return }
        let idx = id.flatMap { target in queue.firstIndex { $0.id == target } } ?? 0
        preparing = true
        syncUI()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.preparing = false; self.syncUI() }
            await self.store.playSourceTracks(queue, from: src, startingAt: idx)
        }
    }

    private func syncUI() {
        let period = chart.period?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = chart.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = (period?.isEmpty == false ? period : nil) ?? (subtitle.isEmpty ? nil : subtitle)
        let desc = (period?.isEmpty == false && !subtitle.isEmpty && subtitle != period) ? subtitle : nil
        let count: Int64? = chart.trackCount ?? ((!hasMore && !tracks.isEmpty) ? Int64(tracks.count) : nil)
        let firstCover = tracks.first?.coverID.flatMap { $0.isEmpty ? nil : $0 }
            ?? tracks.first(where: { $0.coverID?.isEmpty == false })?.coverID
        let info = PlaylistPageInfo(
            title: chart.title, coverID: chart.coverID, backdropCoverID: firstCover,
            usesCoverAsBackdrop: false, trackCoverID: firstCover, owner: owner, description: desc, trackCount: count)
        pageView.configure(sourceID: source.id, info: info, store: store, isActive: true)
        pageView.actionBar.configure(
            searchPrompt: "搜索本榜单",
            canPlay: !preparing && tracks.contains(where: \.isPlayable),
            playableOnly: playableOnly,
            onRefresh: { [weak self] in self?.load(reset: true) })

        if tracks.isEmpty && loading {
            trackList.isHidden = true; emptyView.isHidden = true; spinner.startAnimation(nil)
        } else if tracks.isEmpty, let failure {
            trackList.isHidden = true; spinner.stopAnimation(nil); emptyView.isHidden = false
            emptyView.configure(symbol: "wifi.exclamationmark", title: "暂时无法读取音乐", detail: failure, buttonTitle: "重试") { [weak self] in
                self?.load(reset: true)
            }
        } else if tracks.isEmpty {
            trackList.isHidden = true; spinner.stopAnimation(nil); emptyView.isHidden = false
            emptyView.configure(symbol: "music.note.list", title: "本期榜单暂无歌曲", detail: "", buttonTitle: nil)
        } else {
            spinner.stopAnimation(nil)
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = tracks.filter { track in
                (!playableOnly || track.isPlayable)
                    && (term.isEmpty || ([track.title, track.album] + track.artists).contains { $0.localizedStandardContains(term) })
            }
            if visible.isEmpty {
                trackList.isHidden = true; emptyView.isHidden = false
                emptyView.configure(symbol: "magnifyingglass", title: "没有匹配的歌曲", detail: "", buttonTitle: nil)
            } else {
                emptyView.isHidden = true; trackList.isHidden = false
                let currentID = store.player.currentTrack?.bindings.first { $0.sourceConnectionID == source.id }?.sourceTrackID
                let currentRow = visible.firstIndex { $0.id == currentID }
                trackList.onPlay = { [weak self] idx in
                    guard let self, visible.indices.contains(idx) else { return }
                    self.play(self.tracks, startingWith: visible[idx].id)
                }
                trackList.update(.init(
                    tracks: visible, source: source, paginationOffset: isFiltering ? visible.count : offset,
                    store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                    loadingRow: store.player.isLoading ? currentRow : nil,
                    followingPlayback: false, followRequest: followRequest,
                    scrollState: scrollState, isActive: true, history: nil))
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pageView.frame = bounds
        let contentBounds = pageView.contentContainer.bounds
        trackList.frame = contentBounds
        emptyView.frame = contentBounds
        spinner.frame = CGRect(x: contentBounds.midX - 16, y: contentBounds.midY - 16, width: 32, height: 32)
    }
}

// MARK: - Daily Recommendation View

@MainActor
final class AppKitDailyRecommendationView: FlippedView {
    private let store: AppStore
    private let source: SourceConnection
    private let tracks: [SourceTrack]

    private let pageView = AppKitPlaylistPageView()
    private let trackList = AppKitVirtualTrackListView()
    private let emptyView = AppKitEmptyStateView()
    private let followButton = AppKitFollowPlaybackButton()
    private let scrollState = QQCollectionScrollState()

    private var preparing = false
    private var following = true
    private var followRequest = UUID()
    private var query = ""
    private var playableOnly = false
    private var observation: ObservationSubscription?

    init(store: AppStore, source: SourceConnection, tracks: [SourceTrack], toolbarClearance: CGFloat) {
        self.store = store
        self.source = source
        self.tracks = tracks
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(pageView)
        pageView.setToolbarClearance(toolbarClearance)

        let bodyHost = FlippedView()
        bodyHost.addSubview(trackList)
        emptyView.isHidden = true
        bodyHost.addSubview(emptyView)
        followButton.isHidden = true
        followButton.onTap = { [weak self] in
            self?.following = true
            self?.followRequest = UUID()
            self?.syncUI()
        }
        bodyHost.addSubview(followButton)
        pageView.setContentView(bodyHost)

        pageView.actionBar.onPlay = { [weak self] in self?.playAll() }
        pageView.actionBar.onQueryChanged = { [weak self] q in self?.query = q; self?.syncUI() }
        pageView.actionBar.onPlayableOnlyChanged = { [weak self] f in self?.playableOnly = f; self?.syncUI() }
        trackList.onManualScroll = { [weak self] in
            if self?.following == true { self?.following = false; self?.syncUI() }
        }

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setToolbarClearance(_ clearance: CGFloat) { pageView.setToolbarClearance(clearance) }

    private func playAll() {
        let playable = tracks.filter(\.isPlayable)
        guard !preparing, !playable.isEmpty else { return }
        preparing = true
        following = true
        followRequest = UUID()
        syncUI()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.preparing = false; self.syncUI() }
            await self.store.playSourceTracks(playable, from: src)
        }
    }

    private func syncUI() {
        let info = PlaylistPageInfo(
            title: "每日推荐", trackCoverID: tracks.first?.coverID,
            owner: store.user?.displayName, description: "QQ 音乐根据你的收听偏好每日推荐的歌曲。",
            trackCount: Int64(tracks.count))
        pageView.configure(sourceID: source.id, info: info, store: store, isActive: true)
        pageView.actionBar.configure(
            searchPrompt: "搜索每日推荐",
            canPlay: !preparing && tracks.contains(where: \.isPlayable),
            playableOnly: playableOnly)

        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = !term.isEmpty || playableOnly
        let indices = tracks.indices.filter { idx in
            let t = tracks[idx]
            return (!playableOnly || t.isPlayable)
                && (term.isEmpty || ([t.title, t.album] + t.artists).contains { $0.localizedStandardContains(term) })
        }
        let visible = indices.map { tracks[$0] }
        let rawCurrent = store.player.currentSourceRow(in: tracks, sourceID: source.id, kind: .playlist, playlistID: nil)
        let currentRow = rawCurrent.flatMap { indices.firstIndex(of: $0) }
        let rawLoading = store.player.loadingSourceRow(in: tracks, sourceID: source.id, kind: .playlist, playlistID: nil)
        let loadingRow = rawLoading.flatMap { indices.firstIndex(of: $0) }

        if visible.isEmpty {
            trackList.isHidden = true; emptyView.isHidden = false; followButton.isHidden = true
            emptyView.configure(symbol: "magnifyingglass", title: "没有匹配的歌曲", detail: "", buttonTitle: nil)
        } else {
            emptyView.isHidden = true; trackList.isHidden = false
            followButton.isHidden = following || currentRow == nil || filtering
            trackList.onPlay = { [weak self] idx in
                guard let self, indices.indices.contains(idx) else { return }
                let realIdx = indices[idx]
                guard self.tracks[realIdx].isPlayable else { return }
                self.following = true
                self.followRequest = UUID()
                let src = self.source
                let track = self.tracks[realIdx]
                Task { await self.store.importTrack(track, from: src, play: true) }
            }
            trackList.update(.init(
                tracks: visible, source: source, paginationOffset: tracks.count,
                store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                loadingRow: loadingRow, followingPlayback: following && !filtering,
                followRequest: followRequest, scrollState: scrollState, isActive: true, history: nil))
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pageView.frame = bounds
        let cb = pageView.contentContainer.bounds
        trackList.frame = cb
        emptyView.frame = cb
        followButton.frame = CGRect(x: (cb.width - 132) * 0.5, y: cb.height - 96 - 34, width: 132, height: 34)
    }
}

// MARK: - Album Detail Sheet Controller

@MainActor
final class AppKitAlbumDetailViewController: NSViewController {
    private let store: AppStore
    private let source: SourceConnection
    private let albumID: String
    var onClose: (() -> Void)?

    private let rootView = FlippedView()
    private let pageView = AppKitPlaylistPageView()
    private let trackList = AppKitVirtualTrackListView()
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private let closeGlass = NativeGlassContainer(shape: .circle, interactive: true)
    private let closeButton = AppKitLayerButton()
    private let favButton = AppKitLayerButton()
    private let scrollState = QQCollectionScrollState()

    private var album: SourceAlbum?
    private var loadError: String?
    private var liked: Bool?
    private var readingFavorite = false
    private var pendingFavorite: Bool?
    private var preparing = false
    private var query = ""
    private var playableOnly = false
    private var followRequest = UUID()
    private var observation: ObservationSubscription?
    private var loadTask: Task<Void, Never>?

    init(store: AppStore, source: SourceConnection, albumID: String) {
        self.store = store
        self.source = source
        self.albumID = albumID
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit { loadTask?.cancel() }

    override func loadView() {
        view = rootView
        rootView.frame = CGRect(x: 0, y: 0, width: 840, height: 590)
        pageView.setToolbarClearance(16)
        rootView.addSubview(pageView)

        let bodyHost = FlippedView()
        bodyHost.addSubview(trackList)
        emptyView.isHidden = true
        bodyHost.addSubview(emptyView)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        bodyHost.addSubview(spinner)
        pageView.setContentView(bodyHost)

        favButton.symbolName = "heart"
        favButton.symbolPointSize = 14
        favButton.foregroundColorProvider = { [weak self] in
            self?.liked == true ? .systemPink : .labelColor
        }
        favButton.onTap = { [weak self] in self?.toggleFavorite() }
        pageView.actionBar.setFavoriteControl(favButton)

        pageView.actionBar.onPlay = { [weak self] in
            guard let self, let tracks = self.album?.tracks else { return }
            self.play(tracks)
        }
        pageView.actionBar.onQueryChanged = { [weak self] q in self?.query = q; self?.syncUI() }
        pageView.actionBar.onPlayableOnlyChanged = { [weak self] f in self?.playableOnly = f; self?.syncUI() }

        closeButton.symbolName = "xmark"
        closeButton.symbolPointSize = 13
        closeButton.symbolWeight = .semibold
        closeButton.foregroundColorProvider = { .labelColor }
        closeButton.toolTip = "关闭专辑"
        closeButton.onTap = { [weak self] in self?.onClose?() }
        closeGlass.contentContainer.addSubview(closeButton)
        rootView.addSubview(closeGlass)

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        loadAlbum()
        readFavorite()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        pageView.frame = rootView.bounds
        closeGlass.frame = CGRect(x: rootView.bounds.width - 44, y: 12, width: 32, height: 32)
        closeButton.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
        let cb = pageView.contentContainer.bounds
        trackList.frame = cb
        emptyView.frame = cb
        spinner.frame = CGRect(x: cb.midX - 16, y: cb.midY - 16, width: 32, height: 32)
    }

    private func loadAlbum() {
        loadError = nil
        syncUI()
        let src = source
        let aid = albumID
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                self.album = try await self.store.api.sourceAlbum(id: src.id, resourceID: aid)
            } catch {
                if !Task.isCancelled { self.loadError = error.localizedDescription }
            }
            self.syncUI()
        }
    }

    private func readFavorite() {
        guard !readingFavorite, pendingFavorite == nil else { return }
        readingFavorite = true
        let src = source
        let aid = albumID
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.readingFavorite = false; self.syncUI() }
            self.liked = try? await self.store.api.isQQAlbumFavorite(sourceID: src.id, albumID: aid)
        }
    }

    private func toggleFavorite() {
        guard let current = liked, pendingFavorite == nil else { readFavorite(); return }
        let target = !current
        pendingFavorite = target
        syncUI()
        let src = source
        let aid = albumID
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingFavorite = nil; self.syncUI() }
            do {
                self.liked = try await self.store.api.setQQAlbumFavorite(source: src, albumID: aid, enabled: target)
            } catch {
                self.liked = try? await self.store.api.isQQAlbumFavorite(sourceID: src.id, albumID: aid)
            }
        }
    }

    private func play(_ tracks: [SourceTrack], startingWith id: String? = nil) {
        let queue = tracks.filter(\.isPlayable)
        guard !preparing, !queue.isEmpty else { return }
        let idx = id.flatMap { t in queue.firstIndex { $0.id == t } } ?? 0
        preparing = true
        syncUI()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.preparing = false; self.syncUI() }
            await self.store.playSourceTracks(queue, from: src, startingAt: idx)
        }
    }

    private func syncUI() {
        favButton.symbolName = (pendingFavorite ?? liked) == true ? "heart.fill" : "heart"
        favButton.isEnabled = !readingFavorite && pendingFavorite == nil
        favButton.refreshAppearance()

        guard let album else {
            trackList.isHidden = true
            if let loadError {
                spinner.stopAnimation(nil); emptyView.isHidden = false
                emptyView.configure(symbol: "opticaldisc", title: "无法读取专辑", detail: loadError, buttonTitle: "重试") { [weak self] in
                    self?.loadAlbum()
                }
            } else {
                emptyView.isHidden = true; spinner.startAnimation(nil)
            }
            return
        }
        spinner.stopAnimation(nil)
        let tracks = album.tracks ?? []
        let info = PlaylistPageInfo(
            title: album.name ?? album.title ?? "专辑", coverID: album.coverID,
            owner: album.artist, description: album.description, trackCount: Int64(tracks.count))
        pageView.configure(sourceID: source.id, info: info, store: store, isActive: true, isAlbum: true)
        pageView.actionBar.configure(
            searchPrompt: "搜索本专辑",
            canPlay: !preparing && tracks.contains(where: \.isPlayable),
            playableOnly: playableOnly)

        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = tracks.filter { track in
            (!playableOnly || track.isPlayable)
                && (term.isEmpty || track.title.localizedStandardContains(term)
                    || track.artists.contains { $0.localizedStandardContains(term) })
        }
        if visible.isEmpty {
            trackList.isHidden = true; emptyView.isHidden = false
            emptyView.configure(
                symbol: term.isEmpty ? "music.note.list" : "magnifyingglass",
                title: tracks.isEmpty ? "专辑暂无曲目" : "没有匹配的歌曲", detail: "", buttonTitle: nil)
        } else {
            emptyView.isHidden = true; trackList.isHidden = false
            let currentID = store.player.currentTrack?.bindings.first { $0.sourceConnectionID == source.id }?.sourceTrackID
            let currentRow = visible.firstIndex { $0.id == currentID }
            trackList.onPlay = { [weak self] idx in
                guard let self, visible.indices.contains(idx) else { return }
                self.play(tracks, startingWith: visible[idx].id)
            }
            trackList.update(.init(
                tracks: visible, source: source, paginationOffset: visible.count,
                store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                loadingRow: store.player.isLoading ? currentRow : nil,
                followingPlayback: false, followRequest: followRequest,
                scrollState: scrollState, isActive: true, history: nil))
        }
    }
}

// MARK: - Artist Detail Sheet Controller

@MainActor
final class AppKitArtistDetailViewController: NSViewController {
    private let store: AppStore
    private let source: SourceConnection
    private let artistID: String
    var onClose: (() -> Void)?
    var onOpenAlbum: ((String) -> Void)?

    private let rootView = FlippedView()
    private let titleLabel = NSTextField(labelWithString: "正在读取…")
    private let doneButton = NSButton(title: "完成", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var albumButtons: [AppKitLayerButton] = []

    init(store: AppStore, source: SourceConnection, artistID: String) {
        self.store = store
        self.source = source
        self.artistID = artistID
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootView
        rootView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        titleLabel.font = NSFont.systemFont(ofSize: 22, weight: .bold)
        rootView.addSubview(titleLabel)
        doneButton.bezelStyle = .rounded
        doneButton.target = self
        doneButton.action = #selector(closeTapped)
        rootView.addSubview(doneButton)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.documentView = docView
        rootView.addSubview(scrollView)

        load()
    }

    @objc private func closeTapped() { onClose?() }

    private func load() {
        let src = source
        let aid = artistID
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let artist = try await self.store.api.sourceArtist(id: src.id, resourceID: aid)
                self.titleLabel.stringValue = artist.name
                let albums = artist.albums ?? []
                for btn in self.albumButtons { btn.removeFromSuperview() }
                self.albumButtons = albums.map { album in
                    let btn = AppKitLayerButton()
                    btn.title = album.name ?? album.title ?? "专辑"
                    btn.symbolName = "opticaldisc"
                    btn.foregroundColorProvider = { .labelColor }
                    btn.backgroundColorProvider = { NSColor.controlBackgroundColor.withAlphaComponent(0.6) }
                    btn.cornerRadius = 10
                    btn.onTap = { [weak self] in self?.onOpenAlbum?(album.id) }
                    self.docView.addSubview(btn)
                    return btn
                }
                self.viewDidLayout()
            } catch {
                self.titleLabel.stringValue = "无法读取歌手：\(error.localizedDescription)"
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        titleLabel.frame = CGRect(x: 24, y: 20, width: w - 120, height: 28)
        doneButton.frame = CGRect(x: w - 88, y: 18, width: 64, height: 28)
        scrollView.frame = CGRect(x: 20, y: 60, width: w - 40, height: max(0, h - 80))
        var y: CGFloat = 4
        for btn in albumButtons {
            btn.frame = CGRect(x: 0, y: y, width: scrollView.bounds.width - 12, height: 42)
            y += 50
        }
        docView.frame = CGRect(x: 0, y: 0, width: scrollView.bounds.width, height: max(scrollView.bounds.height, y))
    }
}

// MARK: - Similar Songs Sheet Controller

@MainActor
final class AppKitSimilarSongsViewController: NSViewController {
    private let store: AppStore
    private let source: SourceConnection
    private let seedTrack: SourceTrack
    var onClose: (() -> Void)?

    private let rootView = FlippedView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let doneButton = NSButton(title: "完成", target: nil, action: nil)
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var rows: [AppKitSourceTrackRowView] = []
    private let spinner = NSProgressIndicator()
    private let emptyView = AppKitEmptyStateView()

    init(store: AppStore, source: SourceConnection, track: SourceTrack) {
        self.store = store
        self.source = source
        self.seedTrack = track
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootView
        rootView.frame = CGRect(x: 0, y: 0, width: 720, height: 500)
        titleLabel.stringValue = "与「\(seedTrack.title)」相似的歌曲"
        titleLabel.font = NSFont.systemFont(ofSize: 18, weight: .bold)
        titleLabel.lineBreakMode = .byTruncatingTail
        rootView.addSubview(titleLabel)

        doneButton.bezelStyle = .rounded
        doneButton.target = self
        doneButton.action = #selector(closeTapped)
        rootView.addSubview(doneButton)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.documentView = docView
        rootView.addSubview(scrollView)

        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        rootView.addSubview(spinner)

        emptyView.isHidden = true
        rootView.addSubview(emptyView)

        loadSimilar()
    }

    @objc private func closeTapped() { onClose?() }

    private func loadSimilar() {
        spinner.startAnimation(nil)
        emptyView.isHidden = true
        let src = source
        let seed = seedTrack
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.spinner.stopAnimation(nil) }
            do {
                let query = ([seed.title] + seed.artists.prefix(1)).joined(separator: " ")
                let catalog = try await self.store.api.searchSource(id: src.id, query: query, offset: 0, limit: 25)
                let results = catalog.tracks.filter { $0.id != seed.id }
                for r in self.rows { r.removeFromSuperview() }
                self.rows = results.enumerated().map { idx, t in
                    let row = AppKitSourceTrackRowView()
                    row.configure(track: t, source: src, store: self.store, isCurrent: false, isPlaying: false, isActive: true, showsDivider: idx < results.count - 1)
                    self.docView.addSubview(row)
                    return row
                }
                if results.isEmpty {
                    self.emptyView.isHidden = false
                    self.emptyView.configure(symbol: "music.note", title: "暂未找到相似歌曲", detail: "", buttonTitle: nil)
                }
                self.viewDidLayout()
            } catch {
                self.emptyView.isHidden = false
                self.emptyView.configure(symbol: "wifi.exclamationmark", title: "搜索失败", detail: error.localizedDescription, buttonTitle: "重试") { [weak self] in
                    self?.loadSimilar()
                }
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        titleLabel.frame = CGRect(x: 24, y: 18, width: w - 120, height: 24)
        doneButton.frame = CGRect(x: w - 88, y: 16, width: 64, height: 28)
        let body = CGRect(x: 0, y: 54, width: w, height: max(0, h - 54))
        scrollView.frame = body
        emptyView.frame = body
        spinner.frame = CGRect(x: body.midX - 16, y: body.midY - 16, width: 32, height: 32)
        var y: CGFloat = 0
        for row in rows {
            row.frame = CGRect(x: 0, y: y, width: body.width, height: AppKitSourceTrackRowView.height)
            y += AppKitSourceTrackRowView.height
        }
        docView.frame = CGRect(x: 0, y: 0, width: body.width, height: max(body.height, y))
    }
}

// MARK: - Pure AppKit Discovery Search Popover Controller

@MainActor
final class AppKitDiscoverySearchViewController: NSViewController, NSTextFieldDelegate {
    private let store: AppStore
    var onManageSources: (() -> Void)?
    var onOpenAlbum: ((String) -> Void)?
    var onOpenArtist: ((String) -> Void)?
    var onDismiss: (() -> Void)?

    private let rootView = FlippedView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let clearButton = AppKitLayerButton()
    private let separator = CALayer()
    private let scrollView = NSScrollView()
    private let docView = FlippedView()

    private var submitted = ""
    private var suggestions: [DiscoveryItem] = []
    private var catalog: SourceCatalog?
    private var loading = false
    private var suggesting = false
    private var failure: String?
    private var openingTrack = false

    private var suggestionTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?
    private var hotwordTask: Task<Void, Never>?
    private var observation: ObservationSubscription?
    private var rowViews: [NSView] = []

    init(store: AppStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        suggestionTask?.cancel()
        resultTask?.cancel()
        hotwordTask?.cancel()
    }

    private var activeSource: SourceConnection? {
        guard let uid = store.user?.id else { return nil }
        return store.sources.first { $0.kind == "qq" && $0.enabled && $0.state == "active" && $0.ownerID == uid }
    }

    override func loadView() {
        view = rootView
        rootView.wantsLayer = true
        rootView.frame = CGRect(x: 0, y: 0, width: 440, height: 480)

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        searchIcon.imageScaling = .scaleProportionallyDown
        searchIcon.contentTintColor = .secondaryLabelColor
        rootView.addSubview(searchIcon)

        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.cell?.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.cell?.wraps = false
        searchField.lineBreakMode = .byClipping
        searchField.placeholderString = "歌曲、歌手或专辑"
        searchField.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        searchField.delegate = self
        rootView.addSubview(searchField)

        clearButton.symbolName = "xmark.circle.fill"
        clearButton.symbolPointSize = 13
        clearButton.foregroundColorProvider = { .secondaryLabelColor }
        clearButton.isHidden = true
        clearButton.onTap = { [weak self] in
            guard let self else { return }
            self.searchField.stringValue = ""
            self.clearButton.isHidden = true
            self.submitted = ""
            self.catalog = nil
            self.suggestions = []
            self.rebuildRows()
        }
        rootView.addSubview(clearButton)

        separator.backgroundColor = NSColor.separatorColor.cgColor
        rootView.layer?.addSublayer(separator)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.documentView = docView
        rootView.addSubview(scrollView)

        observation = ObservationSubscription { [weak self] in self?.rebuildRows() }
        rebuildRows()
        loadHotwords()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }

    private func loadHotwords() {
        guard let src = activeSource else { return }
        hotwordTask?.cancel()
        hotwordTask = Task { @MainActor [weak self] in
            try? await self?.store.refreshDiscovery(from: src, mode: .hotwords, force: false)
            self?.rebuildRows()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        clearButton.isHidden = searchField.stringValue.isEmpty
        suggestionTask?.cancel()
        suggestions = []
        suggesting = false
        if text.isEmpty {
            submitted = ""
            catalog = nil
            rebuildRows()
            return
        }
        guard let src = activeSource else { rebuildRows(); return }
        suggesting = true
        rebuildRows()
        suggestionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(280))
                guard let self, !Task.isCancelled else { return }
                let page = try await self.store.api.discoverSource(id: src.id, mode: .suggestions, query: text)
                guard !Task.isCancelled else { return }
                self.suggestions = page.suggestions
                self.suggesting = false
                self.rebuildRows()
            } catch {
                if !Task.isCancelled { self?.suggesting = false; self?.rebuildRows() }
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { submitSearch(text, offset: 0) }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            onDismiss?()
            return true
        }
        return false
    }

    private func submitSearch(_ query: String, offset: Int) {
        guard let src = activeSource else { return }
        searchField.stringValue = query
        clearButton.isHidden = false
        submitted = query
        loading = true
        failure = nil
        catalog = nil
        rebuildRows()

        resultTask?.cancel()
        resultTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.loading = false; self.rebuildRows() }
            do {
                let res = try await self.store.api.searchSource(id: src.id, query: query, offset: offset, limit: 30)
                guard !Task.isCancelled, self.submitted == query else { return }
                self.catalog = res
            } catch {
                if !Task.isCancelled { self.failure = error.localizedDescription }
            }
        }
    }

    private func rebuildRows() {
        for v in rowViews { v.removeFromSuperview() }
        rowViews.removeAll()

        guard let source = activeSource else {
            let empty = AppKitEmptyStateView()
            empty.configure(symbol: "music.note.house", title: "连接音乐账号", detail: "请在「我的」中配置 QQ 音乐账号。", buttonTitle: "管理音乐账号", prominent: true) { [weak self] in
                self?.onManageSources?()
            }
            addRow(empty, height: 220)
            layoutRows()
            return
        }

        let text = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            addHeading("大家都在搜")
            let hotwords = store.discoveryPage(from: source, mode: .hotwords)?.hotwords ?? []
            if hotwords.isEmpty {
                addCaption("正在读取热搜…")
            } else {
                for (idx, word) in hotwords.enumerated() {
                    let row = SearchHotwordRowView(index: idx, word: word) { [weak self] in
                        self?.submitSearch(word, offset: 0)
                    }
                    addRow(row, height: 36)
                }
            }
        } else if submitted == text {
            addHeading("歌曲结果")
            if loading { addCaption("正在搜索…") }
            if let failure { addCaption(failure) }
            if let catalog {
                if catalog.tracks.isEmpty { addCaption("未找到相关歌曲") }
                for track in catalog.tracks {
                    let row = SearchItemRowView(
                        sourceID: source.id, store: store,
                        title: track.title, subtitle: track.artists.joined(separator: " / "),
                        coverID: track.coverID, symbol: "play.fill", enabled: track.isPlayable
                    ) { [weak self] in self?.playTrack(track, source: source) }
                    addRow(row, height: 52)
                }
                if catalog.offset > 0 || catalog.hasMore {
                    let pager = FlippedView()
                    if catalog.offset > 0 {
                        let prev = AppKitLayerButton(frame: CGRect(x: 14, y: 6, width: 64, height: 28))
                        prev.title = "上一页"
                        prev.foregroundColorProvider = { .controlAccentColor }
                        prev.onTap = { [weak self] in self?.submitSearch(text, offset: max(0, Int(catalog.offset) - 30)) }
                        pager.addSubview(prev)
                    }
                    if catalog.hasMore {
                        let next = AppKitLayerButton(frame: CGRect(x: 362, y: 6, width: 64, height: 28))
                        next.title = "下一页"
                        next.foregroundColorProvider = { .controlAccentColor }
                        next.onTap = { [weak self] in self?.submitSearch(text, offset: Int(catalog.offset) + 30) }
                        pager.addSubview(next)
                    }
                    addRow(pager, height: 40)
                }
            }
        } else {
            addHeading("搜索建议")
            if suggesting { addCaption("正在获取建议…") }
            for item in suggestions {
                let row = SearchItemRowView(
                    sourceID: source.id, store: store,
                    title: item.title, subtitle: item.subtitle,
                    coverID: item.coverID, symbol: item.kind == "track" ? "play.fill" : "chevron.right", enabled: true
                ) { [weak self] in self?.openSuggestion(item, source: source) }
                addRow(row, height: 52)
            }
            let searchBtn = AppKitLayerButton()
            searchBtn.title = "搜索“\(text)”"
            searchBtn.symbolName = "magnifyingglass"
            searchBtn.foregroundColorProvider = { .controlAccentColor }
            searchBtn.onTap = { [weak self] in self?.submitSearch(text, offset: 0) }
            addRow(searchBtn, height: 40)
        }
        layoutRows()
    }

    private func addHeading(_ text: String) {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        lbl.textColor = .secondaryLabelColor
        let box = FlippedView()
        lbl.frame = CGRect(x: 14, y: 8, width: 400, height: 16)
        box.addSubview(lbl)
        addRow(box, height: 28)
    }

    private func addCaption(_ text: String) {
        let lbl = NSTextField(labelWithString: text)
        lbl.font = NSFont.preferredFont(forTextStyle: .caption1)
        lbl.textColor = .secondaryLabelColor
        let box = FlippedView()
        lbl.frame = CGRect(x: 14, y: 8, width: 400, height: 18)
        box.addSubview(lbl)
        addRow(box, height: 32)
    }

    private func addRow(_ view: NSView, height: CGFloat) {
        view.frame = CGRect(x: 0, y: 0, width: 440, height: height)
        docView.addSubview(view)
        rowViews.append(view)
    }

    private func layoutRows() {
        let w = max(200, scrollView.bounds.width)
        var y: CGFloat = 4
        for v in rowViews {
            let h = v.frame.height
            v.frame = CGRect(x: 0, y: y, width: w, height: h)
            y += h + 2
        }
        docView.frame = CGRect(x: 0, y: 0, width: w, height: max(scrollView.bounds.height, y + 8))
    }

    private func playTrack(_ track: SourceTrack, source: SourceConnection) {
        guard track.isPlayable, !openingTrack else { return }
        openingTrack = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.openingTrack = false }
            await self.store.importTrack(track, from: source, play: true)
            self.onDismiss?()
        }
    }

    private func openSuggestion(_ item: DiscoveryItem, source: SourceConnection) {
        switch item.kind {
        case "album":
            onDismiss?(); onOpenAlbum?(item.id)
        case "artist":
            onDismiss?(); onOpenArtist?(item.id)
        case "track":
            guard !openingTrack else { return }
            openingTrack = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.openingTrack = false }
                if let track = try? await self.store.api.sourceTrack(id: source.id, resourceID: item.id) {
                    await self.store.importTrack(track, from: source, play: true)
                    self.onDismiss?()
                }
            }
        default:
            submitSearch(item.title, offset: 0)
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        searchIcon.frame = CGRect(x: 14, y: 14, width: 16, height: 16)
        clearButton.frame = CGRect(x: w - 34, y: 10, width: 24, height: 24)
        searchField.frame = CGRect(x: 36, y: 12, width: w - 76, height: 20)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        separator.frame = CGRect(x: 0, y: 43, width: w, height: 0.5)
        CATransaction.commit()
        scrollView.frame = CGRect(x: 0, y: 44, width: w, height: max(0, h - 44))
        layoutRows()
    }
}

private final class SearchHotwordRowView: FlippedView {
    private let numLabel = NSTextField(labelWithString: "")
    private let wordLabel = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let onTap: () -> Void

    init(index: Int, word: String, onTap: @escaping () -> Void) {
        self.onTap = onTap
        super.init(frame: .zero)
        numLabel.stringValue = String(format: "%02d", index + 1)
        numLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        numLabel.textColor = index < 3 ? .controlAccentColor : .secondaryLabelColor
        addSubview(numLabel)

        wordLabel.stringValue = word
        wordLabel.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        wordLabel.lineBreakMode = .byTruncatingTail
        addSubview(wordLabel)

        icon.image = NSImage(systemSymbolName: "arrow.up.left", accessibilityDescription: nil)
        icon.contentTintColor = .tertiaryLabelColor
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        numLabel.frame = CGRect(x: 14, y: 10, width: 24, height: 16)
        icon.frame = CGRect(x: bounds.width - 28, y: 11, width: 14, height: 14)
        wordLabel.frame = CGRect(x: 44, y: 9, width: max(40, bounds.width - 80), height: 18)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}

private final class SearchItemRowView: FlippedView {
    private let coverView = AppKitCoverView(size: 36, cornerRadius: 6)
    private let titleLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let onTap: () -> Void
    private let enabled: Bool

    init(sourceID: String, store: AppStore, title: String, subtitle: String, coverID: String?, symbol: String, enabled: Bool, onTap: @escaping () -> Void) {
        self.onTap = onTap
        self.enabled = enabled
        super.init(frame: .zero)
        alphaValue = enabled ? 1.0 : 0.55
        coverView.configure(sourceID: sourceID, coverID: coverID, store: store, isActive: true, maximumPixelSize: 80)
        addSubview(coverView)

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subLabel.stringValue = subtitle
        subLabel.font = NSFont.preferredFont(forTextStyle: .caption1)
        subLabel.textColor = .secondaryLabelColor
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = .secondaryLabelColor
        addSubview(icon)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        coverView.frame = CGRect(x: 14, y: 8, width: 36, height: 36)
        icon.frame = CGRect(x: bounds.width - 28, y: 19, width: 14, height: 14)
        let textW = max(40, bounds.width - 94)
        titleLabel.frame = CGRect(x: 60, y: 8, width: textW, height: 18)
        subLabel.frame = CGRect(x: 60, y: 28, width: textW, height: 15)
    }

    override func mouseUp(with event: NSEvent) {
        guard enabled else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onTap() }
    }
}
