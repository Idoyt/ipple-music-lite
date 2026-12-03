import MusicCore

struct RecommendationArtworkItem {
    var track: SourceTrack
    var image: DecodedCoverBitmap?
}

struct RecommendationArtworkSnapshot {
    var current: RecommendationArtworkItem
    var next: RecommendationArtworkItem?
    var movesBackward = false
    var identity: String {
        [
            current.track.id, current.track.coverID ?? "", String(current.image != nil),
            next?.track.id ?? "", next?.track.coverID ?? "", String(next?.image != nil),
        ].joined(separator: ":")
    }
}
