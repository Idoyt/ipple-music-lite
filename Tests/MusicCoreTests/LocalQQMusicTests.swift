import Foundation
import XCTest
@testable import MusicCore

private final class LocalQQTestCredentials: SessionCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: StoredSessionCredential?
    func load(origin: String) throws -> StoredSessionCredential? { lock.withLock { value } }
    func save(_ credential: StoredSessionCredential, origin: String) throws { lock.withLock { value = credential } }
    func delete(origin: String) throws { lock.withLock { value = nil } }
}

private actor LocalQQFixture: QQMusicAPITransport {
    var requests: [QQMusicAPIRequest] = []
    var liked = false
    var likedAlbum = false
    var likedPlaylist = false
    var offline = false
    private var homeTitle = "First list"
    private var personalizedOverride: [Int: (ids: [String], nextPage: Int?)]?
    func setPersonalizedPages(_ pages: [Int: (ids: [String], nextPage: Int?)]) { personalizedOverride = pages }
    func setHomeTitle(_ title: String) { homeTitle = title }
    private var heldPath: String?
    private var heldResponse: CheckedContinuation<Void, Never>?
    private var holdWaiter: CheckedContinuation<Void, Never>?
    func setOffline(_ value: Bool) { offline = value }
    func hold(_ path: String) { heldPath = path }
    func waitUntilHeld() async {
        if heldResponse != nil { return }
        await withCheckedContinuation { holdWaiter = $0 }
    }
    func release() {
        heldPath = nil
        heldResponse?.resume()
        heldResponse = nil
    }
    func send(_ request: QQMusicAPIRequest) async throws -> JSONValue {
        requests.append(request)
        if request.path == heldPath {
            await withCheckedContinuation {
                heldResponse = $0
                holdWaiter?.resume()
                holdWaiter = nil
            }
        }
        if offline { throw MusicAPIError(status: 0, code: "NETWORK_ERROR") }
        let id = request.cookie?.contains("67890") == true ? "67890" : "12345"
        switch request.path {
        case "ipple/qq/login":
            let account = request.body?["code"].text.hasPrefix("second") == true ? "67890" : "12345"
            return .object(["state": .string("connected"), "account_id": .string(account), "nickname": .string("Fixture"),
                            "avatar_url": .string("https://q1.qlogo.cn/avatar/\(account)"),
                            "cookie": .string("uin=\(account); qm_keyst=TEST-MUSIC-KEY"),
                            "expires_at": .string("2030-01-01T00:00:00Z")])
        case "ipple/qq/session":
            return .object(["state": .string("connected"), "account_id": .string(id), "nickname": .string("Fixture")])
        case "getRecommend":
            let playlist: JSONValue = .object(["content_id": .string("123"), "title": .string(homeTitle)])
            let chart: JSONValue = .object(["topId": .string("7"), "title": .string("Chart"), "period": .string("01")])
            return .object([
                "recomPlaylist": .object(["data": .object(["v_hot": .array([playlist])])]),
                "new_song": .object(["data": .object(["songlist": .array([song("song1")])])]),
                "new_album": .object(["data": .object(["albums": .array([.object(["mid": .string("album1")])])])]),
                "toplist": .object(["data": .object(["group": .array([.object(["toplist": .array([chart])])])])]),
            ])
        case "getHotkey":
            return .object(["data": .object(["hotkey": .array([.object(["k": .string("hot")])])])])
        case "getSongInfo":
            return .object(["response": .object(["code": .integer(0), "songinfo": .object(["data": .object(["track_info": song(request.query["songmid"] ?? "song1")])])])])
        case "ipple/qq/similar-songs":
            guard request.query["songid"] == "5105986" else { throw MusicAPIError(status: 400, code: "INVALID_INPUT") }
            return .object(["items": .array([song("song1"), song("song2"), song("song2"), .null, song("song3")])])
        case "getMusicPlay":
            let mid = request.query["songmid"] ?? "song1"
            return .object(["response": .object(["code": .integer(0), "data": .object(["playUrl": .object([
                mid: .object(["url": .string("http://aqqmusic.tc.qq.com/fixture.mp3?vkey=short-lived")])])])])])
        case "getComments":
            guard request.query["id"] == "5105986", request.query["pagesize"] == "20" else {
                throw MusicAPIError(status: 400, code: "INVALID_INPUT")
            }
            let range = request.query["pagenum"] == "1" && request.query["rootcommentid"] == "root_20" ? 21...23 : 1...20
            let comments: [JSONValue] = range.map { index in
                var row: [String: JSONValue] = [
                    "rootcommentid": .string("root_\(index)"), "rootcommentcontent": .string("Comment \(index)"),
                    "nick": .string("Listener"), "time": .integer(1_700_000_000), "praisenum": .integer(5),
                ]
                if index == 1 { row["middlecommentcontent"] = .array([.object(["subcommentcontent": .string("Reply")])]) }
                if index == 2 {
                    row["rootcommentcontent"] = .string("")
                    row["pics"] = .array([.object(["url": .string("https://p.qpic.cn/comment.jpg")])])
                }
                return .object(row)
            }
            return .object(["response": .object(["code": .integer(0), "comment": .object([
                "commentlist": .array(comments), "commenttotal": .integer(23)])])])
        case "getAlbumInfo":
            let offset = Int(request.query["song_begin"] ?? "") ?? 0
            let rows = offset == 0 ? [song("a"), song("b")] : [song("c")]
            return .object(["code": .integer(0), "data": .object([
                "mid": .string("albumMid"), "name": .string("A"), "singername": .string("B"),
                "desc": .string(" One<br/>Two &amp; Three "), "song_begin": .integer(Int64(offset)),
                "total_song_num": .integer(3), "list": .array(rows),
            ])])
        case "ipple/qq/playlist-favorite":
            guard request.body?["playlist_id"].text == "8075" else { throw CancellationError() }
            if case .bool(let value) = request.body?["enabled"] { likedPlaylist = value }
            return .object(["liked": .bool(likedPlaylist)])
        case "ipple/qq/album-favorite":
            guard request.body?["album_id"].text == "albumMid" else { throw CancellationError() }
            if case .bool(let value) = request.body?["enabled"] { likedAlbum = value }
            return .object(["liked": .bool(likedAlbum)])
        case "ipple/qq/favorites":
            if request.body?["action"].text == "set" {
                guard request.body?["track_id"].text == "song1" else { throw MusicAPIError(status: 400, code: "INVALID_INPUT") }
                liked = request.body?["enabled"].flag == true
            }
            return .object(["liked": .object(["song1": .bool(liked)])])
        case "ipple/qq/library", "ipple/qq/recommendations":
            if request.query["kind"] == "personalized_playlists" {
                let page = Int(request.query["page"] ?? "1") ?? 1
                if let custom = personalizedOverride?[page] {
                    return .object([
                        "items": .array(custom.ids.map { .object([
                            "id": .string($0), "title": .string("List \($0)"), "subtitle": .string("For you"),
                            "cover": .string("https://qpic.y.qq.com/personal.jpg"),
                        ]) }),
                        "has_more": .bool(custom.nextPage != nil),
                        "next_page": custom.nextPage.map { .integer(Int64($0)) } ?? .null,
                    ])
                }
                let ids = page == 1 ? ["901", "902"] : page == 2 ? ["902", "903"] : ["901", "903"]
                return .object(["items": .array(ids.map { .object([
                    "id": .string($0), "title": .string(homeTitle), "subtitle": .string("For you"),
                    "cover": .string("https://qpic.y.qq.com/personal.jpg"),
                ]) }), "has_more": .bool(true), "next_page": .integer(Int64(page + 1))])
            }
            let offset = Int(request.query["offset"] ?? "0") ?? 0
            let limit = Int(request.query["limit"] ?? "50") ?? 50
            let end = min(30, offset + limit)
            let tracks = offset < end ? (offset..<end).map { song("song\($0 + 1)") } : []
            var value: [String: JSONValue] = ["items": .array(tracks), "total": .integer(30), "has_more": .bool(end < 30)]
            if request.query["kind"] == "playlists" {
                value = ["items": .array([.object(["tid": .string("8075"), "dirName": .string("List"),
                                                   "dirDesc": .string("Short preview")])]),
                         "total": .integer(1), "has_more": .bool(false)]
            }
            if request.query["kind"] == "playlist" {
                value["playlist"] = .object(["title": .string("List"), "desc": .string(" First<br/>Second &amp; third ")])
            }
            if request.query["kind"] == "favorites" {
                value["playlist"] = .object(["picurl": .string("https://p.qpic.cn/playlist-cover.jpg")])
            }
            if request.query["kind"] == "guess_like" { value["has_more"] = .bool(false) }
            if request.query["kind"] == "daily" { value["date_key"] = .string(QQRecommendationDay.key()) }
            return .object(value)
        case "getLyric":
            let word: JSONValue = .object(["text": .string("Hello"), "start_ms": .integer(1000), "duration_ms": .integer(1000)])
            let line: JSONValue = .object(["text": .string("Hello"), "start_ms": .integer(1000), "duration_ms": .integer(1000), "words": .array([word])])
            return .object(["response": .object([
                "lyric": .string("[00:01.00]Hello"), "trans": .string(Data("[00:01.00]你好".utf8).base64EncodedString()),
                "word_lines": .array([line])
            ])])
        default: throw MusicAPIError(status: 404, code: "UNEXPECTED_QQ_PATH")
        }
    }

    private func song(_ id: String) -> JSONValue {
        .object(["id": .integer(5105986), "mid": .string(id), "name": .string("Song \(id)"), "interval": .integer(120),
                 "album": .object(["name": .string("Album"), "mid": .string("album1")]),
                 "singer": .array([.object(["name": .string("Artist")])])])
    }
}

@MainActor
final class LocalQQMusicTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ipple-local-qq-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func client(_ root: URL, _ fixture: LocalQQFixture, _ credentials: LocalQQTestCredentials) -> MusicAPIClient {
        MusicAPIClient(localQQ: LocalQQMusicConfiguration(directory: root, credentials: credentials, transport: fixture) {
            throw MusicAPIError(status: 0, code: "SHOULD_NOT_CONTACT_HTTP_BACKEND")
        })
    }
    private func login(_ api: MusicAPIClient, second: Bool = false) async throws {
        let code = second ? "second-account-authorization" : "first-account-authorization"
        let candidate = try XCTUnwrap(QQSessionCandidate.authorizationCallback(from:
            URL(string: "https://y.qq.com/portal/wx_redirect.html?login_type=1&state=fixture-state&code=\(code)")!, expectedState: "fixture-state"))
        _ = try await api.loginQQ(candidate: candidate, clientDeviceID: UUID())
    }

    private func assertNoCredentialsOnDisk(_ root: URL) throws {
        for file in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)! {
            guard let file = file as? URL, file.pathExtension == "json" else { continue }
            XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("TEST-MUSIC-KEY"))
        }
    }

    func testSimilarSongsUseNumericSongIDAndKeepUniqueResultsInOrder() async throws {
        let fixture = LocalQQFixture()
        let api = client(try directory(), fixture, LocalQQTestCredentials())
        try await login(api)
        let similar = try await api.qqSimilarSongs(sourceID: "qq", trackID: "song1")
        XCTAssertEqual(similar.map(\.id), ["song2", "song3"])
        let imported = try await api.importSourceTrack(connectionID: "qq", trackID: "song2")
        XCTAssertEqual(imported.title, "Song song2")
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.path == "getSongInfo" }.map { $0.query["songmid"] }, ["song1"])
    }

    func testLibraryQueueHistoryAndCredentialsSurviveRestartLocally() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let track = try await api.importSourceTrack(connectionID: "qq", trackID: "song1")
        let playlist = try await api.createPlaylist(name: "Local playlist")
        _ = try await api.addPlaylistEntry(playlistID: playlist.id, trackID: track.id, version: playlist.version)
        _ = try await api.addHistory(trackID: track.id, positionMS: 2000)
        _ = try await api.putPlaybackSnapshot(trackID: track.id, positionMS: 2500, version: 0)
        let restored = client(root, fixture, credentials)
        let user = try await restored.restoreSession()
        XCTAssertEqual(user?.id, "qq:12345")
        let tracks = try await restored.libraryTracks(), lists = try await restored.playlists()
        let history = try await restored.playHistory(), snapshot = try await restored.playbackSnapshot()
        XCTAssertEqual(tracks.items.map(\.id), ["song1"])
        XCTAssertEqual(lists.items.first?.entries.first?.trackID, "song1")
        XCTAssertEqual(history.items.first?.trackID, "song1")
        XCTAssertEqual(snapshot.positionMS, 2500)
        try assertNoCredentialsOnDisk(root)
        let requests = await fixture.requests
        XCTAssertFalse(requests.contains { $0.path.hasPrefix("api/v1") })
    }

    func testErasingLocalLibraryMigratesLegacyFolderAndPreservesOtherAccount() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        let legacy = root.appendingPathComponent("accounts/12345")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: legacy.appendingPathComponent("history.json"))
        try await login(api)
        let firstKey = try await api.localLibraryRemovalKey()
        let selected = root.appendingPathComponent("accounts/" + firstKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: selected.appendingPathComponent("history.json").path))
        try await api.logout()
        try await login(api, second: true)
        let secondKey = try await api.localLibraryRemovalKey()
        try await api.logout()
        try await api.eraseLocalLibrary(key: firstKey)
        try await api.eraseLocalLibrary(key: firstKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selected.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("accounts/" + secondKey).path))
    }

    func testDiscoveryRestoresHomeCardsAndHotwordsWithoutRefetching() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let cache = RecommendationCache()
        let modes: [DiscoveryMode] = [.recommendations, .personalizedPlaylists, .guessLike, .daily, .hotwords]
        for mode in modes { try await cache.refreshHome(client: api, source: source, scope: "a", mode: mode) }
        let home = try XCTUnwrap(cache.displayedPage(sourceID: "qq", scope: "a", mode: .recommendations))
        XCTAssertEqual(home.playlists.map(\.title), ["First list"])
        XCTAssertEqual(home.charts.map(\.id), ["7"])
        XCTAssertEqual(home.albums.map(\.id), ["album1"])
        XCTAssertEqual(home.tracks.map(\.id), ["song1"])
        let restored = client(root, fixture, credentials), next = RecommendationCache()
        _ = try await restored.restoreSession()
        await fixture.setOffline(true)
        let before = await fixture.requests.count
        for mode in modes {
            try await next.refreshHome(client: restored, source: source, scope: "a", mode: mode)
            try await next.refreshHome(client: restored, source: source, scope: "a", mode: mode)
            XCTAssertEqual(next.displayedPage(sourceID: "qq", scope: "a", mode: mode),
                           cache.displayedPage(sourceID: "qq", scope: "a", mode: mode))
        }
        let after = await fixture.requests.count
        XCTAssertEqual(after, before)
        XCTAssertEqual(next.takeRadioPreview(sourceID: "qq", scope: "a")?.tracks.count, 3)
        await fixture.setOffline(false)
        _ = try await restored.discoverSource(id: "qq", mode: .guessLike, limit: 20)
        let radio = await fixture.requests.filter { $0.query["kind"] == "guess_like" }
        XCTAssertEqual(radio.map { $0.query["limit"] }, ["3", "20"])
        try await restored.logout()
        try await login(restored, second: true)
        let other = try await restored.getSource(id: "qq")
        for mode in [DiscoveryMode.recommendations, .personalizedPlaylists, .guessLike, .hotwords] {
            let wrongScope = await restored.cachedDiscovery(source: source, mode: mode)
            let otherCache = await restored.cachedDiscovery(source: other, mode: mode)
            XCTAssertNil(wrongScope)
            XCTAssertNil(otherCache)
        }
    }

    func testStaleHomeStaysVisibleDuringOneRefreshAndSurvivesFailure() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        _ = try await api.discoverSource(id: "qq", mode: .recommendations, limit: 12)
        var now = Date().addingTimeInterval(600)
        let cache = RecommendationCache(now: { now })
        func displayedTitle() -> String? {
            cache.displayedPage(sourceID: source.id, scope: "a", mode: .recommendations)?.playlists.first?.title
        }
        await fixture.setHomeTitle("Updated list")
        await fixture.hold("getRecommend")
        let first = Task { try await cache.refreshHome(client: api, source: source, scope: "a", mode: .recommendations) }
        await fixture.waitUntilHeld()
        XCTAssertEqual(displayedTitle(), "First list")
        let second = Task { try await cache.refreshHome(client: api, source: source, scope: "a", mode: .recommendations) }
        await Task.yield()
        await fixture.release()
        try await first.value
        try await second.value
        XCTAssertEqual(displayedTitle(), "Updated list")
        let requests = await fixture.requests.filter { $0.path == "getRecommend" }
        XCTAssertEqual(requests.count, 2)
        let success = await api.cachedDiscovery(source: source, mode: .recommendations)
        await fixture.setOffline(true)
        now = now.addingTimeInterval(301)
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .recommendations)
        XCTAssertEqual(displayedTitle(), "Updated list")
        let retained = await api.cachedDiscovery(source: source, mode: .recommendations)
        XCTAssertEqual(retained?.checkedAt, success?.checkedAt)
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .recommendations)
        let offlineRequests = await fixture.requests.filter { $0.path == "getRecommend" }
        XCTAssertEqual(offlineRequests.count, 3)
    }

    func testSigningOutDuringHomeRefreshDiscardsTheOldReply() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let cache = RecommendationCache()
        await fixture.hold("getRecommend")
        let loading = Task { try await cache.refreshHome(client: api, source: source, scope: "a", mode: .recommendations) }
        await fixture.waitUntilHeld()
        cache.clear()
        try await api.logout()
        try await login(api, second: true)
        let other = try await api.getSource(id: "qq")
        await fixture.release()
        do {
            try await loading.value
            XCTFail("A discarded account request completed")
        } catch is CancellationError {}
        XCTAssertNil(cache.displayedPage(sourceID: "qq", scope: "a", mode: .recommendations))
        let snapshot = await api.cachedDiscovery(source: other, mode: .recommendations)
        XCTAssertNil(snapshot)
    }

    func testPersonalizedPlaylistsAppendDeduplicateAndPreserveTheDiskPreview() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let cache = RecommendationCache()
        func shown() -> SourceDiscovery? { cache.displayedPage(sourceID: "qq", scope: "a", mode: .personalizedPlaylists) }
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists)
        XCTAssertEqual(shown()?.playlists.map(\.id), ["901", "902"])
        await fixture.hold("ipple/qq/recommendations")
        let paging = Task { try await cache.loadMorePlaylists(client: api, source: source, scope: "a") }
        await fixture.waitUntilHeld()
        XCTAssertEqual(shown()?.playlists.map(\.id), ["901", "902"])
        let joined = Task { try await cache.loadMorePlaylists(client: api, source: source, scope: "a") }
        await Task.yield()
        await fixture.release()
        try await paging.value
        try await joined.value
        XCTAssertEqual(shown()?.playlists.map(\.id), ["901", "902", "903"])
        XCTAssertEqual(shown()?.nextPage, 3)
        let saved = await api.cachedDiscovery(source: source, mode: .personalizedPlaylists)
        XCTAssertEqual(saved?.page.playlists.map(\.id), ["901", "902"])
        XCTAssertEqual(saved?.page.nextPage, 2)
        try await cache.loadMorePlaylists(client: api, source: source, scope: "a")
        XCTAssertEqual(shown()?.hasMore, false)
        XCTAssertNil(shown()?.nextPage)
        let before = await fixture.requests.count
        try await cache.loadMorePlaylists(client: api, source: source, scope: "a")
        let after = await fixture.requests.count
        XCTAssertEqual(after, before)
        let pages = await fixture.requests.filter { $0.query["kind"] == "personalized_playlists" }.map { $0.query["page"] }
        XCTAssertEqual(pages, ["1", "2", "3"])
    }

    func testPersonalizedPlaylistsInitialMinimumSixteenAndLoadMoreMinimumEight() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let initialIDs = (1...18).map { String(1000 + $0) }
        // First load-more batch has 8 items but 3 overlap with initial -> only 5 new (< 8),
        // so RecommendationCache tops up with the next batch to deliver >= 8 new playlists.
        let batch2IDs = ["1001", "1002", "1003"] + (19...23).map { String(1000 + $0) }
        let batch3IDs = (24...31).map { String(1000 + $0) }
        await fixture.setPersonalizedPages([
            1: (ids: initialIDs, nextPage: 4),
            4: (ids: batch2IDs, nextPage: 6),
            6: (ids: batch3IDs, nextPage: 8),
        ])
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let cache = RecommendationCache()
        func shown() -> SourceDiscovery? { cache.displayedPage(sourceID: "qq", scope: "a", mode: .personalizedPlaylists) }

        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists)
        XCTAssertEqual(shown()?.playlists.count, 18)
        XCTAssertEqual(shown()?.nextPage, 4)

        try await cache.loadMorePlaylists(client: api, source: source, scope: "a")
        // 18 initial + 5 new from page 4 + 8 new from page 6 = 31 (added 13 >= 8)
        XCTAssertEqual(shown()?.playlists.count, 31)
        XCTAssertEqual(shown()?.nextPage, 8)
        XCTAssertEqual(shown()?.hasMore, true)

        let reqs = await fixture.requests.filter { $0.query["kind"] == "personalized_playlists" }
        XCTAssertEqual(reqs.map { $0.query["page"] }, ["1", "4", "6"])
        XCTAssertEqual(reqs.map { $0.query["min_items"] }, ["16", "8", "8"])
    }

    func testPersonalizedSilentRefreshAndBatchChangeKeepContentOnFailure() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        _ = try await api.discoverSource(id: "qq", mode: .personalizedPlaylists, limit: 24)
        var now = Date().addingTimeInterval(600)
        let cache = RecommendationCache(now: { now })
        func shown() -> SourceDiscovery? { cache.displayedPage(sourceID: "qq", scope: "a", mode: .personalizedPlaylists) }
        await fixture.setHomeTitle("New recommendations")
        await fixture.hold("ipple/qq/recommendations")
        let refresh = Task { try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists) }
        await fixture.waitUntilHeld()
        XCTAssertEqual(shown()?.playlists.first?.title, "First list")
        await fixture.release()
        try await refresh.value
        XCTAssertEqual(shown()?.playlists.first?.title, "New recommendations")
        try await cache.loadMorePlaylists(client: api, source: source, scope: "a")
        XCTAssertEqual(shown()?.playlists.count, 3)
        await fixture.setHomeTitle("Background update")
        now = now.addingTimeInterval(301)
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists)
        XCTAssertEqual(shown()?.playlists.first?.title, "Background update")
        XCTAssertEqual(shown()?.playlists.count, 3)
        let saved = await api.cachedDiscovery(source: source, mode: .personalizedPlaylists)
        let previous = shown()
        await fixture.setOffline(true)
        now = now.addingTimeInterval(301)
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists)
        XCTAssertEqual(shown(), previous)
        do {
            try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists, force: true)
            XCTFail("An explicit failed batch change should report failure")
        } catch {}
        XCTAssertEqual(shown(), previous)
        let retained = await api.cachedDiscovery(source: source, mode: .personalizedPlaylists)
        XCTAssertEqual(retained?.checkedAt, saved?.checkedAt)
        await fixture.setOffline(false)
        await fixture.setHomeTitle("Changed batch")
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists, force: true)
        XCTAssertEqual(shown()?.playlists.first?.title, "Changed batch")
        XCTAssertEqual(shown()?.playlists.count, 2)
        XCTAssertEqual(shown()?.nextPage, 2)
    }

    func testSigningOutDuringPersonalizedPaginationDiscardsTheOldAccount() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let cache = RecommendationCache()
        try await cache.refreshHome(client: api, source: source, scope: "a", mode: .personalizedPlaylists)
        await fixture.hold("ipple/qq/recommendations")
        let loading = Task { try await cache.loadMorePlaylists(client: api, source: source, scope: "a") }
        await fixture.waitUntilHeld()
        cache.clear()
        try await api.logout()
        try await login(api, second: true)
        let other = try await api.getSource(id: "qq")
        await fixture.release()
        do { try await loading.value; XCTFail("Old account page must be discarded") } catch is CancellationError {}
        XCTAssertNil(cache.displayedPage(sourceID: "qq", scope: "a", mode: .personalizedPlaylists))
        let snapshot = await api.cachedDiscovery(source: other, mode: .personalizedPlaylists)
        XCTAssertNil(snapshot)
    }

    func testDailyPagingCachesAcrossClientRestart() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let daily = try await api.dailyRecommendations(id: "qq")
        XCTAssertEqual(daily.tracks.count, 30)
        let firstRequests = await fixture.requests.filter { $0.path == "ipple/qq/recommendations" }
        XCTAssertEqual(firstRequests.map { $0.query["limit"] }, ["3", "20", "20"])
        let restored = client(root, fixture, credentials)
        _ = try await restored.restoreSession()
        let cached = try await restored.dailyRecommendations(id: "qq")
        XCTAssertEqual(cached, daily)
        let after = await fixture.requests.filter { $0.path == "ipple/qq/recommendations" }
        XCTAssertEqual(after.count, 3)
    }

    func testAccountCollectionPreviewRestoresWithoutUpstreamRequest() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let page = try await api.qqLibrary(sourceID: "qq", kind: .favorites)
        let playlists = try await api.qqLibrary(sourceID: "qq", kind: .playlists)
        await fixture.setOffline(true)
        let restored = client(root, fixture, credentials)
        _ = try await restored.restoreSession()
        let before = await fixture.requests.count
        let songsPreview = await restored.cachedQQCollection(source: source, kind: .favorites)
        let listPreview = await restored.cachedQQCollection(source: source, kind: .playlists)
        XCTAssertEqual(songsPreview?.page, page)
        XCTAssertEqual(listPreview?.page, playlists)
        let after = await fixture.requests.count
        XCTAssertEqual(after, before)
        do {
            _ = try await restored.qqLibrary(sourceID: "qq", kind: .favorites, allowsCachedFallback: false)
            XCTFail("A failed upstream check must not renew the cached timestamp")
        } catch {}
        await fixture.setOffline(false)
        try await restored.logout()
        try await login(restored, second: true)
        let other = try await restored.getSource(id: "qq")
        let crossAccount = await restored.cachedQQCollection(source: source, kind: .favorites)
        let otherPreview = await restored.cachedQQCollection(source: other, kind: .favorites)
        XCTAssertNil(crossAccount)
        XCTAssertNil(otherPreview)
    }

    func testConfirmedRemovalUpdatesExistingDiskPreview() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        _ = try await api.setQQFavorite(sourceID: "qq", trackID: "song1", enabled: true, sessionVersion: source.version)
        let page = try await api.qqLibrary(sourceID: "qq", kind: .favorites)
        let designatedCover = try XCTUnwrap(page.playlist?.coverID)
        _ = try await api.setQQFavorite(sourceID: "qq", trackID: "song1", enabled: false, sessionVersion: source.version)
        let preview = await api.cachedQQCollection(source: source, kind: .favorites)
        XCTAssertEqual(preview?.page.tracks.first?.id, "song2")
        XCTAssertEqual(preview?.page.total, 29)
        XCTAssertEqual(preview?.page.playlist?.coverID, designatedCover)
        XCTAssertLessThan(try XCTUnwrap(preview?.checkedAt), Date().addingTimeInterval(-300))
    }

    func testPlaylistDescriptionSurvivesDetailMappingAndOfflinePreview() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let lists = try await api.qqLibrary(sourceID: source.id, kind: .playlists)
        let summary = try XCTUnwrap(lists.playlists.first)
        XCTAssertEqual(summary.description, "Short preview")
        let details = try await api.qqLibrary(sourceID: source.id, kind: .playlist, playlistID: summary.id)
        XCTAssertEqual(details.playlist?.description, "First\nSecond & third")
        await fixture.setOffline(true)
        let restored = client(root, fixture, credentials)
        _ = try await restored.restoreSession()
        let preview = await restored.cachedQQCollection(source: source, kind: .playlist, playlistID: summary.id)
        XCTAssertEqual(preview?.page.playlist?.description, details.playlist?.description)
        let legacy = Data(#"{"id":"8075","name":"List","kind":"playlist","trackCount":30}"#.utf8)
        XCTAssertNil(try MusicJSON.decoder().decode(QQPlaylistSummary.self, from: legacy).description)
    }

    func testPlaylistFavoriteIsIsolatedFromSongAndAlbumFavorites() async throws {
        let api = client(try directory(), LocalQQFixture(), LocalQQTestCredentials())
        try await login(api)
        let source = try await api.getSource(id: "qq")
        for enabled in [true, false] {
            let saved = try await api.setQQPlaylistFavorite(source: source, playlistID: "8075", enabled: enabled)
            let read = try await api.isQQPlaylistFavorite(sourceID: source.id, playlistID: "8075")
            XCTAssertEqual(saved, enabled)
            XCTAssertEqual(read, enabled)
            let song = try await api.qqFavoriteState(sourceID: "qq", ids: ["song1"])
            let album = try await api.isQQAlbumFavorite(sourceID: "qq", albumID: "albumMid")
            XCTAssertEqual(song.liked["song1"], false)
            XCTAssertFalse(album)
        }
        try await login(api, second: true)
        do {
            _ = try await api.setQQPlaylistFavorite(source: source, playlistID: "8075", enabled: true)
            XCTFail("A stale page must not favorite a playlist for another account")
        } catch let error as MusicAPIError { XCTAssertEqual(error.code, "VERSION_CONFLICT") }
    }

    func testAlbumDetailsAndAccountScopedAlbumFavorite() async throws {
        let api = client(try directory(), LocalQQFixture(), LocalQQTestCredentials())
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let album = try await api.sourceAlbum(id: source.id, resourceID: "albumMid")
        XCTAssertEqual(album.artist, "B")
        XCTAssertEqual(album.description, "One\nTwo & Three")
        XCTAssertEqual(album.tracks?.map(\.id), ["a", "b", "c"])
        XCTAssertNil(LocalQQMapping.album(.object([:])).description)
        for target in [true, false] {
            let saved = try await api.setQQAlbumFavorite(source: source, albumID: album.id, enabled: target)
            let confirmed = try await api.isQQAlbumFavorite(sourceID: source.id, albumID: album.id)
            XCTAssertEqual(saved, target)
            XCTAssertEqual(confirmed, target)
        }
        try await login(api, second: true)
        do {
            _ = try await api.setQQAlbumFavorite(source: source, albumID: album.id, enabled: true)
            XCTFail("A stale album page must not mutate the next account")
        } catch let error as MusicAPIError { XCTAssertEqual(error.code, "VERSION_CONFLICT") }
    }

    func testFavoriteWritesAndMediaUseQQDependency() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let state = try await api.setQQFavorite(sourceID: "qq", trackID: "song1", enabled: true, sessionVersion: source.version)
        XCTAssertEqual(state.liked["song1"], true)
        let checked = try await api.qqFavoriteState(sourceID: "qq", ids: ["song1"])
        XCTAssertEqual(checked.liked["song1"], true)
        XCTAssertEqual(checked.sessionVersion, source.version)
        let imported = try await api.importSourceTrack(connectionID: "qq", trackID: "song1")
        let resource = try await api.resolveLibraryTrack(id: imported.id)
        XCTAssertEqual(resource.url.scheme, "https")
        XCTAssertEqual(resource.url.host, "aqqmusic.tc.qq.com")
        XCTAssertTrue(resource.cookies.isEmpty)
        let lyrics = try await api.sourceLyrics(id: "qq", resourceID: "song1")
        XCTAssertEqual(lyrics.translation, "[00:01.00]你好")
        XCTAssertEqual(lyrics.lines?.first?.words.first?.text, "Hello")
    }

    func testCommentPagesUseNumericSongIDAndQQCursor() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let first = try await api.qqSongComments(sourceID: "qq", trackID: "song1")
        XCTAssertEqual(first.items.count, 20)
        XCTAssertEqual(first.total, 23)
        XCTAssertEqual(first.items.first?.text, "Comment 1")
        XCTAssertEqual(first.items[1].text, "")
        XCTAssertEqual(first.items[1].images?.first?.absoluteString, "https://p.qpic.cn/comment.jpg")
        XCTAssertEqual(first.items.first?.author, "Listener")
        XCTAssertEqual(first.items.first?.likeCount, 5)
        XCTAssertEqual(first.items.first?.postedAt, Date(timeIntervalSince1970: 1_700_000_000))
        let cursor = try XCTUnwrap(first.next)
        let second = try await api.qqSongComments(sourceID: "qq", trackID: "song1", after: cursor)
        XCTAssertEqual(second.items.map(\.id), ["root_21", "root_22", "root_23"])
        XCTAssertNil(second.next)
        XCTAssertEqual(second.total, 23)
        let requests = await fixture.requests.filter { $0.path == "getComments" }
        XCTAssertNil(requests.first?.query["pagenum"])
        XCTAssertTrue(requests.allSatisfy { $0.cookie?.contains("uin=12345") == true })
    }

    func testAvatarSurvivesLoginOfflineRestoreAndMissingSessionAvatar() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let session = try await api.qqSession(sourceID: "qq")
        XCTAssertEqual(session.avatarURL?.absoluteString, "https://q1.qlogo.cn/avatar/12345")
        await fixture.setOffline(true)
        let restored = try await client(root, fixture, credentials).restoreSession()
        XCTAssertEqual(restored?.avatarURL?.absoluteString, "https://q1.qlogo.cn/avatar/12345")
        let old = Data(#"{"accountId":"12345","nickname":"Old","cookie":"uin=12345; qm_keyst=fixture","expiresAt":"2030-01-01T00:00:00Z"}"#.utf8)
        XCTAssertNil(try MusicJSON.decoder().decode(LocalQQCredential.self, from: old).avatarURL)
    }

    func testAccountIsolationLogoutAndOfflineRestore() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        _ = try await api.importSourceTrack(connectionID: "qq", trackID: "song1")
        await fixture.setOffline(true)
        let offline = client(root, fixture, credentials)
        let user = try await offline.restoreSession()
        XCTAssertEqual(user?.id, "qq:12345")
        let saved = try await offline.libraryTracks()
        XCTAssertEqual(saved.items.count, 1)
        await fixture.setOffline(false)
        try await login(api, second: true)
        let other = try await api.libraryTracks()
        XCTAssertTrue(other.items.isEmpty)
        try await api.logout()
        let loggedOut = client(root, fixture, credentials)
        let absent = try await loggedOut.restoreSession()
        XCTAssertNil(absent)
    }

    func testTypedLocalLibraryMutationsPreservePagingAndOptionalFields() async throws {
        let root = try directory(), fixture = LocalQQFixture(), credentials = LocalQQTestCredentials()
        let api = client(root, fixture, credentials)
        try await login(api)
        let first = try await api.createLibraryTrack(LibraryTrackInput(title: "First"))
        let second = try await api.createLibraryTrack(
            LibraryTrackInput(title: "Second", artists: ["Artist"], album: "Album", durationMS: 12_345))
        XCTAssertEqual(first.artists, [])
        XCTAssertEqual(first.album, "")
        XCTAssertEqual(first.durationMS, 0)
        let changed = try await api.updateLibraryTrack(id: second.id, patch: LibraryTrackPatch(title: "Updated"))
        XCTAssertEqual(changed.title, "Updated")
        XCTAssertEqual(changed.artists, ["Artist"])
        XCTAssertEqual(changed.album, "Album")
        XCTAssertEqual(changed.durationMS, 12_345)
        let page = try await api.libraryTracks(offset: 1, limit: 1)
        XCTAssertEqual(page.items.map(\.id), [second.id])
        XCTAssertEqual(page.offset, 1)
        XCTAssertFalse(page.hasMore)
        try await api.setFavorite(trackID: second.id, enabled: true)
        let favorites = try await api.favorites()
        XCTAssertEqual(favorites.items.map(\.id), [second.id])
        let playlist = try await api.createPlaylist(name: "Playlist", description: "Keep description")
        let withFirst = try await api.addPlaylistEntry(playlistID: playlist.id, trackID: first.id, version: playlist.version)
        let withBoth = try await api.addPlaylistEntry(playlistID: playlist.id, trackID: second.id, version: withFirst.version)
        let reversed = try await api.reorderPlaylistEntries(
            playlistID: playlist.id, entryIDs: withBoth.entries.reversed().map(\.id), version: withBoth.version)
        XCTAssertEqual(reversed.entries.map(\.trackID), [second.id, first.id])
        let renamed = try await api.updatePlaylist(id: playlist.id, patch: PlaylistPatch(name: "Renamed"))
        XCTAssertEqual(renamed.name, "Renamed")
        XCTAssertEqual(renamed.description, "Keep description")
        let removed = try await api.deletePlaylistEntry(
            playlistID: playlist.id, entryID: reversed.entries[0].id, version: renamed.version)
        XCTAssertEqual(removed.entries.map(\.trackID), [first.id])
        try await api.deletePlaylist(id: playlist.id, version: removed.version)
        try await api.deleteLibraryTrack(id: first.id, version: first.version)
        let lists = try await api.playlists(), remaining = try await api.libraryTracks()
        XCTAssertTrue(lists.items.isEmpty)
        XCTAssertEqual(remaining.items.map(\.id), [second.id])
        try await api.acknowledgeSync(cursor: "0")

    }

    func testTypedQQImportSupportsBothPageConsumersAndRejectsStaleVersion() async throws {
        let api = client(try directory(), LocalQQFixture(), LocalQQTestCredentials())
        try await login(api)
        let source = try await api.getSource(id: "qq")
        let first = try await api.importQQPage(
            sourceID: "qq", input: QQImportPageInput(kind: .favorites, offset: 0, limit: 3, sessionVersion: source.version))
        XCTAssertEqual(first.map(\.id), ["song1", "song2", "song3"])
        let next = try await api.prepareQQPlaybackPage(
            sourceID: "qq", input: QQImportPageInput(kind: .favorites, offset: 3, limit: 3, sessionVersion: source.version))
        XCTAssertEqual(next.items.map(\.id), ["song4", "song5", "song6"])
        XCTAssertEqual(next.offset, 3)
        XCTAssertEqual(next.limit, 3)
        XCTAssertEqual(next.total, 30)
        XCTAssertEqual(next.sessionVersion, source.version)
        XCTAssertTrue(next.hasMore)
        do {
            _ = try await api.prepareQQPlaybackPage(
                sourceID: "qq", input: QQImportPageInput(kind: .favorites, offset: 6, limit: 3, sessionVersion: source.version + 1))
            XCTFail("Stale session must fail")
        } catch let error as MusicAPIError {
            XCTAssertEqual(error.code, "VERSION_CONFLICT")
        }
        let saved = try await api.libraryTracks()
        XCTAssertEqual(saved.items.count, 6)
    }

    func testTypedLocalRequestCannotReturnOldAccountDataAfterLogout() async throws {
        let fixture = LocalQQFixture()
        let api = client(try directory(), fixture, LocalQQTestCredentials())
        try await login(api)
        await fixture.hold("getSongInfo")
        let pending = Task { try await api.sourceTrack(id: "qq", resourceID: "song1") }
        await fixture.waitUntilHeld()
        try await api.logout()
        await fixture.release()
        do {
            _ = try await pending.value
            XCTFail("An old account response must not be returned")
        } catch is CancellationError {
        } catch let error as MusicAPIError {
            XCTAssertEqual(error.code, "CANCELLED")
        }
        try await login(api, second: true)
        let library = try await api.libraryTracks()
        XCTAssertTrue(library.items.isEmpty)
    }
}
