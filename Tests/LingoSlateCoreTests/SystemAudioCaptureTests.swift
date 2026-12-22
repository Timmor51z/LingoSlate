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
}
