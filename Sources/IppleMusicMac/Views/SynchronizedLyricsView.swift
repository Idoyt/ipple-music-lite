import AppKit
import MusicCore
import SwiftUI

struct SynchronizedLyricsView: View {
    var timeline: LyricsTimeline
    var trackIdentity: String = ""
    var position: Double
    var canSeek: Bool
    var centered = false
    var onSeek: (Double) -> Void
    var isPlaying = false
    var playbackClock: (@MainActor () -> Double)? = nil
    var playbackClockID: ObjectIdentifier? = nil
    var observeCueStarts: (@MainActor ([Double], @escaping @MainActor () -> Void) -> () -> Void)? = nil
    var isPresented = true
    var onBackgroundClick: (() -> Void)? = nil
    @State private var following = true
    @State private var boundaryRevision = 0
    @State private var stopObserving: (() -> Void)?

    private var playbackTime: Double {
        guard isPlaying else { return position }
        // Native cue callbacks invalidate the view between the player's periodic updates.
        _ = boundaryRevision
        return playbackClock?() ?? position
    }

    var body: some View {
        if timeline.sungCues.isEmpty {
            if timeline.plainText.isEmpty {
                ContentUnavailableView("这首歌暂时没有歌词", systemImage: "text.quote")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { onBackgroundClick?() }
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        Text(timeline.plainText).font(.system(size: 20, weight: .medium)).lineSpacing(12)
                        if let translation = timeline.plainTranslation {
                            Text(translation).font(.system(size: 18)).lineSpacing(8).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled).multilineTextAlignment(centered ? .center : .leading)
                    .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
                }
                .background {
                    Color.clear.contentShape(Rectangle()).onTapGesture { onBackgroundClick?() }
                }
            }
        } else {
            timedLyrics
        }
    }

    private struct BoundarySchedule: Equatable {
        let clockID: ObjectIdentifier?
        let starts: [Double]
    }

    private var timedLyrics: some View {
        let time = playbackTime
        let cues = timeline.sungCues
        // Offset boundary observations slightly past cue start so sub-millisecond CMTime rounding
        // never reads the outgoing line when AVPlayer fires the callback.
        let schedule = BoundarySchedule(clockID: playbackClockID, starts: cues.map { $0.time + 0.008 }.filter { $0 > 0 })
        return TimedLyricsViewport(
            cues: cues, activeRow: timeline.activeSungCueIndex(at: time), position: time, isPlaying: isPlaying,
            clock: playbackClock, canSeek: canSeek, centered: centered, following: following, isPresented: isPresented,
            onManualScroll: { following = false },
            onSeek: {
                following = true
                onSeek($0)
            },
            onBackgroundClick: onBackgroundClick
        )
        .onChange(of: schedule, initial: true) { _, schedule in
            stopObserving?()
            stopObserving = schedule.starts.isEmpty ? nil : observeCueStarts?(schedule.starts) { boundaryRevision &+= 1 }
        }
        .onChange(of: isPresented) { _, shown in
            if !shown { following = true }
        }
        .onChange(of: trackIdentity) { _, _ in
            following = true
        }
        .onDisappear {
            stopObserving?()
            stopObserving = nil
        }
        .overlay(alignment: .bottom) {
            if !following {
                Button {
                    following = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "scope").foregroundStyle(.white)
                        Text("回到当前句")
                    }.font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 13).padding(.vertical, 9).contentShape(Capsule())
                }
                .buttonStyle(.plain).modifier(LyricFollowGlass())
                .help("恢复自动跟随，不改变播放进度")
                .accessibilityIdentifier("lyrics-follow.resume")
                .padding(10)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: following)
    }

}

private struct LyricFollowGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            content.background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}
