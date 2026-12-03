import AppKit
import MusicCore
import QuartzCore

// MARK: - Pure AppKit QQ Source Playlist View (Discovery & Favorites Playlists)

@MainActor
final class AppKitQQSourcePlaylistView: FlippedView {
    private let store: AppStore
    private let source: SourceConnection
    private let state: QQCollectionState
    private let initialInfo: PlaylistPageInfo?
    private let onManageSources: () -> Void
    var onOpenSimilar: ((SourceTrack) -> Void)?

    private let pageView = AppKitPlaylistPageView()
    private let trackList = AppKitVirtualTrackListView()
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private let followButton = AppKitFollowPlaybackButton()
    private let favButton = AppKitLayerButton()

    private var liked: Bool?
    private var readingFav = false
    private var pendingFav: Bool?
    private var query = ""
    private var playableOnly = false
    private var isActive = true
    private var bottomClearance: CGFloat = 86
    private var observation: ObservationSubscription?

    init(
        store: AppStore, source: SourceConnection, state: QQCollectionState,
        initialInfo: PlaylistPageInfo? = nil, toolbarClearance: CGFloat = 52,
        bottomClearance: CGFloat = 86, onManageSources: @escaping () -> Void
    ) {
        self.store = store
        self.source = source
        self.state = state
        self.initialInfo = initialInfo
        self.bottomClearance = bottomClearance
        self.onManageSources = onManageSources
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
        followButton.isHidden = true
        followButton.onTap = { [weak self] in
            self?.state.followingPlayback = true
            self?.state.followRequest = UUID()
            self?.syncUI()
        }
        bodyHost.addSubview(followButton)
        pageView.setContentView(bodyHost)

        if state.kind == .playlist, state.playlistID != nil {
            favButton.symbolName = "heart"
            favButton.symbolPointSize = 14
            favButton.foregroundColorProvider = { [weak self] in
                self?.liked == true ? .systemPink : .labelColor
            }
            favButton.onTap = { [weak self] in self?.togglePlaylistFavorite() }
            pageView.actionBar.setFavoriteControl(favButton)
            readPlaylistFavorite()
        } else if state.kind == .favorites {
            let sysIcon = AppKitLayerButton()
            sysIcon.symbolName = "heart.fill"
            sysIcon.symbolPointSize = 14
            sysIcon.foregroundColorProvider = { .systemPink }
            sysIcon.toolTip = "系统列表无需再次收藏"
            pageView.actionBar.setFavoriteControl(sysIcon)
        }

        pageView.actionBar.onPlay = { [weak self] in
            guard let self, let idx = self.state.tracks.firstIndex(where: \.isPlayable) else { return }
            self.play(at: idx)
        }
        pageView.actionBar.onQueryChanged = { [weak self] q in self?.query = q; self?.syncUI() }
        pageView.actionBar.onPlayableOnlyChanged = { [weak self] f in self?.playableOnly = f; self?.syncUI() }

        trackList.onManualScroll = { [weak self] in
            if self?.state.followingPlayback == true {
                self?.state.followingPlayback = false
                self?.syncUI()
            }
        }
        trackList.onNearEnd = { [weak self] in
            guard let self, !self.isFiltering else { return }
            self.state.requestMore()
        }
        trackList.onFindSimilar = { [weak self] track in self?.onOpenSimilar?(track) }

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        state.activate()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private var isFiltering: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || playableOnly
    }

    func setActive(_ active: Bool) {
        isActive = active
        state.trackScroll.isActive = active
        if active { state.activate() } else { state.deactivate(preservingLayout: true) }
        syncUI()
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        pageView.setToolbarClearance(clearance)
    }

    private func play(at index: Int) {
        guard state.tracks.indices.contains(index), state.tracks[index].isPlayable,
              let version = state.cursor.sessionVersion
        else { return }
        state.followingPlayback = true
        state.followRequest = UUID()
        store.player.playQQCollection(
            sourceID: source.id, kind: state.kind, playlistID: state.playlistID,
            sessionVersion: version, startIndex: index, expectedTrackID: state.tracks[index].id)
    }

    private func readPlaylistFavorite() {
        guard let pid = state.playlistID, !readingFav, pendingFav == nil else { return }
        readingFav = true
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.readingFav = false; self.syncUI() }
            self.liked = try? await self.store.api.isQQPlaylistFavorite(sourceID: src.id, playlistID: pid)
        }
    }

    private func togglePlaylistFavorite() {
        guard let pid = state.playlistID else { return }
        guard let current = liked, pendingFav == nil else { readPlaylistFavorite(); return }
        let target = !current
        pendingFav = target
        syncUI()
        let src = source
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.pendingFav = nil; self.syncUI() }
            do {
                self.liked = try await self.store.api.setQQPlaylistFavorite(source: src, playlistID: pid, enabled: target)
            } catch {
                self.liked = try? await self.store.api.isQQPlaylistFavorite(sourceID: src.id, playlistID: pid)
            }
        }
    }

    private func syncUI() {
        if state.kind == .playlist {
            favButton.symbolName = (pendingFav ?? liked) == true ? "heart.fill" : "heart"
            favButton.isEnabled = !readingFav && pendingFav == nil
            favButton.refreshAppearance()
        }

        let name = state.playlist?.name.isEmpty == false ? state.playlist?.name : nil
        let explicitCover = [initialInfo?.coverID, state.playlist?.coverID].compactMap { $0 }.first { !$0.isEmpty }
        let trackCover = state.kind == .favorites ? state.tracks.first?.coverID
            : state.tracks.first(where: { $0.coverID?.isEmpty == false })?.coverID
        let descCandidates = [state.playlist?.description, initialInfo?.description]
        let desc = descCandidates.compactMap { $0 }.first(where: { !$0.isEmpty })
            ?? (state.kind == .favorites ? "你在 QQ 音乐中标记为喜欢的歌曲。" : (state.playlist?.description == "" ? "暂无歌单简介" : nil))

        let info = PlaylistPageInfo(
            title: initialInfo?.title ?? name ?? (state.kind == .favorites ? "喜欢的歌曲" : "歌单"),
            coverID: state.kind == .favorites ? nil : explicitCover,
            background: .standard,
            trackCoverID: trackCover.flatMap { $0.isEmpty ? nil : $0 },
            owner: initialInfo?.owner ?? (state.kind == .favorites ? store.user?.displayName : nil),
            tags: initialInfo?.tags ?? [], description: desc,
            trackCount: state.cursor.total,
            coverTrackID: state.kind == .favorites ? state.tracks.first?.id : initialInfo?.coverTrackID)

        pageView.configure(sourceID: source.id, info: info, store: store, isActive: isActive)
        pageView.actionBar.configure(
            searchPrompt: state.kind == .favorites ? "搜索喜欢的歌曲" : "搜索本歌单",
            canPlay: !state.loading && state.tracks.contains(where: \.isPlayable) && !store.player.isPreparingQQQueue,
            playableOnly: playableOnly,
            onRefresh: { [weak self] in self?.state.refresh() })

        if state.readingPreview {
            trackList.isHidden = true; emptyView.isHidden = true; spinner.stopAnimation(nil); followButton.isHidden = true
        } else if state.loading && state.tracks.isEmpty {
            trackList.isHidden = true; emptyView.isHidden = true; spinner.startAnimation(nil); followButton.isHidden = true
        } else if state.tracks.isEmpty, let failure = state.failure {
            trackList.isHidden = true; spinner.stopAnimation(nil); emptyView.isHidden = false; followButton.isHidden = true
            emptyView.configure(
                symbol: state.needsLogin ? "person.crop.circle.badge.exclamationmark" : "wifi.exclamationmark",
                title: state.needsLogin ? "请重新登录" : "暂时无法读取",
                detail: failure, buttonTitle: state.needsLogin ? "管理音乐账户" : "重试") { [weak self] in
                    if self?.state.needsLogin == true { self?.onManageSources() } else { self?.state.refresh() }
                }
        } else if state.tracks.isEmpty {
            trackList.isHidden = true; followButton.isHidden = true
            if state.cursor.hasMore {
                emptyView.isHidden = true; spinner.startAnimation(nil)
            } else {
                spinner.stopAnimation(nil); emptyView.isHidden = false
                emptyView.configure(
                    symbol: "music.note",
                    title: state.kind == .favorites ? "还没有喜欢的歌曲" : "歌单中没有可播放的歌曲",
                    detail: "", buttonTitle: nil)
            }
        } else {
            spinner.stopAnimation(nil)
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let indices = term.isEmpty ? Array(state.tracks.indices) : state.matchingTrackIndices(term)
            let filtered = playableOnly ? indices.filter { state.tracks[$0].isPlayable } : indices
            let visible = filtered.map { state.tracks[$0] }
            let rawCurrent = store.player.currentSourceRow(
                in: state.tracks, sourceID: source.id, kind: state.kind, playlistID: state.playlistID)
            let rawLoading = store.player.loadingSourceRow(
                in: state.tracks, sourceID: source.id, kind: state.kind, playlistID: state.playlistID)
            let currentRow = rawCurrent.flatMap { filtered.firstIndex(of: $0) }
            let loadingRow = rawLoading.flatMap { filtered.firstIndex(of: $0) }

            if visible.isEmpty {
                trackList.isHidden = true; emptyView.isHidden = false; followButton.isHidden = true
                emptyView.configure(symbol: "magnifyingglass", title: "没有匹配的歌曲", detail: "", buttonTitle: nil)
            } else {
                emptyView.isHidden = true; trackList.isHidden = false
                followButton.isHidden = state.followingPlayback || currentRow == nil || !isActive || isFiltering
                trackList.onPlay = { [weak self] idx in
                    guard let self, filtered.indices.contains(idx) else { return }
                    self.play(at: filtered[idx])
                }
                trackList.update(.init(
                    tracks: visible, source: source,
                    paginationOffset: isFiltering ? visible.count : state.tracks.count,
                    store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                    loadingRow: loadingRow,
                    followingPlayback: state.followingPlayback && !isFiltering,
                    followRequest: state.followRequest,
                    scrollState: state.trackScroll, isActive: isActive, history: nil,
                    defaultFavorited: state.kind == .favorites))
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pageView.frame = bounds
        let cb = pageView.contentContainer.bounds
        trackList.frame = cb
        emptyView.frame = cb
        spinner.frame = CGRect(x: cb.midX - 16, y: cb.midY - 16, width: 32, height: 32)
        followButton.frame = CGRect(x: (cb.width - 132) * 0.5, y: cb.height - bottomClearance - 44, width: 132, height: 34)
    }
}

// MARK: - Pure AppKit Collected Playlists Grid View ("收藏 -> 歌单")

@MainActor
final class AppKitQQPlaylistsGridView: FlippedView {
    private let store: AppStore
    private let source: SourceConnection
    private let state: QQCollectionState
    private let onManageSources: () -> Void
    var onOpenPlaylist: ((QQPlaylistSummary) -> Void)?

    private let bgView = WorkspaceBackgroundView()
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var cards: [AppKitShelfCardView] = []
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private var toolbarClearance: CGFloat = 52
    private var bottomClearance: CGFloat = 86
    private var isActive = true
    private var playlistsByID: [String: QQPlaylistSummary] = [:]
    private var observation: ObservationSubscription?

    init(
        store: AppStore, source: SourceConnection, state: QQCollectionState,
        toolbarClearance: CGFloat, bottomClearance: CGFloat, onManageSources: @escaping () -> Void
    ) {
        self.store = store
        self.source = source
        self.state = state
        self.toolbarClearance = toolbarClearance
        self.bottomClearance = bottomClearance
        self.onManageSources = onManageSources
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(bgView)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        let clip = AppKitFlippedClipView()
        clip.drawsBackground = false
        clip.onScroll = { [weak self] in self?.checkNearEnd() }
        scrollView.contentView = clip
        scrollView.documentView = docView
        addSubview(scrollView)

        emptyView.isHidden = true
        addSubview(emptyView)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        addSubview(spinner)

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
        state.activate()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func setActive(_ active: Bool) {
        isActive = active
        if active { state.activate() } else { state.deactivate(preservingLayout: true) }
        syncUI()
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        toolbarClearance = clearance
        needsLayout = true
    }

    private func checkNearEnd() {
        let clip = scrollView.contentView
        if docView.bounds.height - clip.bounds.origin.y - clip.bounds.height < 400 {
            state.requestMore()
        }
    }

    private func syncUI() {
        let playlists = state.playlists
        playlistsByID = Dictionary(uniqueKeysWithValues: playlists.map { ($0.id, $0) })

        if state.readingPreview {
            scrollView.isHidden = true; emptyView.isHidden = true; spinner.stopAnimation(nil)
        } else if state.loading && playlists.isEmpty {
            scrollView.isHidden = true; emptyView.isHidden = true; spinner.startAnimation(nil)
        } else if playlists.isEmpty, let failure = state.failure {
            scrollView.isHidden = true; spinner.stopAnimation(nil); emptyView.isHidden = false
            emptyView.configure(
                symbol: state.needsLogin ? "person.crop.circle.badge.exclamationmark" : "wifi.exclamationmark",
                title: state.needsLogin ? "请重新登录" : "暂时无法读取歌单",
                detail: failure, buttonTitle: state.needsLogin ? "管理音乐账户" : "重试") { [weak self] in
                    if self?.state.needsLogin == true { self?.onManageSources() } else { self?.state.refresh() }
                }
        } else if playlists.isEmpty {
            scrollView.isHidden = true; spinner.stopAnimation(nil); emptyView.isHidden = false
            emptyView.configure(symbol: "music.note.list", title: "还没有收藏的歌单", detail: "", buttonTitle: nil)
        } else {
            spinner.stopAnimation(nil); emptyView.isHidden = true; scrollView.isHidden = false
            while cards.count < playlists.count {
                let card = AppKitShelfCardView()
                card.onSelect = { [weak self] id in
                    if let summary = self?.playlistsByID[id] { self?.onOpenPlaylist?(summary) }
                }
                docView.addSubview(card)
                cards.append(card)
            }
            for (idx, card) in cards.enumerated() {
                if idx < playlists.count {
                    let p = playlists[idx]
                    card.isHidden = false
                    card.configure(
                        item: AppKitDiscoveryShelfItem(
                            id: p.id, title: p.name,
                            subtitle: p.trackCount > 0 ? "\(p.trackCount) 首歌曲" : "",
                            coverID: p.coverID),
                        sourceID: source.id, store: store, isActive: isActive)
                } else {
                    card.isHidden = true
                }
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        bgView.frame = bounds
        scrollView.frame = bounds
        emptyView.frame = bounds
        spinner.frame = CGRect(x: bounds.midX - 16, y: bounds.midY - 16, width: 32, height: 32)

        let visible = cards.filter { !$0.isHidden }
        let padX: CGFloat = 28
        let topPad = max(24, toolbarClearance + 14)
        let cardW = DiscoveryCardMetrics.coverSize
        let cardH = DiscoveryCardMetrics.height
        let gap: CGFloat = 20
        let contentW = max(cardW, bounds.width - padX * 2)
        let cols = max(1, Int(((contentW + gap) / (cardW + gap)).rounded(.down)))
        let actualGap = cols > 1 ? min(32, (contentW - CGFloat(cols) * cardW) / CGFloat(cols - 1)) : 0

        for (idx, card) in visible.enumerated() {
            let r = idx / cols
            let c = idx % cols
            card.frame = CGRect(
                x: padX + CGFloat(c) * (cardW + actualGap),
                y: topPad + CGFloat(r) * (cardH + gap),
                width: cardW, height: cardH)
        }
        let rows = (visible.count + cols - 1) / cols
        let totalH = topPad + CGFloat(rows) * cardH + CGFloat(max(0, rows - 1)) * gap + bottomClearance + 24
        docView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, totalH))
    }
}

// MARK: - Pure AppKit History View ("收藏 -> 历史")

@MainActor
final class AppKitHistoryView: FlippedView {
    private let store: AppStore
    private var source: SourceConnection?
    private let scrollState: QQCollectionScrollState
    var onOpenSimilar: ((SourceTrack) -> Void)?

    private let pageView = AppKitPlaylistPageView()
    private let trackList = AppKitVirtualTrackListView()
    private let emptyView = AppKitEmptyStateView()
    private let spinner = NSProgressIndicator()
    private var query = ""
    private var playableOnly = false
    private var isActive = true
    private let followRequest = UUID()
    private var observation: ObservationSubscription?
    nonisolated(unsafe) private var coverResolveTask: Task<Void, Never>?
    private var attemptedCoverSourceID = ""
    private var attemptedCoverTrackIDs = Set<String>()

    init(store: AppStore, source: SourceConnection?, scrollState: QQCollectionScrollState, toolbarClearance: CGFloat) {
        self.store = store
        self.source = source
        self.scrollState = scrollState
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

        let sysIcon = AppKitLayerButton()
        sysIcon.symbolName = "clock.fill"
        sysIcon.symbolPointSize = 14
        sysIcon.foregroundColorProvider = { .secondaryLabelColor }
        sysIcon.toolTip = "系统列表无需再次收藏"
        pageView.actionBar.setFavoriteControl(sysIcon)

        pageView.actionBar.onPlay = { [weak self] in
            guard let self else { return }
            let tracks = self.store.historyList(sourceID: self.source?.id).playableTracks
            if let first = tracks.first {
                Task { await self.store.player.play(first, inQueue: tracks) }
            }
        }
        pageView.actionBar.onQueryChanged = { [weak self] q in self?.query = q; self?.syncUI() }
        pageView.actionBar.onPlayableOnlyChanged = { [weak self] f in self?.playableOnly = f; self?.syncUI() }
        trackList.onFindSimilar = { [weak self] track in self?.onOpenSimilar?(track) }

        observation = ObservationSubscription { [weak self] in self?.syncUI() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        coverResolveTask?.cancel()
    }

    func setActive(_ active: Bool) {
        isActive = active
        scrollState.isActive = active
        syncUI()
    }

    func setSource(_ source: SourceConnection?) {
        if self.source?.id != source?.id {
            coverResolveTask?.cancel()
            coverResolveTask = nil
            attemptedCoverSourceID = source?.id ?? ""
            attemptedCoverTrackIDs.removeAll()
        }
        self.source = source
        syncUI()
    }

    func setToolbarClearance(_ clearance: CGFloat) { pageView.setToolbarClearance(clearance) }

    private func resolveMissingCoversIfNeeded(rows: [HistoryTrackRow]) {
        guard isActive, let sid = source?.id, !sid.isEmpty else { return }
        if attemptedCoverSourceID != sid {
            coverResolveTask?.cancel()
            coverResolveTask = nil
            attemptedCoverSourceID = sid
            attemptedCoverTrackIDs.removeAll()
        }
        var missing: [String] = []
        var seen = Set<String>()
        for row in rows {
            guard let tid = row.qqTrackID, !tid.isEmpty, row.coverID == nil else { continue }
            guard !attemptedCoverTrackIDs.contains(tid), seen.insert(tid).inserted else { continue }
            missing.append(tid)
        }
        guard !missing.isEmpty else { return }
        attemptedCoverTrackIDs.formUnion(missing)

        let api = store.api
        let previous = coverResolveTask
        coverResolveTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            var index = 0
            while index < missing.count {
                guard !Task.isCancelled else { return }
                let batchSize = index == 0 ? 24 : 48
                let slice = Array(missing[index..<min(missing.count, index + batchSize)])
                index += slice.count

                let resolved: [String: String] = await withTaskGroup(of: (String, String)?.self) { group in
                    var map: [String: String] = [:]
                    var cursor = 0
                    let concurrency = 6
                    while cursor < min(concurrency, slice.count) {
                        let tid = slice[cursor]
                        cursor += 1
                        group.addTask {
                            guard !Task.isCancelled,
                                  let st = try? await api.sourceTrack(id: sid, resourceID: tid),
                                  let cid = st.coverID, !cid.isEmpty
                            else { return nil }
                            return (tid, cid)
                        }
                    }
                    for await pair in group {
                        if let (tid, cid) = pair { map[tid] = cid }
                        if !Task.isCancelled, cursor < slice.count {
                            let tid = slice[cursor]
                            cursor += 1
                            group.addTask {
                                guard !Task.isCancelled,
                                      let st = try? await api.sourceTrack(id: sid, resourceID: tid),
                                      let cid = st.coverID, !cid.isEmpty
                                else { return nil }
                                return (tid, cid)
                            }
                        }
                    }
                    return map
                }
                guard !Task.isCancelled else { return }
                if !resolved.isEmpty {
                    await MainActor.run { [weak self] in
                        guard let self, self.source?.id == sid else { return }
                        self.store.rememberTrackCoverIDs(resolved, sourceID: sid)
                        self.syncUI()
                    }
                }
            }
        }
    }

    private func syncUI() {
        let list = store.historyList(sourceID: source?.id)
        let rows = list.rows
        let firstCover = rows.first(where: { $0.coverID?.isEmpty == false })?.coverID
        let info = PlaylistPageInfo(
            title: "听歌历史", background: .standard,
            trackCoverID: firstCover,
            owner: store.user?.displayName,
            description: "最近播放过的歌曲，按播放时间排列。", trackCount: Int64(rows.count),
            coverTrackID: rows.first(where: { $0.qqTrackID != nil })?.qqTrackID)
        pageView.configure(sourceID: source?.id ?? "", info: info, store: store, isActive: isActive)
        pageView.actionBar.configure(
            searchPrompt: "搜索听歌历史", canPlay: !list.playableTracks.isEmpty,
            playableOnly: playableOnly,
            onRefresh: { [weak self] in Task { await self?.store.refresh() } })

        if rows.isEmpty {
            trackList.isHidden = true
            if store.isLoading && store.lastSync == nil {
                emptyView.isHidden = true; spinner.startAnimation(nil)
            } else {
                spinner.stopAnimation(nil); emptyView.isHidden = false
                emptyView.configure(symbol: "clock", title: "还没有听歌记录", detail: "播放歌曲后，这里会显示你的听歌记录。", buttonTitle: nil)
            }
        } else {
            spinner.stopAnimation(nil)
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let filtered = rows.filter { row in
                let t = row.sourceTrack
                return (!playableOnly || t.isPlayable)
                    && (term.isEmpty || ([t.title, t.album] + t.artists).contains { $0.localizedStandardContains(term) })
            }
            if filtered.isEmpty {
                trackList.isHidden = true; emptyView.isHidden = false
                emptyView.configure(symbol: "magnifyingglass", title: "没有匹配的歌曲", detail: "", buttonTitle: nil)
            } else {
                emptyView.isHidden = true; trackList.isHidden = false
                let filteredList = HistoryListData(rows: filtered)
                let currentID = store.player.currentTrack?.id
                let currentRow = filtered.firstIndex { $0.track != nil && $0.track?.id == currentID }
                trackList.onPlay = { [weak self] idx in
                    guard let self, filtered.indices.contains(idx), let track = filtered[idx].track else { return }
                    Task { await self.store.player.play(track) }
                }
                trackList.update(.init(
                    tracks: filteredList.sourceTracks, source: source, paginationOffset: filtered.count,
                    store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                    loadingRow: store.player.isLoading ? currentRow : nil,
                    followingPlayback: false, followRequest: followRequest,
                    scrollState: scrollState, isActive: isActive, history: filtered))
                resolveMissingCoversIfNeeded(rows: filtered)
            }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        pageView.frame = bounds
        let cb = pageView.contentContainer.bounds
        trackList.frame = cb
        emptyView.frame = cb
        spinner.frame = CGRect(x: cb.midX - 16, y: cb.midY - 16, width: 32, height: 32)
    }
}

// MARK: - Pure AppKit Favorites Tab Controller

@MainActor
final class AppKitFavoritesViewController: NSViewController {
    private let store: AppStore
    var onManageSources: () -> Void

    private let rootView = FlippedView()
    private var songsView: AppKitQQSourcePlaylistView?
    private var playlistsGridView: AppKitQQPlaylistsGridView?
    private var playlistDetailView: AppKitQQSourcePlaylistView?
    private var historyView: AppKitHistoryView?
    private let emptySourceView = AppKitEmptyStateView()
    private let fallbackHistoryScroll = QQCollectionScrollState()

    private var lastCollectionsID: ObjectIdentifier?
    private var lastSelectedPlaylistID: String?
    private var isActive = false
    private var toolbarClearance: CGFloat = 52
    private var fallbackSection: FavoritesSection = .songs
    private var observation: ObservationSubscription?
    private var sheetController: NSViewController?

    init(store: AppStore, onManageSources: @escaping () -> Void) {
        self.store = store
        self.onManageSources = onManageSources
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootView
        rootView.wantsLayer = true
        emptySourceView.configure(
            symbol: "music.note.house", title: "连接音乐账号以查看收藏",
            detail: "请在「我的」中登录 QQ 音乐后查看你的喜欢歌曲与收藏歌单。",
            buttonTitle: "管理音乐账号", prominent: true) { [weak self] in self?.onManageSources() }
        emptySourceView.isHidden = true
        rootView.addSubview(emptySourceView)

        observation = ObservationSubscription { [weak self] in self?.syncAll() }
    }

    func setActive(_ active: Bool) {
        isActive = active
        syncAll()
    }

    func setFallbackSection(_ section: FavoritesSection) {
        fallbackSection = section
        syncAll()
    }

    func setToolbarClearance(_ clearance: CGFloat) {
        toolbarClearance = clearance
        songsView?.setToolbarClearance(clearance)
        playlistsGridView?.setToolbarClearance(clearance)
        playlistDetailView?.setToolbarClearance(clearance)
        historyView?.setToolbarClearance(clearance)
    }

    private func presentSimilarSheet(source: SourceConnection, track: SourceTrack) {
        guard let window = view.window else { return }
        let vc = AppKitSimilarSongsViewController(store: store, source: source, track: track)
        let sheetWin = NSWindow(contentViewController: vc)
        sheetWin.styleMask = [.titled, .closable, .resizable]
        sheetWin.setContentSize(NSSize(width: 720, height: 500))
        vc.onClose = { [weak window, weak sheetWin] in
            if let sheetWin { window?.endSheet(sheetWin) }
        }
        sheetController = vc
        window.beginSheet(sheetWin) { [weak self] _ in self?.sheetController = nil }
    }

    private func syncAll() {
        let collections = store.qqCollections
        let colID = collections.map(ObjectIdentifier.init)
        if colID != lastCollectionsID {
            lastCollectionsID = colID
            lastSelectedPlaylistID = nil
            songsView?.removeFromSuperview(); songsView = nil
            playlistsGridView?.removeFromSuperview(); playlistsGridView = nil
            playlistDetailView?.removeFromSuperview(); playlistDetailView = nil
            historyView?.removeFromSuperview(); historyView = nil

            if let collections {
                let sv = AppKitQQSourcePlaylistView(
                    store: store, source: collections.source, state: collections.songs,
                    toolbarClearance: toolbarClearance,
                    bottomClearance: AppKitFloatingNavigationBar.totalBottomClearance,
                    onManageSources: onManageSources)
                sv.onOpenSimilar = { [weak self] t in self?.presentSimilarSheet(source: collections.source, track: t) }
                rootView.addSubview(sv)
                songsView = sv

                let gv = AppKitQQPlaylistsGridView(
                    store: store, source: collections.source, state: collections.playlists,
                    toolbarClearance: toolbarClearance,
                    bottomClearance: AppKitFloatingNavigationBar.totalBottomClearance,
                    onManageSources: onManageSources)
                gv.onOpenPlaylist = { [weak collections] summary in
                    collections?.openPlaylist(summary)
                }
                rootView.addSubview(gv)
                playlistsGridView = gv

                let hv = AppKitHistoryView(
                    store: store, source: collections.source, scrollState: collections.historyScroll,
                    toolbarClearance: toolbarClearance)
                hv.onOpenSimilar = { [weak self] t in self?.presentSimilarSheet(source: collections.source, track: t) }
                rootView.addSubview(hv)
                historyView = hv
            }
        }

        guard let collections else {
            emptySourceView.isHidden = fallbackSection == .history
            if fallbackSection == .history {
                if historyView == nil {
                    let hv = AppKitHistoryView(
                        store: store, source: nil, scrollState: fallbackHistoryScroll, toolbarClearance: toolbarClearance)
                    rootView.addSubview(hv)
                    historyView = hv
                }
                historyView?.isHidden = false
                historyView?.setActive(isActive)
            } else {
                historyView?.isHidden = true
            }
            viewDidLayout()
            return
        }

        emptySourceView.isHidden = true
        let section = collections.section
        let selectedPlaylist = collections.selectedPlaylist

        if selectedPlaylist?.id != lastSelectedPlaylistID {
            lastSelectedPlaylistID = selectedPlaylist?.id
            playlistDetailView?.removeFromSuperview()
            playlistDetailView = nil
            if let summary = selectedPlaylist, let detailState = collections.details[summary.id] {
                let info = PlaylistPageInfo(
                    title: summary.name, coverID: summary.coverID,
                    description: summary.description, trackCount: summary.trackCount > 0 ? summary.trackCount : nil)
                let dv = AppKitQQSourcePlaylistView(
                    store: store, source: collections.source, state: detailState,
                    initialInfo: info, toolbarClearance: toolbarClearance,
                    bottomClearance: AppKitFloatingNavigationBar.totalBottomClearance,
                    onManageSources: onManageSources)
                dv.onOpenSimilar = { [weak self] t in self?.presentSimilarSheet(source: collections.source, track: t) }
                rootView.addSubview(dv)
                playlistDetailView = dv
            }
        }

        let showSongs = section == .songs
        let showPlaylistsGrid = section == .playlists && selectedPlaylist == nil
        let showPlaylistDetail = section == .playlists && selectedPlaylist != nil
        let showHistory = section == .history

        songsView?.isHidden = !showSongs
        songsView?.setActive(isActive && showSongs)
        playlistsGridView?.isHidden = !showPlaylistsGrid
        playlistsGridView?.setActive(isActive && showPlaylistsGrid)
        playlistDetailView?.isHidden = !showPlaylistDetail
        playlistDetailView?.setActive(isActive && showPlaylistDetail)
        historyView?.isHidden = !showHistory
        historyView?.setActive(isActive && showHistory)

        viewDidLayout()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let b = rootView.bounds
        emptySourceView.frame = b
        songsView?.frame = b
        playlistsGridView?.frame = b
        playlistDetailView?.frame = b
        historyView?.frame = b
    }
}

// MARK: - Pure AppKit Favorites Search Popover

@MainActor
final class AppKitFavoritesSearchViewController: NSViewController, NSTextFieldDelegate {
    private let store: AppStore
    private let collection: QQCollectionState
    private let sourceID: String
    var onOpenPlaylist: ((QQPlaylistSummary) -> Void)?
    var onDismiss: (() -> Void)?

    private let rootView = FlippedView()
    private let searchField = NSTextField()
    private let scrollView = NSScrollView()
    private let docView = FlippedView()
    private var rowViews: [NSView] = []

    init(store: AppStore, collection: QQCollectionState, sourceID: String) {
        self.store = store
        self.collection = collection
        self.sourceID = sourceID
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        view = rootView
        rootView.frame = CGRect(x: 0, y: 0, width: 360, height: 420)
        searchField.bezelStyle = .roundedBezel
        searchField.placeholderString = "筛选收藏的歌单"
        searchField.delegate = self
        rootView.addSubview(searchField)

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.contentView = AppKitFlippedClipView()
        scrollView.documentView = docView
        rootView.addSubview(scrollView)
        rebuild()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(searchField)
    }

    func controlTextDidChange(_ obj: Notification) { rebuild() }

    private func rebuild() {
        for v in rowViews { v.removeFromSuperview() }
        rowViews.removeAll()
        let term = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = collection.playlists.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
        for item in matches {
            let btn = AppKitLayerButton()
            btn.title = item.name
            btn.symbolName = "music.note.list"
            btn.foregroundColorProvider = { .labelColor }
            btn.onTap = { [weak self] in self?.onOpenPlaylist?(item); self?.onDismiss?() }
            docView.addSubview(btn)
            rowViews.append(btn)
        }
        viewDidLayout()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let w = rootView.bounds.width
        let h = rootView.bounds.height
        searchField.frame = CGRect(x: 12, y: 12, width: w - 24, height: 26)
        scrollView.frame = CGRect(x: 8, y: 46, width: w - 16, height: max(0, h - 54))
        var y: CGFloat = 0
        for row in rowViews {
            row.frame = CGRect(x: 0, y: y, width: scrollView.bounds.width, height: 36)
            y += 40
        }
        docView.frame = CGRect(x: 0, y: 0, width: scrollView.bounds.width, height: max(scrollView.bounds.height, y))
    }
}
