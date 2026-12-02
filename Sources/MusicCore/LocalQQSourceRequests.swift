import CryptoKit
import Foundation

extension LocalQQMusicService {
    func cacheFile(_ key: String) -> String {
        "qq-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    func remember(_ tracks: [SourceTrack]) throws {
        guard repository != nil else { return }
        var changed = false
        for track in tracks where !track.id.isEmpty {
            if repository!.metadata[track.id] != track {
                repository!.metadata[track.id] = track
                changed = true
            }
        }
        if changed {
            try repository!.write(repository!.metadata, to: "catalog.json")
        }
    }

    func track(_ id: String) async throws -> SourceTrack {
        if let cached = repository?.metadata[id] { return cached }
        let result = try await qq("getSongInfo", query: ["songmid": id])
        let track = LocalQQMapping.track(result.at("songinfo", "data", "track_info"))
        guard !track.id.isEmpty else { throw failure(404, "NOT_FOUND") }
        try remember([track])
        return track
    }

    func numericSongID(_ mid: String) async throws -> Int64 {
        let info = try await qq("getSongInfo", query: ["songmid": mid])
        let songID = info.at("songinfo", "data", "track_info").first("id", "songid").integer
        guard songID > 0 else { throw failure(404, "NOT_FOUND") }
        return songID
    }

    func similarSongs(_ mid: String) async throws -> [SourceTrack] {
        let songID = try await numericSongID(mid)
        let result = try await qq("ipple/qq/similar-songs", query: ["songid": String(songID)])
        var seen = Set([mid])
        let tracks = result["items"].list.map(LocalQQMapping.track).filter {
            !$0.id.isEmpty && !$0.title.isEmpty && seen.insert($0.id).inserted
        }
        if !tracks.isEmpty { try remember(tracks) }
        return tracks
    }

    func resolve(_ id: String, quality: String?) async throws -> SourcePlayback {
        let quality = switch quality {
        case nil, "", "original": "128"
        case let value?: value
        }
        guard ["128", "320", "m4a", "ape", "flac"].contains(quality) else { throw failure(400, "UNSUPPORTED") }
        let response = try await qq("getMusicPlay", query: ["songmid": id, "quality": quality])
        let raw = response.at("data", "playUrl")[id]["url"].text
        guard var parts = URLComponents(string: raw),
            ["http", "https"].contains(parts.scheme ?? ""), parts.host == "aqqmusic.tc.qq.com",
            parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil
        else { throw failure(422, "NO_PLAYBACK") }
        parts.scheme = "https"
        return SourcePlayback(connectionID: "qq", sourceTrackID: id, streamURL: parts.url!.absoluteString,
                              expiresAt: Date().addingTimeInterval(3600),
                              contentType: quality == "flac" ? "audio/flac" : quality == "m4a" ? "audio/mp4" : "audio/mpeg",
                              canSeek: true)
    }

    private func collectionFile(version: Int64, kind: String, playlistID: String?, offset: Int, limit: Int) -> String {
        cacheFile("collection:\(version):\(kind):\(playlistID ?? ""):\(offset):\(limit)")
    }

    private func savedCollectionPage(_ file: String) throws -> QQLibraryPage? {
        guard var page = try repository?.read(file, as: QQLibraryPage.self) else { return nil }
        // Older local favorite edits copied the first song's album ID over the playlist cover.
        if page.locallyEdited == true, page.playlist?.kind == "favorites",
           let id = page.playlist?.coverID, id == page.tracks.first?.coverID {
            page.playlist?.coverID = nil
        }
        if page.hasMore, Int64(page.offset + page.limit) >= page.total
            || (page.offset > 0 && page.tracks.isEmpty && page.playlists.isEmpty)
        {
            page.hasMore = false
        }
        return page
    }

    func collectionPreview(source expected: SourceConnection, kind: QQLibraryKind, playlistID: String?,
                           limit: Int) -> QQCollectionPreview? {
        guard let repository, let current = try? source(), current.id == expected.id,
              current.ownerID == expected.ownerID, current.version == expected.version else { return nil }
        let file = collectionFile(version: current.version, kind: kind.rawValue, playlistID: playlistID, offset: 0, limit: limit)
        guard let page = try? savedCollectionPage(file),
              page.offset == 0, page.limit == limit, page.sessionVersion == current.version else { return nil }
        let url = repository.directory.appendingPathComponent(file)
        let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let legacyDetail = kind != .playlists && page.playlist?.description == nil
        let checkedAt = page.locallyEdited == true || legacyDetail ? Date.distantPast : date ?? .distantPast
        return QQCollectionPreview(page: page, checkedAt: checkedAt)
    }

    // Update the existing account's on-disk preview even when Favorites hasn't been opened.
    private func updateFavoritePreview(id: String, liked: Bool) {
        guard let repository else { return }
        let file = collectionFile(version: repository.library.sessionVersion, kind: "favorites",
                                  playlistID: nil, offset: 0, limit: 50)
        guard var page = try? savedCollectionPage(file) else { return }
        if liked {
            guard !page.tracks.contains(where: { $0.id == id }), let track = repository.metadata[id] else { return }
            page.tracks.insert(track, at: 0)
            page.total += 1
            if page.tracks.count > page.limit { page.tracks.removeLast() }
        } else {
            page.tracks.removeAll { $0.id == id }
            page.total = max(0, page.total - 1)
        }
        page.hasMore = page.total > page.tracks.count && (page.hasMore || page.total > page.limit)
        page.playlist?.trackCount = page.total
        // Local edits can move the upstream page boundary. Verify it before appending on restart.
        page.locallyEdited = true
        try? repository.write(page, to: file)
    }

    func collection(_ parameters: [String: String]) async throws -> QQLibraryPage {
        let kind = parameters["kind"] ?? "favorites"
        let offset = max(0, Int(parameters["offset"] ?? "0") ?? 0)
        let limit = max(1, min(100, Int(parameters["limit"] ?? "50") ?? 50))
        let version = repository!.library.sessionVersion
        let requestGeneration = generation
        let revision = favoriteRevision
        let key = collectionFile(version: version, kind: kind, playlistID: parameters["playlist_id"], offset: offset, limit: limit)
        var query = parameters
        let allowFallback = query.removeValue(forKey: "fresh") == nil
        let result: JSONValue
        do { result = try await qq("ipple/qq/library", query: query) }
        catch {
            guard requestGeneration == generation, !Task.isCancelled else { throw CancellationError() }
            if allowFallback, (error as? MusicAPIError)?.status != 401,
                let cached = try savedCollectionPage(key) { return cached }
            throw error
        }
        guard kind != "favorites" || revision == favoriteRevision else { throw CancellationError() }
        let rawItems = result["items"].list
        let total = result["total"].integer
        let hasMore = result["has_more"].flag && !rawItems.isEmpty && Int64(offset + limit) < total
        var page = QQLibraryPage(playlists: [], tracks: [], playlist: nil, offset: offset, limit: limit,
                                 total: total, hasMore: hasMore, sessionVersion: version)
        if kind == "playlists" {
            page.playlists = result["items"].list.compactMap { value in
                let liked = value.first("dirId", "dirid").integer == 201
                let id = liked ? "liked" : value.first("tid", "dissid", "disstid", "id").text
                guard !id.isEmpty else { return nil }
                return QQPlaylistSummary(id: id, name: value.first("dirName", "diss_name", "dissname", "name", "title").text,
                                         kind: liked ? "favorites" : "created", trackCount: value.first("songNum", "song_cnt", "songnum", "total_song_num", "song_count").integer,
                                         coverID: LocalQQMapping.imageID(value.first("picUrl", "picurl", "diss_cover", "logo", "cover").text),
                                         description: LocalQQMapping.collectionDescription(value) ?? "")
            }
        } else {
            page.tracks = result["items"].list.map(LocalQQMapping.track).filter { !$0.id.isEmpty }
            let value = result["playlist"]
            page.playlist = QQPlaylistSummary(id: kind == "favorites" ? "201" : parameters["playlist_id"] ?? "",
                                              name: kind == "favorites" ? "喜欢的歌曲" : value.first("title", "dissname", "name").text,
                                              kind: kind, trackCount: page.total,
                                              coverID: LocalQQMapping.imageID(value.first("picurl", "cover").text),
                                              description: LocalQQMapping.collectionDescription(value) ?? "")
            try remember(page.tracks)
        }
        try repository!.write(page, to: key)
        return page
    }

    private func albumDetails(_ mid: String) async throws -> SourceAlbum {
        func page(at offset: Int) async throws -> JSONValue {
            let response = try await qq("getAlbumInfo", query: [
                "albummid": mid, "song_begin": String(offset), "song_num": "100",
            ])
            let data = response["data"]
            guard response["code"].text == "0", data["mid"].text == mid,
                  data["song_begin"].integer == offset, case .array = data["list"]
            else { throw failure(502, "SOURCE_UNAVAILABLE") }
            return data
        }
        let first = try await page(at: 0)
        var album = LocalQQMapping.album(first)
        var tracks = album.tracks ?? []
        let total = first.first("total_song_num", "total")
        while tracks.count < total.integer {
            try Task.checkCancellation()
            let next = try await page(at: tracks.count)
            let rows = next["list"].list
            guard !rows.isEmpty, next.first("total_song_num", "total") == total,
                  tracks.count + rows.count <= total.integer
            else { throw failure(502, "SOURCE_UNAVAILABLE") }
            tracks.append(contentsOf: rows.map(LocalQQMapping.track))
        }
        album.tracks = tracks.filter { !$0.id.isEmpty }
        try remember(album.tracks ?? [])
        return album
    }

    func sourceRequest(_ method: String, path: [String], parameters: [String: String], body: (any Sendable)?) async throws -> any Sendable {
        if path == ["capabilities"] {
            return SourceCapabilities(search: true, browse: true, lyrics: true, playlistRead: true,
                                               protocolName: "rain120/qq-music-api;local")
        }
        if path == ["qq-session"] {
            let status = try await qq("ipple/qq/session")
            return QQSessionStatus(state: status["state"].text, loginAvailable: true,
                                           accountID: status["account_id"].text, nickname: status["nickname"].text,
                                           expiresAt: credential?.expiresAt,
                                           avatarURL: accountAvatarURL(status["avatar_url"].text) ?? credential?.avatarURL)
        }
        if path == ["qq-library"] { return try await collection(parameters) }
        if path == ["qq-library", "import"] {
            let input: QQImportPageInput = try self.input(body)
            let requestedVersion = input.sessionVersion
            guard requestedVersion == repository!.library.sessionVersion else { throw failure(409, "VERSION_CONFLICT") }
            let parameters = ["kind": input.kind.rawValue, "playlist_id": input.playlistID ?? "",
                              "offset": String(input.offset), "limit": String(input.limit)]
            let page = try await collection(parameters)
            var imported: [LibraryTrack] = []
            var libraryChanged = false
            for track in page.tracks {
                if repository!.library.tracks[track.id] == nil { libraryChanged = true }
                imported.append(try repository!.importTrack(track))
            }
            if libraryChanged {
                try repository!.saveLibrary(includeCatalog: false)
            }
            return QQPlaybackPage(items: imported, offset: page.offset, limit: page.limit, total: page.total,
                                   hasMore: page.hasMore, sessionVersion: page.sessionVersion)
        }
        if path.count == 2, ["qq-album-favorites", "qq-playlist-favorites"].contains(path[0]), method == "GET" || method == "PUT" {
            let isAlbum = path[0] == "qq-album-favorites"
            var payload: [String: JSONValue] = [isAlbum ? "album_id" : "playlist_id": .string(path[1])]
            if method == "PUT" {
                let update: CollectionFavoriteUpdate = try input(body)
                let current = try source()
                guard update.ownerID == current.ownerID, update.sessionVersion == current.version
                else { throw failure(409, "VERSION_CONFLICT") }
                payload["enabled"] = .bool(update.enabled)
            }
            let endpoint = isAlbum ? "ipple/qq/album-favorite" : "ipple/qq/playlist-favorite"
            let result = try await qq(endpoint, method: "POST", body: .object(payload))
            guard case .bool(let liked) = result["liked"] else { throw failure(502, "SOURCE_UNAVAILABLE") }
            return liked
        }
        if path.first == "qq-favorites" {
            let payload: JSONValue
            if path.last == "check" {
                let input: QQFavoriteCheck = try self.input(body)
                payload = .object(["action": .string("check"), "ids": .array(input.ids.map(JSONValue.string))])
            } else {
                let input: QQFavoriteUpdate = try self.input(body)
                guard input.sessionVersion == repository!.library.sessionVersion,
                    let id = path.last else { throw failure(409, "VERSION_CONFLICT") }
                payload = .object(["action": .string("set"), "track_id": .string(id), "enabled": .bool(input.enabled)])
            }
            let result = try await qq("ipple/qq/favorites", method: "POST", body: payload)
            let states = result["liked"].dictionary.mapValues(\.flag)
            var changed = false
            for (id, liked) in states {
                let didChange = repository!.library.favoriteIDs.contains(id) != liked
                if didChange, path.last != "check" || parameters["reconcile"] == "1" {
                    favoriteRevision += 1
                    updateFavoritePreview(id: id, liked: liked)
                }
                changed = changed || didChange
                if liked { repository!.library.favoriteIDs.insert(id) }
                else { repository!.library.favoriteIDs.remove(id) }
            }
            if changed { try repository!.saveLibrary() }
            return QQFavoriteState(liked: states, sessionVersion: repository!.library.sessionVersion)
        }
        if path.count == 2, path[0] == "qq-comments", method == "GET" {
            return try await songComments(path[1], parameters: parameters)
        }
        if path.count == 2, path[0] == "qq-similar-songs", method == "GET" {
            return try await similarSongs(path[1])
        }
        if path == ["discovery"] { return try await discover(parameters) }
        if path == ["search"] || path == ["tracks"] || path == ["albums"] || path == ["artists"] || path == ["playlists"] {
            return try await catalog(path[0], parameters: parameters)
        }
        if path == ["import-track"] {
            let value = try await track(input(body, as: TrackReference.self).trackID)
            let isNew = repository!.library.tracks[value.id] == nil
            let imported = try repository!.importTrack(value)
            if isNew {
                try repository!.saveLibrary(includeCatalog: false)
            }
            return imported
        }
        if path == ["resolve"] {
            let input: SourceResolveInput = try self.input(body)
            return try await resolve(input.trackID, quality: input.quality)
        }
        if path.count == 2, path[0] == "tracks" { return try await track(path[1]) }
        if path.count == 2, path[0] == "albums" {
            return try await albumDetails(path[1])
        }
        if path.count == 2, path[0] == "artists" {
            let result = try await qq("getSingerAlbum", query: ["singermid": path[1], "limit": "100", "page": "0"])
            let value = result.at("singer", "data")
            return SourceArtist(id: path[1], name: value.first("singer_name", "singername").text,
                                         albums: value["albumList"].list.map(LocalQQMapping.album))
        }
        if path.count == 2, path[0] == "playlists" {
            let result = try await qq("getSongListDetail", query: ["disstid": path[1]])
            guard let first = result["cdlist"].list.first else { throw failure(404, "NOT_FOUND") }
            let playlist = LocalQQMapping.playlist(first)
            try remember(playlist.tracks)
            return playlist
        }
        if path.count == 2, path[0] == "lyrics" {
            let result = try await qq("getLyric", query: ["songmid": path[1]])
            guard ["code", "retcode"].allSatisfy({ result[$0] == .null || result[$0].text == "0" }),
                case .string(let lyric) = result["lyric"]
            else { throw failure(502, "SOURCE_UNAVAILABLE") }
            var translation = result["trans"].text
            if let bytes = Data(base64Encoded: translation), let decoded = String(data: bytes, encoding: .utf8) { translation = decoded }
            translation = translation.replacingOccurrences(of: "&apos;", with: "'").replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#39;", with: "'")
            let lines = Self.decodeWordLines(result["word_lines"])
            return SourceLyrics(trackID: path[1], text: lyric, contentType: "application/x-lrc",
                                         translation: translation == "//" || translation.isEmpty ? nil : translation, lines: lines)
        }
        if path.count == 2, path[0] == "cover" {
            guard let url = LocalQQMapping.coverURL(path[1]) else { throw failure() }
            let session = coverSessionPool.session()
            let ticket = generation
            let (data, response) = try await session.data(from: url)
            guard ticket == generation else { throw CancellationError() }
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                response.url.flatMap({ LocalQQMapping.imageURL($0.absoluteString) }) != nil,
                data.count <= 20 * 1024 * 1024 else { throw failure(502, "SOURCE_UNAVAILABLE") }
            return data
        }
        throw failure(400, "UNSUPPORTED")
    }

    private static func decodeWordLines(_ value: JSONValue) -> [SourceLyricLine]? {
        guard case .array(let items) = value else { return nil }
        var lines: [SourceLyricLine] = []
        lines.reserveCapacity(items.count)
        for item in items {
            guard case .object(let dict) = item,
                case .string(let text) = dict["text"],
                let startMS = exactInt64(dict["start_ms"] ?? dict["startMs"]),
                let durationMS = exactInt64(dict["duration_ms"] ?? dict["durationMs"]),
                case .array(let wordItems) = dict["words"]
            else { return nil }
            var words: [SourceLyricWord] = []
            words.reserveCapacity(wordItems.count)
            for wordItem in wordItems {
                guard case .object(let wdict) = wordItem,
                    case .string(let wtext) = wdict["text"],
                    let wStart = exactInt64(wdict["start_ms"] ?? wdict["startMs"]),
                    let wDuration = exactInt64(wdict["duration_ms"] ?? wdict["durationMs"])
                else { return nil }
                words.append(SourceLyricWord(text: wtext, startMS: wStart, durationMS: wDuration))
            }
            lines.append(SourceLyricLine(text: text, startMS: startMS, durationMS: durationMS, words: words))
        }
        return lines
    }

    private static func exactInt64(_ value: JSONValue?) -> Int64? {
        switch value {
        case .integer(let number): return number
        case .number(let number) where number.isFinite && number.rounded(.towardZero) == number
            && number >= Double(Int64.min) && number < Double(Int64.max):
            return Int64(number)
        default:
            return nil
        }
    }
}
