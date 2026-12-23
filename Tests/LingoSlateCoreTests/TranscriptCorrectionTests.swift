import AVFoundation
import LingoSlateAudio
import LingoSlateCore
import XCTest

final class TranscriptCorrectionTests: XCTestCase {
    func testShortAcronymDoesNotSwallowOrdinaryWords() {
        let normalizer = TranscriptTermNormalizer(preferredTerms: ["IAM", "EC2"])

        XCTAssertEqual(
            normalizer.normalize("I am going to explain roles."),
            "I am going to explain roles."
        )
        XCTAssertEqual(normalizer.normalize("Launch an E C 2 instance."), "Launch an EC2 instance.")
    }

    func testPluralIsNotRewrittenAsTheSingularTerm() {
        let normalizer = TranscriptTermNormalizer(preferredTerms: ["Kubernetes cluster"])

        XCTAssertEqual(
            normalizer.normalize("We run two Kubernetes clusters."),
            "We run two Kubernetes clusters."
        )
    }

    func testOrdinaryEditsAreNotLearned() {
        XCTAssertNil(
            TranscriptCorrectionLearner.learnablePhrase(
                heard: "The assignment is due on Friday at noon.",
                corrected: "The assignment is due on Monday at noon."
            )
        )
        XCTAssertNil(
            TranscriptCorrectionLearner.learnablePhrase(
                heard: "You can submit the report twice.",
                corrected: "You can't submit the report twice."
            )
        )
    }

    func testMisheardTermIsLearnedWithItsNeighbours() {
        let phrase = TranscriptCorrectionLearner.learnablePhrase(
            heard: "Today we compare eyes and platform services in detail.",
            corrected: "Today we compare IaaS and platform services in detail."
        )

        XCTAssertEqual(phrase?.heard, "compare eyes and")
        XCTAssertEqual(phrase?.corrected, "compare IaaS and")
        XCTAssertEqual(phrase?.term, "IaaS")
    }

    func testSimilarWordsAreKeptWhenFuzzyMatchingIsOff() {
        let course = Course(name: "", recognitionTerms: ["Composable", "EC2"])
        let fuzzy = TranscriptTermNormalizer(course: course, approvedTerms: [])
        let exact = TranscriptTermNormalizer(
            course: course,
            approvedTerms: [],
            allowsFuzzyMatching: false
        )

        XCTAssertEqual(fuzzy.normalize("a composeable view"), "a Composable view")
        XCTAssertEqual(exact.normalize("a composeable view"), "a composeable view")
        XCTAssertEqual(exact.normalize("a composable E C 2 view"), "a Composable EC2 view")
    }

    func testInterruptedRawRecordingIsEncodedOnRecovery() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateRawRecovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionID = UUID().uuidString
        let samples = (0..<32_000).map { index in
            Int16(sin(2 * Double.pi * 440 * Double(index) / 16_000) * 8_000).littleEndian
        }
        let rawURL = directory.appendingPathComponent(".\(sessionID)-\(UUID().uuidString)-16000.pcm")
        try samples.withUnsafeBytes { Data($0) }.write(to: rawURL)

        let recovered = SessionAudioBuffer.recoverStaleRecordings(in: directory)

        XCTAssertEqual(recovered.map(\.lastPathComponent), ["\(sessionID).m4a"])
        let file = try AVAudioFile(forReading: XCTUnwrap(recovered.first))
        XCTAssertGreaterThan(file.length, 30_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rawURL.path))
    }

    func testRecoveryLeavesARunningRecordingAlone() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateRunningRecording-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("\(UUID().uuidString).m4a")
        let buffer = SessionAudioBuffer()
        try await buffer.prepareRecording(to: destination)
        try await buffer.append(
            AudioFrame(
                samples: Array(repeating: 0.1, count: 16_000),
                sampleRate: 16_000,
                capturedAt: 0
            )
        )

        XCTAssertTrue(SessionAudioBuffer.recoverStaleRecordings(in: directory).isEmpty)

        let savedURL = try await buffer.finishWriting()
        XCTAssertEqual(savedURL, destination)
        XCTAssertGreaterThan(try AVAudioFile(forReading: destination).length, 0)
    }
}
