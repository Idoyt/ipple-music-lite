import MusicCore

struct HistoryTrackRow: Equatable, Identifiable {
    var record: PlayHistoryRecord
    var track: LibraryTrack?
    var qqTrackID: String?
    var coverID: String?
    var id: String { record.id }
    var sourceTrack: SourceTrack {
        SourceTrack(
            id: qqTrackID ?? record.trackID, title: track?.title ?? "已移除的歌曲", artists: track?.artists ?? [],
            album: track?.album ?? "", durationMS: track?.durationMS ?? 0, coverID: coverID, isPlayable: track != nil)
    }

    @MainActor
    static func load(from store: AppStore, sourceID: String?) -> [Self] {
        let tracks = store.trackByID
        return store.history.sorted { $0.playedAt > $1.playedAt }.map { record in
            let track = tracks[record.trackID]
            let qqTrackID = track?.bindings.first { $0.sourceConnectionID == sourceID && $0.confirmed }?.sourceTrackID
            let coverID: String?
            if let sourceID, let qqTrackID {
                coverID = store.knownCoverID(sourceID: sourceID, trackID: qqTrackID)
            } else {
                coverID = nil
            }
            return Self(record: record, track: track, qqTrackID: qqTrackID, coverID: coverID)
        }
    }
}

struct HistoryListData {
    let rows: [HistoryTrackRow]
    let playableTracks: [LibraryTrack]
    let sourceTracks: [SourceTrack]

    init(rows: [HistoryTrackRow]) {
        self.rows = rows
        playableTracks = rows.compactMap(\.track)
        sourceTracks = rows.map(\.sourceTrack)
    }
}
