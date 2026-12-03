import MusicCore
import Observation

enum PlaybackLyricsContent: Equatable {
    case loading
    case loaded(LyricsTimeline)
    case unavailable
    case failed
}

@MainActor @Observable
final class PlaybackDetailPresentation {
    var isPresented = false
    var standbyPosition = 0.0
}
