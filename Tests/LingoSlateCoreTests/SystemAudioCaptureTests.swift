import AVFoundation
import LingoSlateCore
import XCTest
@testable import LingoSlateAudio

final class SystemAudioCaptureTests: XCTestCase {
    func testMixerAddsTheMicrophoneToTheComputerAudio() {
        let microphone = SystemAudioMixer.Stream(samples: [0.25, 0.25, 0.5, 0.5], channelCount: 2)
        let computer = SystemAudioMixer.Stream(samples: [0.5, 0.75], channelCount: 1)

        XCTAssertEqual(
            SystemAudioMixer.mix([microphone, computer], includesMicrophone: true),
            [0.75, 1]
        )
        XCTAssertEqual(
            SystemAudioMixer.mix([microphone, computer], includesMicrophone: false),
            [0.5, 0.75]
        )
        XCTAssertTrue(SystemAudioMixer.mix([], includesMicrophone: true).isEmpty)
    }

    func testTimelineReportsOnlyRealGaps() {
        var timeline = CaptureTimeline(startedAt: 100)
        timeline.append(seconds: 9.5)

        XCTAssertEqual(timeline.missingSeconds(at: 110), 0)
        XCTAssertEqual(timeline.missingSeconds(at: 115), 5.5, accuracy: 0.001)

        timeline.append(seconds: 5.5)
        XCTAssertEqual(timeline.missingSeconds(at: 115), 0)
    }

    func testStalledMicrophoneIsDetected() throws {
        let format = try XCTUnwrap(
            AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 48_000,
                channels: 1,
                interleaved: false
            )
        )
        let state = try TapState(
            inputFormat: format,
            recordingSampleRate: nil,
            continuation: AsyncStream<AudioCaptureEvent>.makeStream().continuation,
            recordingContinuation: AsyncStream<AudioFrame>.makeStream().continuation,
            counters: (0, 0, 0)
        )
        let now = ProcessInfo.processInfo.systemUptime

        XCTAssertLessThan(state.secondsSinceLastBuffer(at: now), 1)
        XCTAssertGreaterThan(state.secondsSinceLastBuffer(at: now + 10), 9)
    }

    /// Needs an output device, and shows a permission prompt on a normal Mac.
    func testCapturesTheOutputDeviceInRealTime() async throws {
        guard ProcessInfo.processInfo.environment["LINGOSLATE_SYSTEM_AUDIO_TEST"] == "1" else {
            throw XCTSkip("Set LINGOSLATE_SYSTEM_AUDIO_TEST=1 to use the real audio device")
        }
        let capture = SystemAudioCapture(includesMicrophone: false)
        let recorder = Task { () -> (seconds: Double, peak: Float) in
            var seconds = 0.0
            var peak: Float = 0
            for await frame in capture.recordingFrames {
                seconds += Double(frame.samples.count) / frame.sampleRate
                peak = max(peak, frame.samples.map(abs).max() ?? 0)
            }
            return (seconds, peak)
        }
        let clock = ContinuousClock()
        let requestedAt = clock.now
        do {
            try await capture.start()
        } catch SystemAudioCaptureError.noOutputDevice {
            throw XCTSkip("This Mac has no output device")
        }
        let startedAt = clock.now
        let player = Process()
        player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        player.arguments = ["/System/Library/Sounds/Submarine.aiff"]
        try? player.run()
        try await Task.sleep(for: .seconds(5))
        let diagnostics = await capture.captureDiagnostics()
        await capture.stop()
        let result = await recorder.value

        print(
            "system audio:", result, String(describing: diagnostics),
            "start took", requestedAt.duration(to: startedAt),
            "capture took", startedAt.duration(to: clock.now)
        )
        XCTAssertEqual(result.seconds, 5, accuracy: 1.6)
    }
}
