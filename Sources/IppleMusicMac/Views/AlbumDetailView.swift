import MusicCore
import SwiftUI

struct AlbumDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let source: SourceConnection
    let albumID: String

    @State private var album: SourceAlbum?
    @State private var loadError: String?
    @State private var retry = 0
    @State private var liked: Bool?
    @State private var readingFavorite = false
    @State private var pendingFavorite: Bool?
    @State private var favoriteError: String?
    @State private var preparing = false
    @State private var query = ""
    @State private var playableOnly = false
    @State private var scroll = QQCollectionScrollState()
    @State private var followRequest = UUID()

    var body: some View {
        Group {
            if let album {
                let tracks = album.tracks ?? []
                PlaylistPage(sourceID: source.id, info: PlaylistPageInfo(
                    title: album.name ?? album.title ?? "专辑", coverID: album.coverID,
                    owner: album.artist, description: album.description), isAlbum: true) {
                    controls(tracks)
                } content: {
                    trackList(tracks)
                }
            } else if let loadError {
                ContentUnavailableView {
                    Label("无法读取专辑", systemImage: "opticaldisc")
                } description: { Text(loadError) } actions: { Button("重试") { retry += 1 } }
            } else {
                ProgressView("正在读取专辑…")
            }
        }
        .frame(width: 840, height: 590)
        .environment(\.windowToolbarClearance, 0)
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").frame(width: 30, height: 30)
            }
            .buttonStyle(.plain).modifier(PlaylistControlGlass()).padding(10)
            .help("关闭专辑").accessibilityLabel("关闭专辑")
        }
        .task(id: retry) {
            loadError = nil
            do { album = try await store.api.sourceAlbum(id: source.id, resourceID: albumID) }
            catch { if !Task.isCancelled { loadError = error.localizedDescription } }
        }
        .task { await readFavorite() }
        .onAppear { scroll.isActive = true }
        .onDisappear { scroll.isActive = false }
        .alert("专辑收藏暂时不可用", isPresented: Binding(
            get: { favoriteError != nil }, set: { if !$0 { favoriteError = nil } })
        ) {
            Button("重新读取状态") { Task { await readFavorite(reportFailure: true) } }
            Button("关闭", role: .cancel) {}
        } message: { Text(favoriteError ?? "") }
    }

    @ViewBuilder
    private func controls(_ tracks: [SourceTrack]) -> some View {
        PlaylistActionBar(query: $query, playableOnly: $playableOnly, searchPrompt: "搜索本专辑",
                          canPlay: !preparing && tracks.contains(where: \.isPlayable),
                          onPlay: { play(tracks) }) {
            AnimatedFavoriteButton(itemID: albumID, subject: "专辑", isFavorite: liked, pendingTarget: pendingFavorite) {
                guard let liked else {
                    Task { await readFavorite(reportFailure: true) }
                    return
                }
                guard pendingFavorite == nil else { return }
                pendingFavorite = !liked
                Task { await setFavorite(!liked) }
            }
            .accessibilityIdentifier("album.favorite")
            .disabled(readingFavorite)
        }
    }

    @ViewBuilder
    private func trackList(_ all: [SourceTrack]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = all.filter { track in
            (!playableOnly || track.isPlayable) && (term.isEmpty || track.title.localizedStandardContains(term)
                || track.artists.contains { $0.localizedStandardContains(term) })
        }
        if visible.isEmpty {
            ContentUnavailableView(all.isEmpty ? "专辑暂无曲目" : "没有匹配的歌曲",
                                   systemImage: term.isEmpty ? "music.note.list" : "magnifyingglass")
        } else {
            let current = store.player.currentTrack?.bindings.first { $0.sourceConnectionID == source.id }?.sourceTrackID
            let currentRow = visible.firstIndex { $0.id == current }
            QQVirtualTrackList(tracks: visible, source: source, paginationOffset: visible.count, store: store,
                currentRow: currentRow, isPlaying: store.player.isPlaying, loadingRow: store.player.isLoading ? currentRow : nil,
                followingPlayback: false, followRequest: followRequest, scrollState: scroll, isActive: true,
                onManualScroll: {}, onPlay: { index in
                    guard visible.indices.contains(index) else { return }
                    play(all, startingWith: visible[index].id)
                }, onNearEnd: {})
            .withPlaylistHeader
        }
    }

    private func play(_ tracks: [SourceTrack], startingWith id: String? = nil) {
        let queue = tracks.filter(\.isPlayable)
        guard !preparing, !queue.isEmpty else { return }
        let index = id.flatMap { id in queue.firstIndex { $0.id == id } } ?? 0
        preparing = true
        Task {
            defer { preparing = false }
            await store.playSourceTracks(queue, from: source, startingAt: index)
        }
    }

    private func readFavorite(reportFailure: Bool = false) async {
        guard !readingFavorite, pendingFavorite == nil else { return }
        readingFavorite = true
        defer { readingFavorite = false }
        do { liked = try await store.api.isQQAlbumFavorite(sourceID: source.id, albumID: albumID) }
        catch {
            guard !Task.isCancelled else { return }
            liked = nil
            if reportFailure { favoriteError = error.localizedDescription }
        }
    }

    private func setFavorite(_ target: Bool) async {
        defer { pendingFavorite = nil }
        do { liked = try await store.api.setQQAlbumFavorite(source: source, albumID: albumID, enabled: target) }
        catch {
            liked = try? await store.api.isQQAlbumFavorite(sourceID: source.id, albumID: albumID)
            if liked != target { favoriteError = error.localizedDescription }
        }
    }
}
