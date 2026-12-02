import AppKit
import MusicCore
import SwiftUI

struct FavoritesView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var fallbackSection: FavoritesSection
    @State private var fallbackHistoryScroll = QQCollectionScrollState()
    var onManageSources: () -> Void
    var bottomOverlayClearance: CGFloat = 0

    var body: some View {
        Group {
            if let collections = store.qqCollections {
                QQFavoritesTabs(
                    collections: collections, onManageSources: onManageSources,
                    bottomOverlayClearance: bottomOverlayClearance
                )
                .id(ObjectIdentifier(collections))
            } else {
                ZStack {
                    loginPrompt("登录后查看收藏的歌曲。")
                        .opacity(fallbackSection == .songs ? 1 : 0)
                        .allowsHitTesting(fallbackSection == .songs)
                        .accessibilityHidden(fallbackSection != .songs)
                        .zIndex(fallbackSection == .songs ? 1 : 0)
                    loginPrompt("登录后查看收藏的歌单。")
                        .opacity(fallbackSection == .playlists ? 1 : 0)
                        .allowsHitTesting(fallbackSection == .playlists)
                        .accessibilityHidden(fallbackSection != .playlists)
                        .zIndex(fallbackSection == .playlists ? 1 : 0)
                    HistoryView(scroll: fallbackHistoryScroll)
                        .environment(\.workspaceIsActive, workspaceIsActive && fallbackSection == .history)
                        .opacity(fallbackSection == .history ? 1 : 0)
                        .allowsHitTesting(fallbackSection == .history)
                        .accessibilityHidden(fallbackSection != .history)
                        .zIndex(fallbackSection == .history ? 1 : 0)
                }
                .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: fallbackSection)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loginPrompt(_ message: String) -> some View {
        ContentUnavailableView {
            Label("登录音乐账户", systemImage: "person.crop.circle")
        } description: {
            Text(message)
        } actions: {
            Button("管理音乐账户", action: onManageSources)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    static func playTrack(at index: Int, in state: QQCollectionState, store: AppStore, sourceID: String) {
        guard state.tracks.indices.contains(index), state.tracks[index].isPlayable,
            let version = state.cursor.sessionVersion else { return }
        state.followingPlayback = true
        state.followRequest = UUID()
        store.player.playQQCollection(
            sourceID: sourceID, kind: state.kind, playlistID: state.playlistID,
            sessionVersion: version, startIndex: index, expectedTrackID: state.tracks[index].id)
    }
}

/// Native macOS 27 Liquid Glass segmented tab bar for Favorites (`歌曲 / 歌单 / 历史`),
/// matching `TabView(.tabBarOnly)`'s `NSSegmentedControl(role: .tabs, controlSize: .extraLarge)`
/// while keeping `FavoritesView` persistently mounted across main-tab switches.
struct FavoritesSectionTabs: NSViewRepresentable {
    @Binding var selection: FavoritesSection
    var reduceMotion: Bool

    private static let sections = FavoritesSection.allCases

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let view = NSSegmentedControl(
            labels: Self.sections.map(\.rawValue), trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.select(_:)))
        view.segmentStyle = .automatic
        #if canImport(AppKit, _version: 2775)
        if #available(macOS 27.0, *) {
            view.role = .tabs
        }
        #endif
        if #available(macOS 26.0, *) {
            view.controlSize = .extraLarge
        } else {
            view.controlSize = .large
        }
        view.selectedSegment = Self.sections.firstIndex(of: selection) ?? 0
        view.setAccessibilityLabel("收藏分类")
        view.setAccessibilityIdentifier("favorites.tabs")
        return view
    }

    func updateNSView(_ view: NSSegmentedControl, context: Context) {
        let size: NSControl.ControlSize
        if #available(macOS 26.0, *) { size = .extraLarge } else { size = .large }
        if view.controlSize != size { view.controlSize = size }
        let animation: Animation? = reduceMotion ? nil : .smooth(duration: 0.2)
        context.coordinator.onSelection = { section in
            guard selection != section else { return }
            withAnimation(animation) { selection = section }
        }
        let targetIndex = Self.sections.firstIndex(of: selection) ?? 0
        if context.coordinator.pendingSection == nil, view.selectedSegment != targetIndex {
            view.selectedSegment = targetIndex
        }
    }

    @MainActor final class Coordinator: NSObject {
        var onSelection: ((FavoritesSection) -> Void)?
        var pendingSection: FavoritesSection?
        private var pendingWork: DispatchWorkItem?

        @objc func select(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard FavoritesSectionTabs.sections.indices.contains(index) else { return }
            let section = FavoritesSectionTabs.sections[index]
            pendingWork?.cancel()
            pendingSection = section
            let work = DispatchWorkItem { [weak self] in
                self?.pendingWork = nil
                self?.pendingSection = nil
                self?.onSelection?(section)
            }
            pendingWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16), execute: work)
        }
    }
}

private struct QQFavoritesTabs: View {
    @Environment(\.workspaceIsActive) private var workspaceIsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var collections: QQFavoritesCollections
    private var source: SourceConnection { collections.source }
    var onManageSources: () -> Void
    var bottomOverlayClearance: CGFloat
    @State private var mountedPlaylists = false
    @State private var mountedHistory = false

    var body: some View {
        ZStack {
            QQCollectionPage(
                source: source, state: collections.songs, onManageSources: onManageSources,
                bottomOverlayClearance: bottomOverlayClearance
            )
            .environment(\.workspaceIsActive, workspaceIsActive && collections.section == .songs)
            .opacity(collections.section == .songs ? 1 : 0)
            .allowsHitTesting(collections.section == .songs)
            .accessibilityHidden(collections.section != .songs)
            .zIndex(collections.section == .songs ? 1 : 0)

            if mountedPlaylists || collections.section == .playlists {
                QQFavoritePlaylists(
                    source: source, collections: collections, onManageSources: onManageSources,
                    bottomOverlayClearance: bottomOverlayClearance
                )
                .environment(\.workspaceIsActive, workspaceIsActive && collections.section == .playlists)
                .opacity(collections.section == .playlists ? 1 : 0)
                .allowsHitTesting(collections.section == .playlists)
                .accessibilityHidden(collections.section != .playlists)
                .zIndex(collections.section == .playlists ? 1 : 0)
            }

            if mountedHistory || collections.section == .history {
                HistoryView(source: source, scroll: collections.historyScroll)
                    .environment(\.workspaceIsActive, workspaceIsActive && collections.section == .history)
                    .opacity(collections.section == .history ? 1 : 0)
                    .allowsHitTesting(collections.section == .history)
                    .accessibilityHidden(collections.section != .history)
                    .zIndex(collections.section == .history ? 1 : 0)
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: collections.section)
        .onChange(of: collections.section) { _, section in
            if section == .playlists { mountedPlaylists = true }
            if section == .history { mountedHistory = true }
        }
    }
}

private struct QQFavoritePlaylists: View {
    var source: SourceConnection
    var collections: QQFavoritesCollections
    var onManageSources: () -> Void
    var bottomOverlayClearance: CGFloat

    var body: some View {
        if let playlist = collections.selectedPlaylist, let state = collections.details[playlist.id] {
            QQCollectionPage(
                source: source, state: state, onManageSources: onManageSources,
                bottomOverlayClearance: bottomOverlayClearance, playlist: playlist
            )
            .id(playlist.id)
        } else {
            QQCollectionPage(
                source: source, state: collections.playlists, onManageSources: onManageSources,
                onOpenPlaylist: { collections.openPlaylist($0) })
        }
    }
}
