import AVFoundation
import Combine
import Foundation
import LingoSlateCore
import SwiftUI

/// Changes several times a second, so only the player bar observes it.
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var time: TimeInterval = 0
}

@MainActor
final class SessionAudioPlayer: ObservableObject {
    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2]

    @Published private(set) var isPlaying = false
    @Published private(set) var currentSegmentID: UUID?
    @Published private(set) var duration: TimeInterval = 0
    @Published var rate: Float = 1 {
        didSet { player?.rate = rate }
    }
    let clock = PlaybackClock()

    private var player: AVAudioPlayer?
    private var segments: [TranscriptSegment] = []
    private var ticker: Task<Void, Never>?

    func load(_ url: URL?, segments: [TranscriptSegment]) {
        stop()
        self.segments = segments.sorted { $0.startTime < $1.startTime }
        player = url.flatMap { try? AVAudioPlayer(contentsOf: $0) }
        player?.enableRate = true
        player?.prepareToPlay()
        duration = player?.duration ?? 0
        clock.time = 0
        currentSegmentID = nil
    }

    func toggle() {
        if isPlaying { pause() } else { play() }
    }

    func play(from time: TimeInterval? = nil) {
        guard let player else { return }
        if let time { seek(to: time) }
        player.rate = rate
        guard player.play() else { return }
        isPlaying = true
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.update()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    func pause() {
        player?.pause()
        update()
        finishPlaying()
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), max(0, duration - 0.1))
        update()
    }

    func stop() {
        player?.stop()
        finishPlaying()
    }

    /// The caption that is spoken at a time, or the last one before a pause.
    static func segmentID(at time: TimeInterval, in segments: [TranscriptSegment]) -> UUID? {
        segments.last { $0.startTime <= time + 0.05 }?.id
    }

    private func update() {
        guard let player else { return }
        clock.time = player.currentTime
        let segmentID = Self.segmentID(at: player.currentTime, in: segments)
        if segmentID != currentSegmentID { currentSegmentID = segmentID }
        if isPlaying, !player.isPlaying { finishPlaying() }
    }

    private func finishPlaying() {
        ticker?.cancel()
        ticker = nil
        if isPlaying { isPlaying = false }
    }
}

struct SessionPlayerBar: View {
    @ObservedObject var player: SessionAudioPlayer
    @ObservedObject var clock: PlaybackClock

    init(player: SessionAudioPlayer) {
        self.player = player
        clock = player.clock
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: { player.seek(to: clock.time - 10) }) {
                Image(systemName: "gobackward.10")
            }
            .help("后退 10 秒")

            Button(action: player.toggle) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 16)
            }
            .help(player.isPlaying ? "暂停" : "播放录音")

            Slider(
                value: Binding(get: { clock.time }, set: { player.seek(to: $0) }),
                in: 0...max(player.duration, 1)
            )
            .accessibilityLabel("播放进度")

            Text("\(timeText(clock.time)) / \(timeText(player.duration))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Picker("速度", selection: $player.rate) {
                ForEach(SessionAudioPlayer.rates, id: \.self) { rate in
                    Text("\(rate.formatted())×").tag(rate)
                }
            }
            .labelsHidden()
            .frame(width: 76)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func timeText(_ time: TimeInterval) -> String {
        let seconds = max(0, Int(time))
        return seconds >= 3_600
            ? String(format: "%d:%02d:%02d", seconds / 3_600, seconds / 60 % 60, seconds % 60)
            : String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

/// Copies the transcript with instructions, ready to paste into Claude.
struct CopySummaryPromptButton: View {
    let makePrompt: () -> String?
    @State private var hasCopied = false

    var body: some View {
        Button(action: copy) {
            Label(
                hasCopied ? "已复制，粘贴到 Claude 即可" : "复制给 Claude 总结",
                systemImage: hasCopied ? "checkmark" : "doc.on.clipboard"
            )
        }
        .help("复制全文和总结要求，粘贴到 Claude 或其他 AI 助手")
    }

    private func copy() {
        guard let prompt = makePrompt() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        hasCopied = true
        Task {
            try? await Task.sleep(for: .seconds(4))
            hasCopied = false
        }
    }
}
