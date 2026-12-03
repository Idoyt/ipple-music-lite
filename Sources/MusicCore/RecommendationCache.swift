import Foundation
import Observation

/// Account-scoped recommendation metadata survives view recreation; radio refills bypass this cache.
@MainActor @Observable
public final class RecommendationCache {
    private struct Key: Hashable {
        var scope: String
        var sourceID: String
        var mode: String
        var day: String
        var offset: Int
        var limit: Int
    }
    private struct Request {
        var id: UUID
        var task: Task<SourceDiscovery, Error>
    }
    private var pages: [Key: SourceDiscovery] = [:]
    @ObservationIgnored private var requests: [Key: Request] = [:]
    private var completedDaily: [Key: SourceDiscovery] = [:]
    @ObservationIgnored private var consumedRadio = Set<String>()
    @ObservationIgnored private var scopeIDs: [String: UUID] = [:]
    @ObservationIgnored private var artwork: [String: (current: SourceTrack, next: SourceTrack?)] = [:]
    @ObservationIgnored private var checkAfter: [Key: Date] = [:]
    private let now: @MainActor () -> Date

    public init(now: @escaping @MainActor () -> Date = { Date() }) { self.now = now }

    public func clear() { retainScopes([]) }

    public func retainScopes(_ scopes: Set<String>) {
        pages = pages.filter { scopes.contains($0.key.scope) }
        completedDaily = completedDaily.filter { scopes.contains($0.key.scope) }
        for (key, request) in requests where !scopes.contains(key.scope) { request.task.cancel() }
        checkAfter = checkAfter.filter { scopes.contains($0.key.scope) }
        requests = requests.filter { scopes.contains($0.key.scope) }
        consumedRadio.formIntersection(scopes)
        scopeIDs = scopeIDs.filter { scopes.contains($0.key) }
        artwork = artwork.filter { scopes.contains($0.key) }
    }

    private func pruneDays() {
        let day = QQRecommendationDay.key(for: now())
        guard pages.keys.contains(where: { !$0.day.isEmpty && $0.day != day })
            || requests.keys.contains(where: { !$0.day.isEmpty && $0.day != day }) else { return }
        pages = pages.filter { $0.key.day.isEmpty || $0.key.day == day }
        completedDaily = completedDaily.filter { $0.key.day == day }
        for (key, request) in requests where !key.day.isEmpty && key.day != day { request.task.cancel() }
        requests = requests.filter { $0.key.day.isEmpty || $0.key.day == day }
    }

    private func key(scope: String, sourceID: String, mode: DiscoveryMode, offset: Int = 0, limit: Int = 3) -> Key {
        Key(
            scope: scope, sourceID: sourceID, mode: mode.rawValue,
            day: mode == .daily ? QQRecommendationDay.key(for: now()) : "", offset: offset, limit: limit)
    }

    public func displayedPage(sourceID: String, scope: String, mode: DiscoveryMode) -> SourceDiscovery? {
        guard let limit = mode.homeLimit else { return nil }
        let key = key(scope: scope, sourceID: sourceID, mode: mode, limit: limit)
        if mode == .daily, let complete = completedDaily[key] { return complete }
        return pages[key]
    }

    /// Publish the disk snapshot before waiting for QQ. A request belongs to the account, so
    /// a second view (or a quick tab switch) can join it without cancelling the first load.
    public func refreshHome(client: MusicAPIClient, source: SourceConnection, scope: String,
                            mode: DiscoveryMode, force: Bool = false) async throws {
        guard let limit = mode.homeLimit else { throw MusicAPIError(status: 400, code: "INVALID_INPUT") }
        if mode == .daily {
            _ = try await preview(client: client, sourceID: source.id, scope: scope, mode: mode)
            return
        }
        let key = key(scope: scope, sourceID: source.id, mode: mode, limit: limit)
        if let pending = requests[key] { _ = try await pending.task.value; return }
        if !force, pages[key] != nil, let deadline = checkAfter[key], now() < deadline { return }
        let id = UUID()
        let task = Task {
            defer { if requests[key]?.id == id { requests[key] = nil } }
            if pages[key] == nil, let cached = await client.cachedDiscovery(source: source, mode: mode) {
                try Task.checkCancellation()
                pages[key] = cached.page
                // A wall-clock correction should not keep a future-dated file fresh indefinitely.
                let deadline = min(now(), cached.checkedAt).addingTimeInterval(300)
                checkAfter[key] = deadline
                if !force, now() < deadline { return cached.page }
            }
            try Task.checkCancellation()
            do {
                let fresh = try await client.discoverSource(id: source.id, mode: mode, limit: limit, allowsCachedFallback: false)
                try Task.checkCancellation()
                guard fresh.isHomePage(for: mode, version: source.version) else {
                    throw MusicAPIError(status: 502, code: "SOURCE_UNAVAILABLE")
                }
                var displayed = fresh
                if mode == .personalizedPlaylists, !force, let previous = pages[key] {
                    // Keep previously browsed cards available and avoid shrinking the horizontal scroll range.
                    var seen = Set(fresh.playlists.map(\.id))
                    displayed.playlists += previous.playlists.filter { seen.insert($0.id).inserted }
                    displayed.playlists = Array(displayed.playlists.prefix(120))
                    displayed.nextPage = max(fresh.nextPage ?? 2, previous.nextPage ?? 2)
                    displayed.hasMore = displayed.playlists.count < 120
                    if !displayed.hasMore { displayed.nextPage = nil }
                }
                if pages[key] != displayed { pages[key] = displayed }
                checkAfter[key] = now().addingTimeInterval(300)
                return fresh
            } catch {
                try Task.checkCancellation()
                guard let previous = pages[key], !(force && mode == .personalizedPlaylists) else { throw error }
                checkAfter[key] = now().addingTimeInterval(30)
                return previous
            }
        }
        requests[key] = Request(id: id, task: task)
        _ = try await task.value
    }

    /// Append the next QQ feed page without replacing cards already on screen.
    public func loadMorePlaylists(client: MusicAPIClient, source: SourceConnection, scope: String) async throws {
        let mode = DiscoveryMode.personalizedPlaylists
        let key = key(scope: scope, sourceID: source.id, mode: mode, limit: mode.homeLimit!)
        if let pending = requests[key] { _ = try await pending.task.value; return }
        guard let previous = pages[key], previous.hasMore, let startPage = previous.nextPage else { return }
        let id = UUID()
        let task = Task {
            defer { if requests[key]?.id == id { requests[key] = nil } }
            var result = previous
            var seen = Set(previous.playlists.map(\.id))
            var addedTotal = 0
            var cursor = startPage
            var lastHasMore = false
            var nextCursor: Int? = nil
            let targetAdd = DiscoveryMode.personalizedLoadMoreMinimum
            let maxSpan = DiscoveryMode.personalizedLoadMoreMaxPageSpan
            for _ in 0..<3 {
                let fresh = try await client.discoverSource(id: source.id, mode: mode, limit: previous.limit,
                                                           allowsCachedFallback: false, page: cursor)
                try Task.checkCancellation()
                guard fresh.sessionVersion == source.version, fresh.offset == (cursor - 1) * previous.limit,
                      fresh.limit == previous.limit, fresh.playlists.count <= previous.limit,
                      !fresh.hasMore || (cursor + 1...min(50, cursor + maxSpan)).contains(fresh.nextPage ?? 0) else {
                    throw MusicAPIError(status: 502, code: "SOURCE_UNAVAILABLE")
                }
                let additions = fresh.playlists.filter { seen.insert($0.id).inserted }
                result.playlists = Array((result.playlists + additions).prefix(120))
                addedTotal += additions.count
                lastHasMore = fresh.hasMore
                nextCursor = fresh.nextPage
                if additions.isEmpty || !fresh.hasMore || result.playlists.count >= 120
                    || addedTotal >= targetAdd || fresh.playlists.count < targetAdd {
                    break
                }
                guard let next = fresh.nextPage else { break }
                cursor = next
            }
            result.hasMore = lastHasMore && addedTotal > 0 && result.playlists.count < 120
            result.nextPage = result.hasMore ? nextCursor : nil
            if pages[key] != result { pages[key] = result }
            return result
        }
        requests[key] = Request(id: id, task: task)
        _ = try await task.value
    }

    public func preview(client: MusicAPIClient, sourceID: String, scope: String, mode: DiscoveryMode) async throws
        -> SourceDiscovery
    {
        guard mode == .daily || mode == .guessLike else { throw MusicAPIError(status: 400, code: "INVALID_INPUT") }
        pruneDays()
        if scopeIDs[scope] == nil { scopeIDs[scope] = UUID() }
        let key = key(scope: scope, sourceID: sourceID, mode: mode)
        if let completed = completedDaily[key] { return completed }
        return try await page(client: client, key: key, mode: mode)
    }

    public func daily(client: MusicAPIClient, sourceID: String, scope: String) async throws -> SourceDiscovery {
        pruneDays()
        let scopeID = scopeIDs[scope] ?? UUID()
        scopeIDs[scope] = scopeID
        let initialKey = key(scope: scope, sourceID: sourceID, mode: .daily)
        if let completed = completedDaily[initialKey] { return completed }
        var result = try await page(client: client, key: initialKey, mode: .daily)
        guard scopeIDs[scope] == scopeID else { throw CancellationError() }
        let version = result.sessionVersion
        var seen = Set(result.tracks.map(\.id))
        var offset = result.limit
        while result.hasMore {
            guard offset <= 10_000, initialKey.day == QQRecommendationDay.key(for: now()) else {
                throw MusicAPIError(status: 409, code: "VERSION_CONFLICT")
            }
            let nextKey = Key(
                scope: scope, sourceID: sourceID, mode: DiscoveryMode.daily.rawValue,
                day: initialKey.day, offset: offset, limit: 20)
            let next = try await page(client: client, key: nextKey, mode: .daily)
            guard scopeIDs[scope] == scopeID else { throw CancellationError() }
            guard next.sessionVersion == version, next.dateKey == result.dateKey,
                next.tracks.allSatisfy({ seen.insert($0.id).inserted })
            else {
                pages = pages.filter { $0.key.scope != scope || $0.key.day != initialKey.day }
                throw MusicAPIError(status: 409, code: "VERSION_CONFLICT")
            }
            result.tracks.append(contentsOf: next.tracks)
            result.hasMore = next.hasMore
            offset += next.limit
        }
        try Task.checkCancellation()
        guard scopeIDs[scope] == scopeID, pages[initialKey] != nil,
            initialKey.day == QQRecommendationDay.key(for: now())
        else {
            throw CancellationError()
        }
        completedDaily[initialKey] = result
        return result
    }

    /// The three preview songs may seed playback once, even after leaving and returning to the page.
    public func takeRadioPreview(sourceID: String, scope: String) -> SourceDiscovery? {
        let initialKey = key(scope: scope, sourceID: sourceID, mode: .guessLike)
        guard !consumedRadio.contains(scope), let page = pages[initialKey] else { return nil }
        consumedRadio.insert(scope)
        return page
    }

    public func rememberRadioArtwork(scope: String, current: SourceTrack, next: SourceTrack?) {
        artwork[scope] = (current, next)
    }

    public func radioArtwork(scope: String) -> (current: SourceTrack, next: SourceTrack?)? { artwork[scope] }

    private func page(client: MusicAPIClient, key: Key, mode: DiscoveryMode) async throws -> SourceDiscovery {
        if let cached = pages[key] { return cached }
        if let pending = requests[key] { return try await pending.task.value }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            defer { if requests[key]?.id == id { requests[key] = nil } }
            let result = try await client.discoverSource(
                id: key.sourceID, mode: mode, offset: key.offset, limit: key.limit)
            try Task.checkCancellation()
            guard requests[key]?.id == id, key.day.isEmpty || key.day == QQRecommendationDay.key(for: now()) else {
                throw CancellationError()
            }
            guard let version = result.sessionVersion, version > 0,
                result.offset == key.offset, result.limit == key.limit,
                !result.tracks.isEmpty, result.tracks.count <= key.limit,
                Set(result.tracks.map(\.id)).count == result.tracks.count,
                !result.hasMore || result.tracks.count == key.limit,
                mode != .daily || result.dateKey == key.day,
                mode != .guessLike || !result.hasMore
            else { throw MusicAPIError(status: 502, code: "SOURCE_UNAVAILABLE") }
            pages[key] = result
            return result
        }
        requests[key] = Request(id: id, task: task)
        return try await task.value
    }
}
