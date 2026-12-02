import MusicCore
import SwiftUI

private enum DiscoveryDestination: Identifiable {
    case album(String)
    case artist(String)
    var id: String {
        switch self {
        case .album(let id): "album:" + id
        case .artist(let id): "artist:" + id
        }
    }
}

struct DiscoveryHomeView: View {
    var onManageSources: () -> Void
    @Binding var page: DiscoveryPage?
    @Environment(AppStore.self) private var store
    private var sources: [SourceConnection] {
        store.sources.filter { $0.kind == "qq" && $0.enabled && $0.state == "active" }
    }
    private var source: SourceConnection? { sources.first { $0.ownerID == store.user?.id } }
    var body: some View {
        Group {
            if let source {
                DiscoveryWorkspace(source: source, onManageSources: onManageSources, page: $page)
                    .id("\(source.ownerID):\(source.id):\(source.version)")
            } else {
                VStack(spacing: 0) {
                    DiscoveryHeader(title: "发现", subtitle: "让好音乐，遇见此刻的你。")
                    SourceEmptyState(onManageSources: onManageSources)
                }
            }
        }
        .onChange(of: source.map { "\($0.ownerID):\($0.id):\($0.version)" }) { _, _ in page = nil }
    }
}

enum DiscoveryPage {
    case playlist(DiscoveryItem)
    case daily([SourceTrack])
    case chart(DiscoveryItem, returnToCharts: Bool = false)
    case charts

    var previous: DiscoveryPage? {
        if case .chart(_, returnToCharts: true) = self { return .charts }
        return nil
    }

    var transitionID: String {
        switch self {
        case .playlist(let item): "playlist:" + item.id
        case .daily: "daily"
        case .chart(let item, _): "chart:" + item.id
        case .charts: "charts"
        }
    }
}

private struct DiscoveryWorkspace: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var source: SourceConnection
    var onManageSources: () -> Void
    @Binding var page: DiscoveryPage?

    var body: some View {
        ZStack {
            // Keep recommendations and their scroll position mounted when opening a subpage.
            VStack(spacing: 0) {
                DiscoveryHeader(title: "发现", subtitle: "让好音乐，遇见此刻的你。")
                RecommendationContent(source: source,
                    onOpenPlaylist: { page = .playlist($0) },
                    onOpenDaily: { page = .daily($0) },
                    onDailyInvalidated: { if case .daily = page { page = nil } },
                    onOpenChart: { page = .chart($0) },
                    onOpenCharts: { page = .charts })
            }
            .opacity(page == nil ? 1 : 0)
            .allowsHitTesting(page == nil)
            .accessibilityHidden(page != nil)
            .environment(\.workspaceIsActive, workspaceIsActive && page == nil)

            if let page {
                ZStack {
                    switch page {
                    case .playlist(let item):
                        QQSourcePlaylistContent(source: source, playlistID: item.id, client: store.api,
                            info: PlaylistPageInfo(title: item.title, coverID: item.coverID, owner: item.subtitle),
                            onManageSources: onManageSources)
                            .id(item.id)
                    case .daily(let tracks):
                        DailyRecommendationContent(source: source, tracks: tracks)
                    case .chart(let chart, _):
                        ChartTracksView(source: source, chart: chart)
                            .id(chart.id)
                    case .charts:
                        ChartListView(source: source) { chart in
                            self.page = .chart(chart, returnToCharts: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    DefaultWorkspaceBackground()
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: page.transitionID)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom))
                .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .smooth(duration: 0.36), value: page != nil)
    }
}

struct DiscoveryBackButton: View {
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 16, weight: .medium))
                .frame(width: WindowControlMetrics.toolbarButtonSide,
                       height: WindowControlMetrics.toolbarButtonSide)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: WindowControlMetrics.toolbarButtonSide,
               height: WindowControlMetrics.toolbarButtonSide)
        .fixedSize()
        .contentShape(Circle())
        .modifier(DiscoveryBackButtonGlass())
        .help("返回发现")
        .accessibilityLabel("返回发现")
        .accessibilityIdentifier("discovery.playlist.back")
    }
}

private struct DiscoveryBackButtonGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

private struct DiscoveryHeader: View {
    @Environment(\.windowToolbarClearance) private var toolbarClearance
    var title: String
    var subtitle: String
    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.system(size: 32, weight: .bold, design: .rounded))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding(.horizontal, 32).padding(.top, max(28, toolbarClearance)).padding(.bottom, 22)
    }
}

private struct SourceEmptyState: View {
    var onManageSources: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label("连接音乐，开始探索", systemImage: "music.note.house")
        } description: {
            Text("请在「我的」中检查账户状态后重试。")
        } actions: {
            Button("管理音乐账号", action: onManageSources).buttonStyle(.borderedProminent)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Refresh only while this surface is visible. Sleeping tasks do no work between checks.
struct DiscoveryRefresh: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @Environment(\.scenePhase) private var scenePhase
    let source: SourceConnection
    let mode: DiscoveryMode
    let revision: Int
    var day: String = ""
    @Binding var failure: String?

    func body(content: Content) -> some View {
        let foreground = scenePhase == .active
        let key = workspaceIsActive ? "\(source.ownerID):\(source.id):\(source.version):\(day):\(revision):\(foreground)" : nil
        content.task(id: key) {
            guard workspaceIsActive else { return }
            if !foreground, mode != .hotwords, store.discoveryPage(from: source, mode: mode) != nil { return }
            var force = revision > 0
            while !Task.isCancelled {
                do {
                    try await store.refreshDiscovery(from: source, mode: mode, force: force)
                    try Task.checkCancellation()
                    failure = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    if store.discoveryPage(from: source, mode: mode) == nil { failure = error.localizedDescription }
                }
                guard foreground, mode != .daily else { return }
                force = false
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
    }
}

struct DiscoveryLoadingIndicator: View {
    @State private var visible = false

    var body: some View {
        ProgressView().opacity(visible ? 1 : 0)
            .task {
                do { try await Task.sleep(for: .milliseconds(150)); visible = true } catch {}
            }
    }
}

private struct AdaptiveGridLayout: Layout {
    var minimumItemWidth: CGFloat
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = max(minimumItemWidth, proposal.width ?? minimumItemWidth)
        let columns = max(1, Int(((width + spacing) / (minimumItemWidth + spacing)).rounded(.down)))
        let itemWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        var totalHeight: CGFloat = 0
        var rowHeight: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(ProposedViewSize(width: itemWidth, height: nil))
            rowHeight = max(rowHeight, size.height)
            let isRowEnd = (index % columns == columns - 1) || (index == subviews.count - 1)
            if isRowEnd {
                if totalHeight > 0 { totalHeight += spacing }
                totalHeight += rowHeight
                rowHeight = 0
            }
        }
        return CGSize(width: width, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let width = max(minimumItemWidth, bounds.width)
        let columns = max(1, Int(((width + spacing) / (minimumItemWidth + spacing)).rounded(.down)))
        let itemWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        var y = bounds.minY
        var rowStart = 0
        while rowStart < subviews.count {
            let rowEnd = min(rowStart + columns, subviews.count)
            var rowHeight: CGFloat = 0
            for idx in rowStart..<rowEnd {
                rowHeight = max(rowHeight, subviews[idx].sizeThatFits(ProposedViewSize(width: itemWidth, height: nil)).height)
            }
            for idx in rowStart..<rowEnd {
                let col = idx - rowStart
                let x = bounds.minX + CGFloat(col) * (itemWidth + spacing)
                subviews[idx].place(
                    at: CGPoint(x: x, y: y),
                    proposal: ProposedViewSize(width: itemWidth, height: rowHeight))
            }
            y += rowHeight + spacing
            rowStart = rowEnd
        }
    }
}

private struct RecommendationContent: View {
    @Environment(AppStore.self) private var store
    var source: SourceConnection
    var onOpenPlaylist: (DiscoveryItem) -> Void
    var onOpenDaily: ([SourceTrack]) -> Void
    var onDailyInvalidated: () -> Void
    var onOpenChart: (DiscoveryItem) -> Void
    var onOpenCharts: () -> Void
    private var data: SourceDiscovery? { store.discoveryPage(from: source, mode: .recommendations) }
    @State private var failure: String?
    @State private var destination: DiscoveryDestination?
    @State private var revision = 0

    var body: some View {
        ScrollView {
            // Keep all 5 home sections non-lazy (<= 12 items each) and omit per-frame ScrollPosition
            // bindings so vertical scrolling stays purely in AppKit/CoreAnimation with zero SwiftUI
            // LazySubviewPlacements or NSHostingView.layout() passes per scroll frame.
            VStack(alignment: .leading, spacing: 28) {
                HStack(alignment: .top, spacing: DiscoveryCardMetrics.spacing) {
                    PersonalRecommendationSection(source: source, mode: .guessLike)
                    PersonalRecommendationSection(source: source, mode: .daily,
                        onOpenDaily: onOpenDaily, onDailyInvalidated: onDailyInvalidated)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                PersonalizedPlaylistSection(source: source, onOpenPlaylist: onOpenPlaylist)
                if let data {
                    if !data.charts.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("排行榜").font(.title2.bold())
                                Spacer()
                                Button("查看全部", systemImage: "chevron.right") { onOpenCharts() }.buttonStyle(
                                    .plain
                                ).foregroundStyle(Color(nsColor: .controlAccentColor))
                            }
                            AdaptiveGridLayout(minimumItemWidth: 260, spacing: 16) {
                                ForEach(Array(data.charts.prefix(6))) { chart in
                                    ChartCard(source: source, chart: chart) { onOpenChart(chart) }
                                }
                            }
                        }
                    }
                    if !data.albums.isEmpty {
                        section("新碟上架", caption: "新的作品，新的循环") {
                            ScrollView(.horizontal) {
                                HStack(alignment: .top, spacing: DiscoveryCardMetrics.spacing) {
                                    ForEach(data.albums) { album in
                                        DiscoveryCard(
                                            source: source, title: album.name ?? album.title ?? "专辑",
                                            subtitle: album.artist ?? "", coverID: album.coverID
                                        ) {
                                            destination = .album(album.id)
                                        }
                                    }
                                }.padding(.bottom, 6)
                            }
                            .frame(height: DiscoveryCardMetrics.height + 6)
                            .scrollIndicators(.hidden)
                        }
                    }
                    if !data.tracks.isEmpty {
                        section("新歌速递", caption: "从这一首，开始听") {
                            VStack(spacing: 0) {
                                ForEach(data.tracks) { track in
                                    SourceTrackRow(track: track, source: source)
                                    if track.id != data.tracks.last?.id { Divider().padding(.leading, 82) }
                                }
                            }.background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
                } else if let failure {
                    DiscoveryFailure(message: failure) { revision += 1 }
                } else {
                    DiscoveryLoadingIndicator().frame(maxWidth: .infinity).padding(24)
                }
            }.padding(.horizontal, 32).padding(.bottom, 104)
        }
        .modifier(DiscoveryRefresh(source: source, mode: .recommendations, revision: revision, failure: $failure))
        .sheet(item: $destination) { DiscoverySheet(source: source, destination: $0) }
    }

    private func section<Content: View>(_ title: String, caption: String, @ViewBuilder content: () -> Content)
        -> some View
    {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(title).font(.title2.bold())
                Text(caption).font(.callout).foregroundStyle(.secondary)
            }
            content()
        }
    }
}

/// Account recommendations have their own cache and failure state; public charts stay independent.
private struct PersonalizedPlaylistSection: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    let source: SourceConnection
    var onOpenPlaylist: (DiscoveryItem) -> Void
    @State private var failure: String?
    @State private var pagingFailure: String?
    @State private var loadingMore = false
    @State private var changingBatch = false
    @State private var scrollPosition = ScrollPosition(edge: .leading)
    private var page: SourceDiscovery? { store.discoveryPage(from: source, mode: .personalizedPlaylists) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("为你推荐").font(.title2.bold())
                Spacer()
                Button("换一批", systemImage: "arrow.clockwise") { changeBatch() }
                    .buttonStyle(.plain).foregroundStyle(Color(nsColor: .controlAccentColor))
                    .disabled(changingBatch || loadingMore)
                    .accessibilityIdentifier("discovery.personalized.batch")
            }
            if let page {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: DiscoveryCardMetrics.spacing) {
                        ForEach(page.playlists) { item in
                            DiscoveryCard(source: source, title: item.title, subtitle: item.subtitle, coverID: item.coverID) {
                                onOpenPlaylist(item)
                            }
                        }
                        if page.hasMore {
                            Button("加载更多", systemImage: "chevron.right") { loadMore() }
                                .buttonStyle(.plain).disabled(loadingMore || changingBatch)
                                .frame(width: 80, height: DiscoveryCardMetrics.coverSize)
                                .accessibilityIdentifier("discovery.personalized.more")
                        }
                    }.padding(.bottom, 6)
                }
                .frame(height: DiscoveryCardMetrics.height + 6)
                .scrollIndicators(.hidden)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentOffset.x > 24
                        && geometry.contentSize.width - geometry.contentOffset.x - geometry.containerSize.width < 300
                } action: { _, nearEnd in
                    if nearEnd { loadMore() }
                }
            } else if let failure {
                DiscoveryFailure(message: failure) { changeBatch() }
            } else {
                DiscoveryLoadingIndicator().frame(maxWidth: .infinity, minHeight: DiscoveryCardMetrics.height)
            }
            if let pagingFailure {
                Text(pagingFailure).font(.caption).foregroundStyle(.secondary)
            }
        }
        .modifier(DiscoveryRefresh(source: source, mode: .personalizedPlaylists, revision: 0, failure: $failure))
    }

    private func changeBatch() {
        guard !changingBatch, !loadingMore, workspaceIsActive else { return }
        changingBatch = true
        Task { @MainActor in
            defer { changingBatch = false }
            do {
                try await store.refreshDiscovery(from: source, mode: .personalizedPlaylists, force: true)
                failure = nil
                pagingFailure = nil
                scrollPosition.scrollTo(edge: .leading)
            } catch {
                if page == nil { failure = error.localizedDescription }
                else { pagingFailure = "暂时无法换批，已保留当前推荐。" }
            }
        }
    }

    private func loadMore() {
        guard !loadingMore, !changingBatch, page?.hasMore == true, workspaceIsActive else { return }
        loadingMore = true
        Task { @MainActor in
            defer { loadingMore = false }
            do {
                try await store.loadMoreRecommendedPlaylists(from: source)
                pagingFailure = nil
            } catch {
                pagingFailure = "暂时无法加载更多，可以稍后重试。"
            }
        }
    }
}

private struct DiscoveryCard: View {
    var source: SourceConnection
    var title: String
    var subtitle: String
    var coverID: String?
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                SourceCover(sourceID: source.id, coverID: coverID, size: DiscoveryCardMetrics.coverSize)
                    .overlay {
                        RoundedRectangle(cornerRadius: max(7, DiscoveryCardMetrics.coverSize * 0.07))
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.75)
                    }
                Text(title).font(.callout.weight(.semibold)).lineLimit(2).frame(height: 36, alignment: .top)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.frame(width: DiscoveryCardMetrics.coverSize, height: DiscoveryCardMetrics.height, alignment: .topLeading)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

private struct ChartCard: View {
    var source: SourceConnection
    var chart: DiscoveryItem
    var action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                SourceCover(sourceID: source.id, coverID: chart.coverID, size: 72)
                VStack(alignment: .leading, spacing: 7) {
                    Text(chart.title).font(.headline).lineLimit(1)
                    Text("\(chart.trackCount ?? 0) 首 · \(chart.subtitle)").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }.padding(14).background(.background.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
                .contentShape(RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain)
    }
}

private struct DiscoverySheet: View {
    var source: SourceConnection
    var destination: DiscoveryDestination
    var body: some View {
        switch destination {
        case .album(let id): SourceDetailView(source: source, selection: .album(id))
        case .artist(let id): SourceDetailView(source: source, selection: .artist(id))
        }
    }
}

private struct ChartListView: View {
    @Environment(AppStore.self) private var store
    var source: SourceConnection
    var onSelect: (DiscoveryItem) -> Void
    private var page: SourceDiscovery? { store.discoveryPage(from: source, mode: .recommendations) }
    @State private var error: String?
    @State private var revision = 0
    var body: some View {
        VStack(spacing: 0) {
            DiscoveryHeader(title: "排行榜", subtitle: "热度风向，此刻正在流行。")
            if page == nil, let error {
                DiscoveryFailure(message: error) { revision += 1 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 16)], spacing: 16) {
                        ForEach(page?.charts ?? []) { chart in
                            ChartCard(source: source, chart: chart) { onSelect(chart) }
                        }
                    }
                    .padding(.horizontal, 28).padding(.top, 8).padding(.bottom, 108)
                }
                .overlay { if page == nil && error == nil { DiscoveryLoadingIndicator() } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(DiscoveryRefresh(source: source, mode: .recommendations, revision: revision, failure: $error))
    }
}

private struct ChartTracksView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    var source: SourceConnection
    var chart: DiscoveryItem
    @State private var tracks: [SourceTrack] = []
    @State private var offset = 0
    @State private var hasMore = false
    @State private var loading = false
    @State private var failure: String?
    @State private var preparing = false
    @State private var query = ""
    @State private var playableOnly = false
    @State private var scroll = QQCollectionScrollState()
    @State private var followRequest = UUID()
    @State private var similarTrack: SourceTrack?

    private var isFiltering: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || playableOnly
    }

    private var pageInfo: PlaylistPageInfo {
        let period = chart.period?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = chart.subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = (period?.isEmpty == false ? period : nil) ?? (subtitle.isEmpty ? nil : subtitle)
        let description = (period?.isEmpty == false && !subtitle.isEmpty && subtitle != period) ? subtitle : nil
        let count: Int64? = chart.trackCount ?? ((!hasMore && !tracks.isEmpty) ? Int64(tracks.count) : nil)
        let firstTrackCover = tracks.first?.coverID.flatMap { $0.isEmpty ? nil : $0 }
            ?? tracks.first(where: { $0.coverID?.isEmpty == false })?.coverID
        return PlaylistPageInfo(
            title: chart.title,
            coverID: chart.coverID,
            backdropCoverID: firstTrackCover,
            usesCoverAsBackdrop: false,
            trackCoverID: firstTrackCover,
            owner: owner,
            description: description,
            trackCount: count
        )
    }

    var body: some View {
        PlaylistPage(sourceID: source.id, info: pageInfo) {
            PlaylistActionBar(
                query: $query, playableOnly: $playableOnly, searchPrompt: "搜索本榜单",
                canPlay: !preparing && tracks.contains(where: \.isPlayable),
                onPlay: { play(tracks) },
                onRefresh: { Task { await load(reset: true) } }
            ) {
                EmptyView()
            }
        } content: {
            trackContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: chart.id) { await load(reset: true) }
        .onAppear { scroll.isActive = workspaceIsActive }
        .onDisappear { scroll.isActive = false }
        .onChange(of: workspaceIsActive) { _, active in scroll.isActive = active }
        .sheet(item: $similarTrack) { QQSimilarSongsView(source: source, track: $0) }
    }

    @ViewBuilder
    private var trackContent: some View {
        if tracks.isEmpty && loading {
            ProgressView("正在读取榜单…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tracks.isEmpty, let failure {
            DiscoveryFailure(message: failure) { Task { await load(reset: true) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tracks.isEmpty {
            ContentUnavailableView("本期榜单暂无歌曲", systemImage: "music.note.list")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = tracks.filter { track in
                (!playableOnly || track.isPlayable) && (term.isEmpty
                    || ([track.title, track.album] + track.artists).contains { $0.localizedStandardContains(term) })
            }
            if visible.isEmpty {
                ContentUnavailableView("没有匹配的歌曲", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let current = store.player.currentTrack?.bindings
                    .first { $0.sourceConnectionID == source.id }?.sourceTrackID
                let currentRow = visible.firstIndex { $0.id == current }
                QQVirtualTrackList(
                    tracks: visible, source: source, paginationOffset: isFiltering ? visible.count : offset,
                    store: store, currentRow: currentRow, isPlaying: store.player.isPlaying,
                    loadingRow: store.player.isLoading ? currentRow : nil,
                    followingPlayback: false, followRequest: followRequest, scrollState: scroll,
                    isActive: workspaceIsActive,
                    onManualScroll: {},
                    onPlay: { index in
                        guard visible.indices.contains(index) else { return }
                        play(tracks, startingWith: visible[index].id)
                    },
                    onNearEnd: {
                        if hasMore && !loading && !isFiltering {
                            Task { await load(reset: false) }
                        }
                    },
                    onFindSimilar: { similarTrack = $0 }
                )
                .withPlaylistHeader
                .overlay(alignment: .bottom) {
                    if let failure {
                        HStack(spacing: 10) {
                            Text(failure).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            Button("重试") { Task { await load(reset: false) } }.buttonStyle(.link)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.bottom, 96)
                    } else if loading {
                        ProgressView().controlSize(.small).padding(.bottom, 96)
                    }
                }
            }
        }
    }

    private func play(_ all: [SourceTrack], startingWith id: String? = nil) {
        let queue = all.filter(\.isPlayable)
        guard !preparing, !queue.isEmpty else { return }
        let index = id.flatMap { id in queue.firstIndex { $0.id == id } } ?? 0
        preparing = true
        Task {
            defer { preparing = false }
            await store.playSourceTracks(queue, from: source, startingAt: index)
        }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        failure = nil
        defer { loading = false }
        do {
            let page = try await store.api.discoverSource(
                id: source.id, mode: .chart, chartID: chart.id, offset: reset ? 0 : offset, limit: 30)
            try Task.checkCancellation()
            if reset {
                var seen = Set<String>()
                tracks = page.tracks.filter { seen.insert($0.id).inserted }
            } else {
                let known = Set(tracks.map(\.id))
                tracks.append(contentsOf: page.tracks.filter { !known.contains($0.id) })
            }
            offset = page.offset + page.tracks.count
            hasMore = page.hasMore
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}

private struct DiscoveryFailure: View {
    var message: String
    var retry: () -> Void
    var body: some View {
        ContentUnavailableView {
            Label("暂时无法读取音乐", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            Button("重试", action: retry)
        }
    }
}

struct DiscoverySearchButton: View {
    var onManageSources: () -> Void
    @Environment(AppStore.self) private var store
    @State private var query = ""
    @State private var isExpanded = false
    @State private var searchRevision = 0
    @State private var destination: DiscoveryDestination?

    private var source: SourceConnection? {
        guard let userID = store.user?.id else { return nil }
        return store.sources.first {
            $0.kind == "qq" && $0.enabled && $0.state == "active" && $0.ownerID == userID
        }
    }

    var body: some View {
        ExpandingSearchControl(query: $query, isExpanded: $isExpanded,
            placeholder: "歌曲、歌手或专辑", identifier: "recommendations.search",
            onSubmit: { searchRevision += 1 }) {
            if let source {
                DiscoverySearchResults(source: source, query: query, searchRevision: searchRevision,
                    onSearch: { query = $0; searchRevision += 1 },
                    onOpen: { destination = $0; isExpanded = false },
                    onDismiss: { isExpanded = false })
                    .id("\(source.ownerID):\(source.id):\(source.version)").environment(store)
            } else {
                SourceEmptyState(onManageSources: { isExpanded = false; onManageSources() })
            }
        }
        .sheet(item: $destination) { destination in
            if let source { DiscoverySheet(source: source, destination: destination).environment(store) }
        }
    }
}

private struct DiscoverySearchResults: View {
    @Environment(AppStore.self) private var store
    var source: SourceConnection
    var query: String
    var searchRevision: Int
    var onSearch: (String) -> Void
    var onOpen: (DiscoveryDestination) -> Void
    var onDismiss: () -> Void
    @State private var submitted = ""
    private var hotwords: [String] { store.discoveryPage(from: source, mode: .hotwords)?.hotwords ?? [] }
    @State private var suggestions: [DiscoveryItem] = []
    @State private var catalog: SourceCatalog?
    @State private var loading = false
    @State private var suggesting = false
    @State private var failure: String?
    @State private var suggestionFailure: String?
    @State private var hotwordFailure: String?
    @State private var openingTrack = false
    @State private var hotwordRevision = 0
    @State private var resultTask: Task<Void, Never>?
    @State private var resultGeneration = UUID()
    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if text.isEmpty {
                    heading("大家都在搜")
                    if hotwords.isEmpty, let hotwordFailure {
                        Text(hotwordFailure).font(.caption).foregroundStyle(.secondary).padding(12)
                        Button("重新加载热搜") { hotwordRevision += 1 }.padding(.horizontal, 12)
                    }
                    ForEach(Array(hotwords.enumerated()), id: \.offset) { index, word in
                        Button { onSearch(word) } label: {
                            HStack(spacing: 12) {
                                Text(String(format: "%02d", index + 1)).monospacedDigit()
                                    .foregroundStyle(index < 3 ? Color.accentColor : Color.secondary)
                                Text(word).lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.left").foregroundStyle(.tertiary)
                            }.padding(.horizontal, 14).padding(.vertical, 10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if hotwords.isEmpty && hotwordFailure == nil { loadingRow("正在读取热搜…") }
                } else if submitted == text {
                    heading("歌曲结果")
                    if loading { loadingRow("正在搜索…") }
                    if let failure {
                        Text(failure).font(.caption).foregroundStyle(.secondary).padding(12)
                        Button("重试") { search(offset: 0) }.padding(.horizontal, 12)
                    }
                    if let catalog {
                        if catalog.tracks.isEmpty {
                            Text("未找到相关歌曲").foregroundStyle(.secondary).padding(14)
                        }
                        ForEach(catalog.tracks) { track in
                            Button { play(track) } label: {
                                resultRow(title: track.title, subtitle: track.artists.joined(separator: " / "),
                                    coverID: track.coverID, symbol: "play.fill")
                            }.buttonStyle(.plain)
                                .disabled(openingTrack || !track.isPlayable)
                                .opacity(track.isPlayable ? 1 : 0.6)
                                .accessibilityIdentifier("search.result." + track.id)
                        }
                        HStack {
                            if catalog.offset > 0 {
                                Button("上一页") { search(offset: max(0, Int(catalog.offset) - 30)) }
                            }
                            Spacer()
                            if catalog.hasMore { Button("下一页") { search(offset: Int(catalog.offset) + 30) } }
                        }.padding(12).disabled(loading)
                    }
                } else {
                    heading("搜索建议")
                    if suggesting { loadingRow("正在获取建议…") }
                    if let suggestionFailure {
                        Text(suggestionFailure).font(.caption).foregroundStyle(.secondary).padding(12)
                    }
                    ForEach(suggestions, id: \.identity) { item in
                        Button { open(item) } label: {
                            resultRow(title: item.title, subtitle: item.subtitle, coverID: item.coverID,
                                symbol: item.kind == "track" ? "play.fill" : "chevron.right")
                        }.buttonStyle(.plain).disabled(openingTrack)
                            .accessibilityIdentifier("search.suggestion." + item.identity)
                    }
                    Button { onSearch(text) } label: {
                        Label("搜索“\(text)”", systemImage: "magnifyingglass")
                            .lineLimit(1).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                }
            }.padding(.vertical, 10)
        }
        .modifier(DiscoveryRefresh(source: source, mode: .hotwords, revision: hotwordRevision, failure: $hotwordFailure))
        .task(id: text) {
            suggestions = []
            suggestionFailure = nil
            suggesting = false
            guard !text.isEmpty else { return }
            suggesting = true
            do {
                try await Task.sleep(for: .milliseconds(300))
                let page = try await store.api.discoverSource(id: source.id, mode: .suggestions, query: text)
                try Task.checkCancellation()
                suggestions = page.suggestions
                suggesting = false
            } catch {
                if !Task.isCancelled { suggestionFailure = error.localizedDescription; suggesting = false }
            }
        }
        .onChange(of: searchRevision, initial: true) { _, revision in
            guard revision > 0, !text.isEmpty else { return }
            submitted = text
            search(offset: 0)
        }
        .onDisappear { resultTask?.cancel(); resultTask = nil }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 14).padding(.vertical, 6)
    }

    private func loadingRow(_ title: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(title).font(.caption).foregroundStyle(.secondary) }
            .padding(14)
    }

    private func resultRow(title: String, subtitle: String, coverID: String?, symbol: String) -> some View {
        HStack(spacing: 10) {
            SourceCover(sourceID: source.id, coverID: coverID, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 14).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func search(offset: Int) {
        resultTask?.cancel()
        let generation = UUID()
        resultGeneration = generation
        let requested = submitted
        loading = true
        failure = nil
        catalog = nil
        resultTask = Task {
            defer { if resultGeneration == generation { loading = false } }
            do {
                let result = try await store.api.searchSource(id: source.id, query: requested, offset: offset, limit: 30)
                try Task.checkCancellation()
                guard generation == resultGeneration, requested == submitted, requested == text else { return }
                catalog = result
            } catch {
                if !Task.isCancelled, generation == resultGeneration { failure = error.localizedDescription }
            }
        }
    }

    private func play(_ track: SourceTrack) {
        guard track.isPlayable, !openingTrack else { return }
        openingTrack = true
        Task {
            defer { openingTrack = false }
            await store.importTrack(track, from: source, play: true)
            onDismiss()
        }
    }

    private func open(_ item: DiscoveryItem) {
        switch item.kind {
        case "album": onOpen(.album(item.id))
        case "artist": onOpen(.artist(item.id))
        case "track":
            guard !openingTrack else { return }
            openingTrack = true
            Task {
                defer { openingTrack = false }
                let userID = store.user?.id
                do {
                    let track = try await store.api.sourceTrack(id: source.id, resourceID: item.id)
                    guard store.user?.id == userID, !Task.isCancelled else { return }
                    await store.importTrack(track, from: source, play: true)
                    onDismiss()
                } catch { if store.user?.id == userID { store.error = error.localizedDescription } }
            }
        default: break
        }
    }
}
