import AppKit
import MusicCore
import Observation
import SwiftUI

struct RootView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var compactArtworkFrame = CGRect.zero
    @State private var artworkCache = PlaybackArtworkCache()
    @State private var playbackArtwork: PlaybackArtworkSnapshot?
    @State private var playbackLyrics: (request: LyricsRequest, content: PlaybackLyricsContent)?
    @State private var lyricsRetry = 0
    @State private var detailPresentation = PlaybackDetailPresentation()
    @State private var playbackBackdropMotion = PlaybackBackdropMotion()
    @State private var playbackDetailMounted = false
    @State private var workspaceModel = WorkspaceHostModel()

    private var showingPlaybackDetails: Bool { detailPresentation.isPresented }
    private var showsError: Binding<Bool> {
        Binding(get: { store.error != nil }, set: { shown in
            if !shown { store.error = nil }
        })
    }

    var body: some View {
        workspaceDialogs
            .overlay(alignment: .top) { noticeBanner }
            .task(id: showingPlaybackDetails ? nil : store.user?.id) {
                while !showingPlaybackDetails && store.user != nil && !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    if !Task.isCancelled { await store.synchronize() }
                }
            }
    }

    private var workspaceLifecycle: some View {
        let preloads = artworkPreloads
        return GeometryReader { window in
            workspacePresentation(toolbarClearance: window.safeAreaInsets.top)
                .environment(\.windowToolbarClearance, window.safeAreaInsets.top)
                .ignoresSafeArea(.container, edges: .top)
        }
        .toolbarVisibility(
            // Keep the transparent window toolbar permanently mounted across main tabs so switching
            // to/from 我的 never tears down NSToolbar or changes window safeAreaInsets.top mid-slide.
            playbackBackdropMotion.isExpanded ? .hidden
                : (store.user != nil ? .visible : .automatic),
            for: .windowToolbar
        )
        .toolbarBackground(.hidden, for: .windowToolbar)
        .onChange(of: store.user?.id) { _, _ in
            workspaceModel.tab = .recommendations
            detailPresentation.isPresented = false
            playbackBackdropMotion.isExpanded = false
            playbackDetailMounted = false
            detailPresentation.standbyPosition = 0
            artworkCache.reset()
            DecodedCoverCache.shared.reset()
            playbackArtwork = nil
            playbackLyrics = nil
        }
        .task(id: [playbackIdentity, String(store.mediaCache.token())]) { await loadPlaybackArtwork() }
        .task(id: lyricsRequest) { await loadPlaybackLyrics() }
        .task(id: [playbackIdentity, String(store.mediaCache.token())] + preloads.map(\.identity), priority: .utility) {
            await preloadArtwork(preloads)
        }
        .onChange(of: store.player.currentTrack?.id) { _, id in
            if id == nil {
                detailPresentation.isPresented = false
                playbackBackdropMotion.isExpanded = false
                playbackDetailMounted = false
            }
        }
    }

    private var workspaceDialogs: some View {
        workspaceLifecycle
        .alert("无法完成操作", isPresented: showsError) {
            Button("好", role: .cancel) { store.error = nil }
        } message: {
            Text(store.error ?? "")
        }
    }

    @ViewBuilder private var noticeBanner: some View {
        if let notice = store.notice {
            Text(notice).font(.callout).padding(.horizontal, 18).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule()).shadow(radius: 8, y: 3).padding(.top, 10)
                .task(id: notice) {
                    try? await Task.sleep(for: .seconds(3))
                    if store.notice == notice { store.notice = nil }
                }
        }
    }

    private func workspacePresentation(toolbarClearance: CGFloat) -> some View {
        Group {
            if store.user == nil {
                LoginView()
            } else {
                WorkspaceVisibilityHost(
                    isHidden: showingPlaybackDetails,
                    model: workspaceModel,
                    toolbarClearance: toolbarClearance,
                    showsToolbar: !playbackBackdropMotion.isExpanded,
                    artwork: currentArtwork,
                    onArtworkFrame: { compactArtworkFrame = $0 },
                    onOpenDetails: openPlaybackDetails
                ) {
                    MainWorkspaceView(model: workspaceModel)
                        .environment(store)
                        .ignoresSafeArea(.container, edges: .top)
                }
                .allowsHitTesting(!showingPlaybackDetails)
                .accessibilityHidden(showingPlaybackDetails)
                .overlay {
                    GeometryReader { geometry in
                        if store.player.currentTrack != nil {
                            PlaybackDetailBackdrop(
                                artwork: currentArtwork, viewport: geometry.frame(in: .global),
                                cover: compactArtworkFrame, motion: playbackBackdropMotion
                            ) { expanded in
                                guard expanded, playbackBackdropMotion.isExpanded, store.player.currentTrack != nil
                                else { return }
                                detailPresentation.isPresented = true
                            }
                        }
                    }
                    .ignoresSafeArea()
                }
                .overlay {
                    if store.player.currentTrack != nil,
                        playbackDetailMounted || showingPlaybackDetails || playbackBackdropMotion.isExpanded
                    {
                        let content = PlaybackDetailContent(artwork: currentArtwork, lyrics: currentLyrics)
                        PlaybackDetailHost(
                            isPresented: showingPlaybackDetails, snapshot: content, onDismiss: closePlaybackDetails
                        ) {
                            PlaybackDetailView(
                                artwork: content.artwork, presentation: detailPresentation, lyrics: content.lyrics,
                                onRetryLyrics: { lyricsRetry &+= 1 }, onClose: closePlaybackDetails
                            ).environment(store)
                        }
                        .allowsHitTesting(showingPlaybackDetails)
                    }
                }
                .id(store.user?.id)
            }
        }
        .overlay(alignment: .topTrailing) {
            if showingPlaybackDetails {
                playbackDetailsCloseButton
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(.top, 8).padding(.trailing, 10)
                    .ignoresSafeArea(.container, edges: .top)
            }
        }
    }

    private var playbackDetailsCloseButton: some View {
        Button(action: closePlaybackDetails) {
            Image(systemName: "chevron.down")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: WindowControlMetrics.toolbarButtonSide,
                       height: WindowControlMetrics.toolbarButtonSide)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(width: WindowControlMetrics.toolbarButtonSide,
               height: WindowControlMetrics.toolbarButtonSide)
        .fixedSize()
        .contentShape(Circle())
        .modifier(PlaybackDetailsCloseGlass())
        .environment(\.colorScheme, .dark)
        .help("收起播放详情")
        .accessibilityLabel("收起")
        .accessibilityIdentifier("player-details.close")
    }

    private var playbackIdentity: String {
        playbackPresentationIdentity(userID: store.user?.id, track: store.player.currentTrack, sources: store.sources)
    }

    private struct LyricsRequest: Equatable {
        let identity: String
        let cacheVersion: Int
        let retry: Int
        let active: Bool
    }

    private var lyricsRequest: LyricsRequest {
        LyricsRequest(
            identity: playbackIdentity, cacheVersion: store.mediaCache.token(), retry: lyricsRetry,
            active: playbackDetailMounted || showingPlaybackDetails || playbackBackdropMotion.isExpanded)
    }

    private var currentLyrics: PlaybackLyricsContent {
        guard let playbackLyrics, playbackLyrics.request == lyricsRequest else { return .loading }
        return playbackLyrics.content
    }

    private func loadPlaybackLyrics() async {
        let request = lyricsRequest
        guard request.active else { return }
        guard let track = store.player.currentTrack, store.user != nil else {
            playbackLyrics = nil
            return
        }
        var content = PlaybackLyricsContent.unavailable
        for binding in playbackBindings(track: track, sources: store.sources) {
            do {
                let timeline = try await store.sourceLyricsTimeline(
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
            guard !Task.isCancelled, request == lyricsRequest else { return }
        }
        guard !Task.isCancelled, request == lyricsRequest else { return }
        detailPresentation.standbyPosition = store.player.lyricPlaybackPosition()
        playbackLyrics = (request, content)
    }

    private var artworkPreloads: [(track: LibraryTrack, identity: String)] {
        guard let userID = store.user?.id else { return [] }
        return store.player.artworkPreloadTracks.map { track in
            (track, playbackPresentationIdentity(userID: userID, track: track, sources: store.sources))
        }
    }

    private var currentArtwork: PlaybackArtworkSnapshot? {
        playbackArtwork?.identity == playbackIdentity ? playbackArtwork : nil
    }

    private func openPlaybackDetails() {
        guard store.player.currentTrack != nil, !playbackBackdropMotion.isExpanded else { return }
        playbackDetailMounted = true
        if case .failed = currentLyrics { lyricsRetry &+= 1 }
        playbackBackdropMotion.isExpanded = true
    }

    private func closePlaybackDetails() {
        detailPresentation.standbyPosition = store.player.lyricPlaybackPosition()
        playbackBackdropMotion.isExpanded = false
        detailPresentation.isPresented = false
    }

    private func loadPlaybackArtwork() async {
        let requestedIdentity = playbackIdentity
        let cacheVersion = store.mediaCache.token()
        guard let track = store.player.currentTrack, store.user != nil else {
            playbackArtwork = nil
            return
        }
        let direction = store.player.artworkDirection
        let decoded = await Self.loadCover(
            identity: requestedIdentity, bindings: playbackBindings(track: track, sources: store.sources),
            store: store, cache: artworkCache)
        guard !Task.isCancelled, requestedIdentity == playbackIdentity, cacheVersion == store.mediaCache.token() else {
            return
        }
        playbackArtwork = PlaybackArtworkSnapshot(
            identity: requestedIdentity, title: track.title, direction: direction,
            image: decoded?.image, blurredImage: decoded?.blurredImage)
    }

    private func preloadArtwork(_ preloads: [(track: LibraryTrack, identity: String)]) async {
        guard !Task.isCancelled else { return }
        let store = self.store
        artworkCache.cancelRequests(
            except: Set(
                ([playbackIdentity] + preloads.map(\.identity)).map { $0 + "|cache:\(store.mediaCache.token())" }))
        guard !preloads.isEmpty else { return }
        // Stagger neighbor cover preloads past the initial playback startup burst and decode sequentially.
        do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
        guard !Task.isCancelled else { return }
        let cache = artworkCache
        let requests = preloads.map { preload in
            (preload.identity, playbackBindings(track: preload.track, sources: store.sources))
        }
        for (identity, bindings) in requests {
            guard !Task.isCancelled else { return }
            _ = await Self.loadCover(identity: identity, bindings: bindings, store: store, cache: cache)
        }
    }

    private static func loadCover(
        identity: String, bindings: [LibraryBinding], store: AppStore, cache: PlaybackArtworkCache
    ) async -> DecodedPlaybackArtwork? {
        guard !Task.isCancelled else { return nil }
        return await cache.artwork(for: identity + "|cache:\(store.mediaCache.token())") {
            for binding in bindings {
                do {
                    let sourceTrack = try await store.api.sourceTrack(
                        id: binding.sourceConnectionID, resourceID: binding.sourceTrackID)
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

    private func showSources() {
        store.selection = nil
        workspaceModel.tab = .profile
    }
}

struct PageHeader: View {
    var title: String
    var subtitle: String
    var symbol: String
    var count: Int? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            Image(systemName: symbol).font(.system(size: 31, weight: .light)).foregroundStyle(
                Color(nsColor: .controlAccentColor)
            )
            .frame(width: 70, height: 70).background(
                Color(nsColor: .controlAccentColor).opacity(0.09), in: RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.system(size: 28, weight: .bold, design: .rounded))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let count { Text("\(count) 首歌曲").font(.callout).foregroundStyle(.secondary) }
        }.padding(.horizontal, 28).padding(.vertical, 25)
    }
}

private struct PlaybackDetailsCloseGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(.black.opacity(0.12)).interactive(), in: Circle())
        } else {
            content.background(.ultraThinMaterial, in: Circle())
        }
    }
}

@MainActor @Observable
private final class WorkspaceHostModel {
    var tab: MainTab = .recommendations
    var toolbarClearance: CGFloat = 0
    var isActive = true
    var showsToolbar = true
    var detailsExpanded = false
    var artwork: PlaybackArtworkSnapshot?
    @ObservationIgnored var onArtworkFrame: (CGRect) -> Void = { _ in }
    @ObservationIgnored var onOpenDetails: () -> Void = {}
}

private struct MainWorkspaceView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: WorkspaceHostModel
    // Fixed clearance for FloatingNavigationBar (layoutHeight 46 + padding 10 + vertical margins 30).
    // Avoiding .onGeometryChange here prevents GeometryActionBinder from re-evaluating RootGeometry
    // across MainWorkspaceView's ZStack during Discovery scrolling.
    private let floatingNavigationHeight: CGFloat = 86
    @State private var discoveryPage: DiscoveryPage?
    @State private var fallbackFavoritesSection = FavoritesSection.songs
    @State private var mountedFavorites = false
    @State private var mountedProfile = false

    private var showsFavoritesTabs: Bool {
        model.showsToolbar && model.tab == .favorites
    }

    private var favoritesSectionBinding: Binding<FavoritesSection> {
        if let collections = store.qqCollections {
            return Binding(get: { collections.section }, set: { collections.section = $0 })
        }
        return $fallbackFavoritesSection
    }

    private var activeFavoritesCollection: QQCollectionState? {
        guard let collections = store.qqCollections else { return nil }
        switch collections.section {
        case .songs: return collections.songs
        case .playlists: return collections.selectedPlaylist.flatMap { collections.details[$0.id] } ?? collections.playlists
        case .history: return nil
        }
    }

    private func showSources() {
        store.selection = nil
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
            model.tab = .profile
        }
    }

    private var favoritesTabsControl: some View {
        FavoritesSectionTabs(selection: favoritesSectionBinding, reduceMotion: reduceMotion)
            .modifier(FavoritesToolbarControlSize())
            .modifier(FavoritesToolbarGlass())
            .opacity(showsFavoritesTabs ? 1 : 0)
            .allowsHitTesting(showsFavoritesTabs)
            .accessibilityHidden(!showsFavoritesTabs)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                DefaultWorkspaceBackground()
                    .ignoresSafeArea()
                // Keep Discovery mounted across tab switches with stable workspaceIsActive so
                // clicking tabs never cancels/restarts 25+ cover & refresh tasks on Frame 0.
                DiscoveryHomeView(onManageSources: showSources, page: $discoveryPage)
                    .opacity(model.tab == .recommendations ? 1 : 0)
                    .allowsHitTesting(model.tab == .recommendations)
                    .accessibilityHidden(model.tab != .recommendations)
                    .zIndex(model.tab == .recommendations ? 1 : 0)

                if mountedFavorites || model.tab == .favorites {
                    FavoritesView(
                        fallbackSection: $fallbackFavoritesSection,
                        onManageSources: showSources,
                        bottomOverlayClearance: floatingNavigationHeight
                    )
                    .environment(\.workspaceIsActive, model.isActive && model.tab == .favorites)
                    .opacity(model.tab == .favorites ? 1 : 0)
                    .allowsHitTesting(model.tab == .favorites)
                    .accessibilityHidden(model.tab != .favorites)
                    .zIndex(model.tab == .favorites ? 1 : 0)
                }

                if mountedProfile || model.tab == .profile {
                    AccountSettingsView()
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            Color.clear.frame(height: floatingNavigationHeight)
                                .allowsHitTesting(false)
                        }
                        .environment(\.workspaceIsActive, model.isActive && model.tab == .profile)
                        .opacity(model.tab == .profile ? 1 : 0)
                        .allowsHitTesting(model.tab == .profile)
                        .accessibilityHidden(model.tab != .profile)
                        .zIndex(model.tab == .profile ? 1 : 0)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.25), value: model.tab)
            .onChange(of: model.tab) { _, tab in
                if tab == .favorites { mountedFavorites = true }
                if tab == .profile { mountedProfile = true }
            }
            .task(id: store.user?.id) {
                guard store.user != nil else { return }
                // Silently warm inactive tabs after startup settles (with workspaceIsActive == false)
                // so even the very first click to 收藏 or 我的 avoids main-thread mount stalls.
                try? await Task.sleep(for: .milliseconds(1400))
                guard !Task.isCancelled else { return }
                if !mountedFavorites { mountedFavorites = true }
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                if !mountedProfile { mountedProfile = true }
            }
            .ignoresSafeArea(.container, edges: .bottom)
            .overlay(alignment: .bottom) {
                FloatingNavigationBar(
                    selection: $model.tab, artwork: model.artwork,
                    onArtworkFrame: { model.onArtworkFrame($0) },
                    detailsExpanded: model.detailsExpanded,
                    onOpenDetails: { model.onOpenDetails() }
                )
                .padding(.top, 12).padding(.bottom, 18)
            }
        }
        // Single stable window toolbar across all 3 tabs: avoids adding/removing NSToolbarItems
        // (15–30ms main-thread stall) during the Liquid Glass bottom-bar indicator slide.
        .toolbar {
            if showsFavoritesTabs, let collections = store.qqCollections,
                collections.section == .playlists, collections.selectedPlaylist != nil
            {
                ToolbarItem(placement: .navigation) {
                    Button {
                        collections.selectedPlaylist = nil
                    } label: {
                        Label("歌单", systemImage: "chevron.left")
                    }
                    .help("返回收藏的歌单")
                }
            }
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .principal) {
                    favoritesTabsControl
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible, placement: .primaryAction)
            } else {
                ToolbarItem(placement: .principal) {
                    favoritesTabsControl
                }
                ToolbarItemGroup(placement: .primaryAction) { Spacer() }
            }
            SearchToolbarItem {
                if model.showsToolbar && model.tab == .recommendations {
                    if discoveryPage != nil {
                        DiscoveryBackButton { discoveryPage = discoveryPage?.previous }
                    } else {
                        DiscoverySearchButton(onManageSources: showSources)
                    }
                } else if showsFavoritesTabs, let collections = store.qqCollections,
                    let activeCollection = activeFavoritesCollection, activeCollection.kind == .playlists
                {
                    FavoritesSearchButton(
                        collection: activeCollection, sourceID: collections.source.id,
                        onPlay: { index, state in
                            FavoritesView.playTrack(
                                at: index, in: state, store: store, sourceID: collections.source.id)
                        },
                        onOpenPlaylist: {
                            collections.openPlaylist($0)
                            collections.section = .playlists
                        }
                    )
                } else {
                    Color.clear
                        .frame(width: WindowControlMetrics.toolbarButtonSide,
                               height: WindowControlMetrics.toolbarButtonSide)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .environment(\.windowToolbarClearance, model.toolbarClearance)
        .environment(\.workspaceIsActive, model.isActive)
        .onChange(of: store.selection) { _, page in
            let next: MainTab?
            switch page {
            case .sources, .source: next = .profile
            case .favorites: next = .favorites
            default: next = nil
            }
            if let next, next != model.tab {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                    model.tab = next
                }
            }
        }
    }
}

private struct FavoritesToolbarControlSize: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.controlSize(.extraLarge)
        } else {
            content.controlSize(.large)
        }
    }
}

private struct FavoritesToolbarGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content.background(.regularMaterial, in: Capsule())
        }
    }
}

/// Hide the entire AppKit/CoreAnimation subtree behind the opaque detail backdrop so background
/// glass effects and variable blurs stop compositing while the song details page is open.
/// Keeps `rootView` stable so animations inside `MainWorkspaceView` (such as tab transitions)
/// are never interrupted by outer `NSHostingView.rootView` reassignment.
private struct WorkspaceVisibilityHost<Content: View>: NSViewRepresentable {
    var isHidden: Bool
    var model: WorkspaceHostModel
    var toolbarClearance: CGFloat
    var showsToolbar: Bool
    var artwork: PlaybackArtworkSnapshot?
    var onArtworkFrame: (CGRect) -> Void
    var onOpenDetails: () -> Void
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> NSHostingView<Content> {
        syncModel()
        let host = NSHostingView(rootView: content())
        host.sizingOptions = []
        host.isHidden = isHidden
        return host
    }

    func updateNSView(_ view: NSHostingView<Content>, context: Context) {
        syncModel()
        if view.isHidden != isHidden {
            view.isHidden = isHidden
        }
    }

    private func syncModel() {
        model.onArtworkFrame = onArtworkFrame
        model.onOpenDetails = onOpenDetails
        if model.toolbarClearance != toolbarClearance { model.toolbarClearance = toolbarClearance }
        let active = !isHidden
        if model.isActive != active { model.isActive = active }
        if model.showsToolbar != showsToolbar { model.showsToolbar = showsToolbar }
        if model.detailsExpanded != isHidden { model.detailsExpanded = isHidden }
        if model.artwork?.identity != artwork?.identity || model.artwork?.image !== artwork?.image {
            model.artwork = artwork
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSHostingView<Content>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

func durationText(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let value = Int(seconds)
    return String(format: "%d:%02d", value / 60, value % 60)
}
