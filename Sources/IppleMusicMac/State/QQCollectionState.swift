import Foundation
import MusicCore
import Observation
import SwiftUI

enum FavoritesSection: String, CaseIterable {
    case songs = "歌曲"
    case playlists = "歌单"
    case history = "历史"
}

/// Scroll snapshots are shared with native/SwiftUI scroll views without invalidating the page on every pixel.
@MainActor
final class QQCollectionScrollState {
    var origin: CGPoint?
    var anchorID: String?
    var anchorOffset: CGFloat = 0
    var needsRestore = false
    var isActive = false {
        didSet { if !isActive, origin != nil { needsRestore = true } }
    }
}

/// Account-owned list data stays available while its view is off screen.
@MainActor
@Observable
final class QQCollectionState {
    let kind: QQLibraryKind
    let playlistID: String?
    private(set) var tracks: [SourceTrack] = []
    private(set) var playlists: [QQPlaylistSummary] = []
    private(set) var playlist: QQPlaylistSummary?
    private(set) var cursor = QQCollectionCursor(limit: 50)
    private(set) var loading = false
    private(set) var loadingMore = false
    private(set) var failure: String?
    private(set) var needsLogin = false
    private(set) var isVisible = false
    var followingPlayback = true
    var followRequest = UUID()
    let trackScroll = QQCollectionScrollState()
    let gridScroll = QQCollectionScrollState()
    var gridPosition = ScrollPosition(edge: .top)

    @ObservationIgnored private let client: MusicAPIClient
    @ObservationIgnored private let sourceID: String
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var revision = UUID()
    private(set) var readingPreview = false
    @ObservationIgnored private let source: SourceConnection?
    @ObservationIgnored private var firstPage: QQLibraryPage?
    @ObservationIgnored private var lastChecked: Date?
    @ObservationIgnored private var pendingMore = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var searching = false
    @ObservationIgnored private var reloading = false
    @ObservationIgnored private var failedRefresh = false
    @ObservationIgnored private var needsPageBoundaryCheck = false

    init(client: MusicAPIClient, sourceID: String, kind: QQLibraryKind, playlistID: String? = nil,
         cachedSource: SourceConnection? = nil) {
        self.source = cachedSource
        self.client = client
        self.sourceID = sourceID
        self.kind = kind
        self.playlistID = playlistID
    }

    func activate(now: Date = Date()) {
        isVisible = true
        trackScroll.isActive = true
        gridScroll.isActive = true
        guard task == nil else { return }
        if !started, source != nil {
            warmPreview()
        } else if cursor.sessionVersion == nil {
            startPage()
        } else if source != nil, now.timeIntervalSince(lastChecked ?? .distantPast) >= 300 {
            reloadPreservingContent()
        }
    }

    func warmPreview() {
        guard !started, let source else { return }
        started = true
        readingPreview = true
        let ticket = revision
        task = Task {
            let preview = await client.cachedQQCollection(source: source, kind: kind, playlistID: playlistID, limit: cursor.limit)
            guard revision == ticket, !Task.isCancelled else { return }
            if let preview, (try? cursor.accept(preview.page, kind: kind)) != nil {
                tracks = preview.page.tracks
                playlists = preview.page.playlists
                playlist = preview.page.playlist
                firstPage = preview.page
                lastChecked = preview.checkedAt
                needsPageBoundaryCheck = preview.needsPageBoundaryCheck
            }
            readingPreview = false
            task = nil
            if isVisible {
                activate()
                if pendingMore, task == nil {
                    pendingMore = false
                    requestMore()
                }
            }
        }
    }

    func deactivate(preservingLayout: Bool = false) {
        let trackNeedsRestore = trackScroll.needsRestore
        let gridNeedsRestore = gridScroll.needsRestore
        isVisible = false
        trackScroll.isActive = false
        gridScroll.isActive = false
        if preservingLayout {
            trackScroll.needsRestore = trackNeedsRestore
            gridScroll.needsRestore = gridNeedsRestore
        }
    }

    func refresh() {
        cancelPendingRequest()
        failure = nil
        needsLogin = false
        failedRefresh = false
        if cursor.sessionVersion != nil {
            reloadPreservingContent(force: true)
        } else {
            cursor = QQCollectionCursor(limit: cursor.limit)
            startPage()
        }
    }

    func applyFavorite(_ track: SourceTrack, liked: Bool) {
        // Invalidate a pre-write reply, including a disk read already in flight.
        let resumeMore = loadingMore || pendingMore
        cancelPendingRequest()
        guard cursor.sessionVersion != nil else {
            started = false
            warmPreview()
            return
        }
        let index = tracks.firstIndex { $0.id == track.id }
        if liked {
            if index == nil { tracks.insert(track, at: 0) }
        } else if let index {
            tracks.remove(at: index)
        }
        if liked ? index == nil : (index != nil || cursor.hasMore) {
            cursor.applyFavoriteChange(added: liked, inLoadedWindow: liked || index != nil)
        }
        playlist?.trackCount = cursor.total
        firstPage = nil
        if resumeMore, isVisible { requestMore() }
    }

    private func reloadPreservingContent(force: Bool = false, retryCount: Int = 0) {
        guard task == nil else { return }
        let ticket = revision
        let end = max(cursor.nextOffset, kind == .playlists ? playlists.count : tracks.count)
        reloading = true
        task = Task {
            do {
                var next = QQCollectionCursor(limit: cursor.limit)
                let first = try await fetchPage(offset: 0)
                try Task.checkCancellation()
                try next.accept(first, kind: kind)
                let isEmpty = kind == .playlists ? playlists.isEmpty : tracks.isEmpty
                if force || first != firstPage || isEmpty {
                    var newTracks = first.tracks
                    var newPlaylists = first.playlists
                    var seenPlaylists = Set(newPlaylists.map(\.id))
                    while next.hasMore && next.nextOffset < end {
                        let page = try await fetchPage(offset: next.nextOffset)
                        try Task.checkCancellation()
                        try next.accept(page, kind: kind)
                        let pageItemsEmpty = kind == .playlists ? page.playlists.isEmpty : page.tracks.isEmpty
                        if pageItemsEmpty {
                            next.markComplete()
                            break
                        }
                        newTracks.append(contentsOf: page.tracks)
                        for item in page.playlists where seenPlaylists.insert(item.id).inserted {
                            newPlaylists.append(item)
                        }
                    }
                    guard revision == ticket else { return }
                    if tracks != newTracks { tracks = newTracks }
                    if playlists != newPlaylists { playlists = newPlaylists }
                    playlist = first.playlist
                    cursor = next
                    firstPage = first
                }
                lastChecked = Date()
                needsPageBoundaryCheck = false
                failedRefresh = false
                failure = nil
                needsLogin = false
            } catch {
                guard revision == ticket, !Task.isCancelled else { return }
                if isCancellation(error) {
                    task = nil
                    reloading = false
                    if retryCount < 2, isVisible || force {
                        reloadPreservingContent(force: force, retryCount: retryCount + 1)
                    }
                    return
                }
                if (error as? MusicAPIError)?.code == "VERSION_CONFLICT", retryCount < 2 {
                    task = nil
                    reloading = false
                    reloadPreservingContent(force: force, retryCount: retryCount + 1)
                    return
                }
                if force || isLoginError(error) || (needsPageBoundaryCheck && pendingMore) {
                    failedRefresh = true
                    report(error)
                } else {
                    lastChecked = Date().addingTimeInterval(-270)
                }
            }
            guard revision == ticket else { return }
            task = nil
            reloading = false
            let more = pendingMore || searching
            pendingMore = false
            if more, isVisible, failure == nil, !needsPageBoundaryCheck { startPage() }
        }
    }

    private func fetchPage(offset: Int) async throws -> QQLibraryPage {
        try await client.qqLibrary(sourceID: sourceID, kind: kind, playlistID: playlistID,
                                   offset: offset, limit: cursor.limit, allowsCachedFallback: source == nil)
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError
            || (error as? MusicAPIError)?.code == "CANCELLED"
            || (error as? URLError)?.code == .cancelled
    }

    private func isLoginError(_ error: Error) -> Bool {
        guard let error = error as? MusicAPIError else { return false }
        return error.status == 401 || ["SOURCE_CREDENTIALS", "SOURCE_AUTH_REQUIRED"].contains(error.code)
    }

    private func report(_ error: Error) {
        failure = error.localizedDescription
        needsLogin = isLoginError(error)
    }

    func requestMore() {
        guard isVisible, failure == nil, cursor.hasMore else { return }
        if reloading || readingPreview || needsPageBoundaryCheck {
            pendingMore = true
            if needsPageBoundaryCheck, task == nil { reloadPreservingContent() }
        } else {
            startPage()
        }
    }

    func retryMore() {
        failure = nil
        needsLogin = false
        if failedRefresh {
            pendingMore = needsPageBoundaryCheck
            reloadPreservingContent(force: true)
        } else { requestMore() }
    }

    func setSearching(_ value: Bool) {
        searching = value
        if value { requestMore() }
    }

    func matchingTrackIndices(_ query: String) -> [Int] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return tracks.indices.filter { index in
            let track = tracks[index]
            return ([track.title, track.album] + track.artists).contains { $0.localizedStandardContains(text) }
        }
    }

    func matchingPlaylists(_ query: String) -> [QQPlaylistSummary] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return playlists.filter { $0.kind != "favorites" && $0.name.localizedStandardContains(text) }
    }

    func cancelPendingRequest() {
        revision = UUID()
        task?.cancel()
        task = nil
        reloading = false
        readingPreview = false
        pendingMore = false
        loading = false
        loadingMore = false
    }

    private func startPage(retryCount: Int = 0) {
        guard task == nil, cursor.hasMore else { return }
        let ticket = revision
        failedRefresh = false
        started = true
        loading = cursor.sessionVersion == nil
        loadingMore = !loading
        let offset = cursor.nextOffset
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let page = try await self.client.qqLibrary(
                    sourceID: self.sourceID, kind: self.kind, playlistID: self.playlistID, offset: offset,
                    limit: self.cursor.limit, allowsCachedFallback: offset > 0 || self.source == nil)
                guard self.revision == ticket, !Task.isCancelled else { return }
                try self.cursor.accept(page, kind: self.kind)
                if offset == 0 {
                    self.firstPage = page
                    self.playlist = page.playlist
                    self.lastChecked = Date()
                } else if self.playlist == nil {
                    self.playlist = page.playlist
                } else if self.playlist?.description?.isEmpty != false, let text = page.playlist?.description, !text.isEmpty {
                    self.playlist?.description = text
                }
                let existing = Set(self.playlists.map(\.id))
                let appendedPlaylists = page.playlists.filter { !existing.contains($0.id) }
                let pageWasEmpty = self.kind == .playlists ? appendedPlaylists.isEmpty : page.tracks.isEmpty
                self.tracks.append(contentsOf: page.tracks)
                self.playlists.append(contentsOf: appendedPlaylists)
                if offset > 0, pageWasEmpty {
                    self.cursor.markComplete()
                }
                self.failure = nil
                self.needsLogin = false
            } catch {
                guard self.revision == ticket, !Task.isCancelled else { return }
                if self.isCancellation(error) {
                    self.task = nil
                    self.loading = false
                    self.loadingMore = false
                    if retryCount < 2, self.isVisible {
                        self.startPage(retryCount: retryCount + 1)
                    }
                    return
                }
                if (error as? MusicAPIError)?.code == "VERSION_CONFLICT", offset > 0 {
                    self.task = nil
                    self.loadingMore = false
                    self.pendingMore = true
                    self.reloadPreservingContent(force: true)
                    return
                }
                self.report(error)
            }
            guard self.revision == ticket else { return }
            self.task = nil
            self.loading = false
            self.loadingMore = false
            if self.isVisible, self.failure == nil, self.cursor.hasMore,
                self.searching || (self.kind == .playlists ? self.playlists.isEmpty : self.tracks.isEmpty)
            {
                self.startPage()
            }
        }
    }
}

@MainActor
@Observable
final class QQFavoritesCollections {
    let songs: QQCollectionState
    let playlists: QQCollectionState
    private(set) var details: [String: QQCollectionState] = [:]
    var selectedPlaylist: QQPlaylistSummary?
    @ObservationIgnored private let client: MusicAPIClient
    let source: SourceConnection
    let historyScroll = QQCollectionScrollState()
    var section = FavoritesSection.songs
    @ObservationIgnored private var recentDetails: [String] = []

    init(client: MusicAPIClient, source: SourceConnection) {
        self.client = client
        self.source = source
        songs = QQCollectionState(client: client, sourceID: source.id, kind: .favorites, cachedSource: source)
        playlists = QQCollectionState(client: client, sourceID: source.id, kind: .playlists, cachedSource: source)
        songs.warmPreview()
        playlists.warmPreview()
    }

    func openPlaylist(_ playlist: QQPlaylistSummary) {
        recentDetails.removeAll { $0 == playlist.id }
        recentDetails.append(playlist.id)
        if recentDetails.count > 8 {
            details.removeValue(forKey: recentDetails.removeFirst())?.cancelPendingRequest()
        }
        if details[playlist.id] == nil {
            details[playlist.id] = QQCollectionState(
                client: client, sourceID: source.id, kind: .playlist, playlistID: playlist.id, cachedSource: source)
        }
        selectedPlaylist = playlist
    }

    func cancelPendingRequests() {
        for state in [songs, playlists] + Array(details.values) {
            state.setSearching(false)
            state.deactivate()
            state.cancelPendingRequest()
        }
    }
}
