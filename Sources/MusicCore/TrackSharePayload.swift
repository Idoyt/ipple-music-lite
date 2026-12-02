import Foundation

/// Pure, reusable share payload for a track, independent of UI presentation.
public struct TrackSharePayload: Sendable, Equatable {
    public let title: String
    public let artists: [String]
    public let album: String
    public let url: URL?

    public init?(title: String, artists: [String] = [], album: String = "", url: URL? = nil) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return nil }
        self.title = trimmedTitle
        self.artists = artists
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.album = album.trimmingCharacters(in: .whitespacesAndNewlines)
        self.url = url
    }

    public init?(track: LibraryTrack, sources: [SourceConnection]) {
        let qqSourceIDs = Set(sources.filter { $0.kind == "qq" }.map(\.id))
        let qqBindings = track.bindings.filter { binding in
            (qqSourceIDs.isEmpty || qqSourceIDs.contains(binding.sourceConnectionID))
                && Self.isValidQQSongMid(binding.sourceTrackID)
        }
        let chosen = qqBindings.first(where: { $0.preferred && $0.confirmed })
            ?? qqBindings.first(where: \.preferred)
            ?? qqBindings.first(where: \.confirmed)
            ?? qqBindings.first
        let url = chosen.flatMap { Self.qqSongURL(songMid: $0.sourceTrackID) }
        self.init(title: track.title, artists: track.artists, album: track.album, url: url)
    }

    public init?(sourceTrack: SourceTrack, sourceKind: String = "qq") {
        let url = sourceKind == "qq" ? Self.qqSongURL(songMid: sourceTrack.id) : nil
        self.init(title: sourceTrack.title, artists: sourceTrack.artists, album: sourceTrack.album, url: url)
    }

    public var summaryText: String {
        if artists.isEmpty { return "《\(title)》" }
        return "《\(title)》 - \(artists.joined(separator: " / "))"
    }

    public var shareText: String {
        guard let url else { return summaryText }
        return "\(summaryText)\n\(url.absoluteString)"
    }

    public static func isValidQQSongMid(_ value: String) -> Bool {
        guard (1...64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
    }

    public static func qqSongURL(songMid: String) -> URL? {
        guard isValidQQSongMid(songMid) else { return nil }
        return URL(string: "https://y.qq.com/n/ryqq/songDetail/\(songMid)")
    }
}
