import AppKit
import MusicCore
import SwiftUI

/// Layout and glass styling are shared by every collection page.
struct PlaylistActionBar<Favorite: View>: View {
    @Environment(\.workspaceIsActive) private var isActive
    @FocusState private var searchFocused: Bool
    @Binding var query: String
    @Binding var playableOnly: Bool
    var searchPrompt = "搜索本歌单"
    var canPlay: Bool
    var onPlay: () -> Void
    var onRefresh: (() -> Void)? = nil
    @ViewBuilder var favorite: () -> Favorite

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlay) {
                Label("全部播放", systemImage: "play.fill")
                    .padding(.horizontal, 15).frame(height: 36)
                    .contentShape(Capsule())
            }
            .buttonStyle(PlaylistPlayButtonStyle())
            .disabled(!canPlay)
            .accessibilityIdentifier("playlist.play-all")
            if Favorite.self != EmptyView.self {
                favorite().frame(width: 36, height: 36)
                    .modifier(PlaylistControlGlass(isCircular: true))
            }
            Spacer(minLength: 12)
            Menu {
                Toggle("仅可播放", isOn: $playableOnly)
                if let onRefresh {
                    Divider()
                    Button("刷新", systemImage: "arrow.clockwise", action: onRefresh)
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease")
                    .foregroundStyle(playableOnly ? Color.accentColor : Color.black)
                    .frame(width: 36, height: 36)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 36, height: 36).contentShape(Circle())
            .modifier(PlaylistControlGlass(isCircular: true)).help("筛选歌曲").accessibilityLabel("筛选歌曲")

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.black)
                TextField(searchPrompt, text: $query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { searchFocused = false }
                    .onExitCommand { searchFocused = false }
                    .accessibilityLabel(searchPrompt)
                    .accessibilityIdentifier("playlist.search.query")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.black)
                    }.buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 12).frame(width: 210, height: 36).modifier(PlaylistControlGlass())
            .background {
                PlaylistSearchFocusBoundary(isFocused: searchFocused && isActive) { searchFocused = false }
            }
        }
        .foregroundStyle(.black)
        .tint(.black)
        .environment(\.favoriteUsesBlackOutline, true)
        .accessibilityIdentifier("playlist.actions")
        .onDisappear { searchFocused = false }
        .onChange(of: isActive) { _, active in if !active { searchFocused = false } }
    }
}

/// Observe outside clicks without placing a gesture over native tables, menus or buttons.
/// The monitor only exists while this search field owns focus; clicks are never consumed.
private struct PlaylistSearchFocusBoundary: NSViewRepresentable {
    let isFocused: Bool
    let onDismiss: () -> Void

    func makeNSView(context: Context) -> SearchFocusBoundaryView { SearchFocusBoundaryView() }
    func updateNSView(_ view: SearchFocusBoundaryView, context: Context) {
        view.onDismiss = onDismiss
        view.setFocused(isFocused)
    }
    static func dismantleNSView(_ view: SearchFocusBoundaryView, coordinator: ()) { view.setFocused(false) }
}

private final class SearchFocusBoundaryView: NSView {
    var onDismiss: (() -> Void)?
    private var focused = false
    private var eventMonitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateMonitor()
    }

    func setFocused(_ value: Bool) {
        focused = value
        updateMonitor()
    }

    private func updateMonitor() {
        guard focused, window != nil else {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor); self.eventMonitor = nil }
            return
        }
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                guard event.window !== window || !self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                else { return }
                self.setFocused(false)
                self.onDismiss?()
            }
            return event
        }
    }
}

private struct PlaylistPlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Capsule())
            .modifier(PlaylistControlGlass())
            .opacity(isEnabled ? (configuration.isPressed ? 0.78 : 1) : 0.4)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct PlaylistControlGlass: ViewModifier {
    var isCircular = false
    private var shape: AnyShape { isCircular ? AnyShape(Circle()) : AnyShape(Capsule()) }

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

struct SystemCollectionFavorite: View {
    var isFavorites = false
    var body: some View {
        AnimatedFavoriteButton(itemID: nil, subject: "系统列表", isFavorite: isFavorites, pendingTarget: nil) {}
            .help("系统列表无需再次收藏")
    }
}

/// The same heart used by the player, with QQ playlist state owned by this page.
struct QQPlaylistFavoriteButton: View {
    @Environment(AppStore.self) private var store
    @Environment(\.workspaceIsActive) private var isActive
    let source: SourceConnection
    let playlistID: String
    @State private var liked: Bool?
    @State private var pending: Bool?
    @State private var reading = false
    @State private var failure: String?

    var body: some View {
        AnimatedFavoriteButton(itemID: playlistID, subject: "歌单", isFavorite: liked,
                               pendingTarget: pending, isActive: isActive) {
            guard let liked else { Task { await read(reportFailure: true) }; return }
            pending = !liked
            Task { await update(!liked) }
        }
        .disabled(reading)
        .task(id: "\(source.ownerID):\(source.version):\(playlistID)") { await read() }
        .alert("歌单收藏暂时不可用", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }

    private func read(reportFailure: Bool = false) async {
        guard !reading, pending == nil else { return }
        reading = true
        defer { reading = false }
        do { liked = try await store.api.isQQPlaylistFavorite(sourceID: source.id, playlistID: playlistID) }
        catch {
            guard !Task.isCancelled else { return }
            liked = nil
            if reportFailure { failure = error.localizedDescription }
        }
    }

    private func update(_ target: Bool) async {
        defer { pending = nil }
        do {
            liked = try await store.api.setQQPlaylistFavorite(source: source, playlistID: playlistID, enabled: target)
            if store.user?.id == source.ownerID { store.qqCollections?.playlists.refresh() }
        } catch {
            liked = try? await store.api.isQQPlaylistFavorite(sourceID: source.id, playlistID: playlistID)
            if liked != target { failure = error.localizedDescription }
        }
    }
}
