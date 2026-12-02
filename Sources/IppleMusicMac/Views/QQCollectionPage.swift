import MusicCore
import SwiftUI

struct QQCollectionPage: View {
    @Environment(\.windowToolbarClearance) private var toolbarClearance
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @State private var pageAppeared = false
    @Environment(AppStore.self) private var store
    var source: SourceConnection
    var state: QQCollectionState
    private var kind: QQLibraryKind { state.kind }
    private var playlistID: String? { state.playlistID }
    var onManageSources: () -> Void
    var bottomOverlayClearance: CGFloat = 0
    var playlist: QQPlaylistSummary? = nil
    var initialInfo: PlaylistPageInfo? = nil
    var onOpenPlaylist: ((QQPlaylistSummary) -> Void)? = nil
    @State private var gridRestoreTarget: CGFloat?
    @State private var similarTrack: SourceTrack?
    @State private var query = ""
    @State private var playableOnly = false
    @State private var filteredScroll = QQCollectionScrollState()

    private var isFiltering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || playableOnly }
    private var filteredIndices: [Int] {
        let indices = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? Array(state.tracks.indices) : state.matchingTrackIndices(query)
        return playableOnly ? indices.filter { state.tracks[$0].isPlayable } : indices
    }

    private var currentRow: Int? {
        store.player.currentSourceRow(in: state.tracks, sourceID: source.id, kind: kind, playlistID: playlistID)
    }
    private var hasCurrentTrack: Bool {
        store.player.currentTrack?.bindings.contains { $0.sourceConnectionID == source.id } == true
    }

    var body: some View {
        Group {
            if kind == .playlists {
                collectionContent.background {
                    PlaylistBackdrop(sourceID: source.id, coverID: nil, fallback: .standard)
                }
            } else {
                PlaylistPage(sourceID: source.id, info: pageInfo) {
                    PlaylistActionBar(query: $query, playableOnly: $playableOnly,
                        canPlay: !state.loading && state.tracks.contains(where: \.isPlayable)
                            && !store.player.isPreparingQQQueue,
                        onPlay: { if let index = state.tracks.firstIndex(where: \.isPlayable) { play(at: index) } },
                        onRefresh: { state.refresh() }) {
                        if kind == .playlist, let playlistID {
                            QQPlaylistFavoriteButton(source: source, playlistID: playlistID)
                                .id("\(source.ownerID):\(source.version):\(playlistID)")
                        } else {
                            SystemCollectionFavorite(isFavorites: kind == .favorites)
                        }
                    }
                } content: {
                    collectionContent
                }
            }
        }
        .overlay(alignment: .bottom) {
            if kind != .playlists, !state.followingPlayback, currentRow != nil, workspaceIsActive, !isFiltering {
                PlaybackFollowButton {
                    state.followingPlayback = true
                    state.followRequest = UUID()
                }
                .padding(.bottom, bottomOverlayClearance + 10)
            }
        }
    }

    private var pageInfo: PlaylistPageInfo {
        let name = (playlist?.name ?? state.playlist?.name).flatMap { $0.isEmpty ? nil : $0 }
        let explicitCover = [initialInfo?.coverID, playlist?.coverID, state.playlist?.coverID]
            .compactMap { $0 }.first { !$0.isEmpty }
        let trackCover = kind == .favorites ? state.tracks.first?.coverID
            : state.tracks.first(where: { $0.coverID?.isEmpty == false })?.coverID
        return PlaylistPageInfo(
            title: initialInfo?.title ?? name ?? (kind == .favorites ? "喜欢的歌曲" : "歌单"),
            coverID: kind == .favorites ? nil : explicitCover,
            background: .standard,
            trackCoverID: trackCover.flatMap { $0.isEmpty ? nil : $0 },
            owner: initialInfo?.owner ?? (kind == .favorites ? store.user?.displayName : nil),
            tags: initialInfo?.tags ?? [], description: pageDescription,
            trackCount: state.cursor.total,
            coverTrackID: kind == .favorites ? state.tracks.first?.id : initialInfo?.coverTrackID)
    }

    private var pageDescription: String? {
        let candidates = [state.playlist?.description, playlist?.description, initialInfo?.description]
        if let description = candidates.compactMap({ $0 }).first(where: { !$0.isEmpty }) { return description }
        if kind == .favorites { return "你在 QQ 音乐中标记为喜欢的歌曲。" }
        return state.playlist?.description == "" ? "暂无歌单简介" : nil
    }

    private var collectionContent: some View {
        VStack(spacing: 0) {
            if state.readingPreview {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.tracks.isEmpty && state.playlists.isEmpty, let failure = state.failure {
                ContentUnavailableView {
                    Label(
                        state.needsLogin ? "请重新登录" : "暂时无法读取",
                        systemImage: state.needsLogin
                            ? "person.crop.circle.badge.exclamationmark" : "wifi.exclamationmark")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { state.refresh() }
                    Button("管理音乐账户", action: onManageSources)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if kind == .playlists {
                playlistGrid
            } else if state.tracks.isEmpty {
                if state.cursor.hasMore {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(kind == .favorites ? "还没有喜欢的歌曲" : "歌单中没有可播放的歌曲", systemImage: "music.note")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                let indices = filteredIndices
                let tracks = indices.map { state.tracks[$0] }
                let loading = store.player.loadingSourceRow(
                    in: state.tracks, sourceID: source.id, kind: kind, playlistID: playlistID)
                if tracks.isEmpty {
                    if state.cursor.hasMore, state.failure == nil {
                        ProgressView("正在查找歌曲…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView("没有匹配的歌曲", systemImage: "magnifyingglass")
                    }
                } else {
                    QQVirtualTrackList(
                        tracks: tracks, source: source, paginationOffset: state.cursor.nextOffset, store: store,
                        currentRow: currentRow.flatMap { indices.firstIndex(of: $0) },
                        isPlaying: store.player.isPlaying,
                        loadingRow: loading.flatMap { indices.firstIndex(of: $0) },
                        followingPlayback: !isFiltering && state.followingPlayback && !store.player.isPreparingQQQueue,
                        followRequest: state.followRequest,
                        scrollState: isFiltering ? filteredScroll : state.trackScroll,
                        isActive: state.isVisible && workspaceIsActive,
                        onManualScroll: { state.followingPlayback = false },
                        onPlay: { index in if indices.indices.contains(index) { play(at: indices[index]) } },
                        onNearEnd: state.requestMore,
                        onFindSimilar: kind == .favorites ? { similarTrack = $0 } : nil
                    )
                    .withPlaylistHeader
                    .id(isFiltering)
                }
            }
            if state.loadingMore {
                ProgressView().controlSize(.small).frame(height: 26).frame(maxWidth: .infinity)
            } else if let failure = state.failure, !state.tracks.isEmpty || !state.playlists.isEmpty {
                HStack {
                    Text(failure).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("重试", action: state.retryMore).disabled(state.needsLogin)
                    if state.needsLogin { Button("管理音乐账户", action: onManageSources) }
                }.padding(.horizontal, 28).padding(.vertical, 6)
            }
            if let queueError = store.player.qqQueueError {
                HStack {
                    Text(queueError).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("重试加载队列") { store.player.retryQQQueueLoading() }
                }.padding(.horizontal, 28).padding(.vertical, 6)
            }
        }
        .onAppear {
            pageAppeared = true
            filteredScroll.isActive = workspaceIsActive
            if workspaceIsActive { state.activate(); state.setSearching(isFiltering) }
        }
        .onDisappear {
            pageAppeared = false
            filteredScroll.isActive = false
            state.setSearching(false)
            state.deactivate()
        }
        .onChange(of: workspaceIsActive) { _, active in
            guard pageAppeared else { return }
            filteredScroll.isActive = active
            if active { state.activate(); state.setSearching(isFiltering) } else { state.deactivate(preservingLayout: true) }
        }
        .onChange(of: isFiltering) { _, filtering in
            state.setSearching(filtering && workspaceIsActive)
        }
        .onChange(of: state.tracks.count) { _, _ in loadFollowingTarget() }
        .onChange(of: state.followRequest) { _, _ in loadFollowingTarget() }
        .onChange(of: store.player.currentQueueIndex) { _, _ in loadFollowingTarget() }
        .onChange(of: store.player.currentTrack?.id) { _, _ in loadFollowingTarget() }
        .sheet(item: $similarTrack) { QQSimilarSongsView(source: source, track: $0) }
    }

    private var playlistGrid: some View {
        @Bindable var state = state
        let visible = state.playlists.filter { $0.kind != "favorites" }
        return Group {
            if visible.isEmpty && !state.cursor.hasMore {
                ContentUnavailableView("还没有歌单", systemImage: "music.note.list")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 160, maximum: 210), spacing: 22)],
                        alignment: .leading, spacing: 22
                    ) {
                        ForEach(visible) { playlist in
                            Button {
                                onOpenPlaylist?(playlist)
                            } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    SourceCover(sourceID: source.id, coverID: playlist.coverID, size: 160)
                                    Text(playlist.name).font(.headline).lineLimit(2)
                                    Text("\(playlist.trackCount) 首").font(.caption).foregroundStyle(.secondary)
                                }.frame(width: 160, alignment: .leading)
                            }.buttonStyle(.plain).accessibilityIdentifier("favorites.qq-playlist.\(playlist.id)")
                        }
                        Color.clear.frame(height: 1)
                            .id(state.cursor.nextOffset)
                            .onAppear { state.requestMore() }
                    }
                    .padding([.horizontal, .bottom], 28)
                    .padding(.top, max(28, toolbarClearance))
                }
                .scrollPosition($state.gridPosition)
                .onAppear {
                    if let origin = state.gridScroll.origin {
                        gridRestoreTarget = origin.y
                        state.gridPosition.scrollTo(y: origin.y)
                    }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .tracking || phase == .interacting { gridRestoreTarget = nil }
                }
                .onScrollGeometryChange(for: GridScrollGeometry.self) { geometry in
                    GridScrollGeometry(
                        offset: geometry.contentOffset.y,
                        maximum: max(0, geometry.contentSize.height - geometry.containerSize.height))
                } action: { _, geometry in
                    guard state.gridScroll.isActive else { return }
                    if let target = gridRestoreTarget {
                        let bounded = min(target, geometry.maximum)
                        if abs(geometry.offset - bounded) > 1 {
                            state.gridPosition.scrollTo(y: bounded)
                            return
                        }
                        gridRestoreTarget = nil
                    }
                    state.gridScroll.origin = CGPoint(x: 0, y: max(0, geometry.offset))
                }
            }
        }
    }

    private func loadFollowingTarget() {
        guard state.isVisible, state.followingPlayback, !store.player.isPreparingQQQueue,
            kind != .playlists, hasCurrentTrack, currentRow == nil else {
            return
        }
        state.requestMore()
    }

    private func play(at index: Int) {
        guard state.tracks.indices.contains(index), state.tracks[index].isPlayable,
            let version = state.cursor.sessionVersion else { return }
        state.followingPlayback = true
        state.followRequest = UUID()
        store.player.playQQCollection(
            sourceID: source.id, kind: kind, playlistID: playlistID,
            sessionVersion: version, startIndex: index,
            expectedTrackID: state.tracks[index].id)
    }
}

struct QQSimilarSongsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var source: SourceConnection
    var track: SourceTrack
    @State private var results: [SourceTrack]?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                SourceCover(sourceID: source.id, coverID: track.coverID, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("相似歌曲").font(.title2.bold())
                    Text(track.title).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button("完成") { dismiss() }
            }.padding(.horizontal, 24)
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("无法读取相似歌曲", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("重试") { attempt += 1 }
                    }
                } else if let results {
                    if results.isEmpty {
                        ContentUnavailableView("暂无相似歌曲", systemImage: "music.note")
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(results) { result in
                                    SourceTrackRow(track: result, source: source)
                                }
                            }
                        }
                    }
                } else {
                    ProgressView("正在搜索相似歌曲…")
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.vertical, 24)
        .frame(width: 720, height: 520)
        .task(id: attempt) {
            failure = nil
            do {
                let songs = try await store.api.qqSimilarSongs(sourceID: source.id, trackID: track.id)
                try Task.checkCancellation()
                results = songs
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

private struct GridScrollGeometry: Equatable {
    var offset: CGFloat
    var maximum: CGFloat
}
