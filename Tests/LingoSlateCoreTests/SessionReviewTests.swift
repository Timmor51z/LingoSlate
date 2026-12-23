import LingoSlateCore
import XCTest
@testable import LingoSlateSoniox

final class SessionReviewTests: XCTestCase {
    func testConceptsIncludeOnlyTermsThatWereSaid() {
        let summary = DeterministicSummaryEngine.makeSummary(
            for: document(
                terms: ["University of Waikato", "peer evaluation", "IAM", "least privilege"],
                sentences: [
                    "Least privilege limits what an account can do.",
                    "IAM policies express least privilege.",
                    "An account can assume a role.",
                ]
            )
        )

        XCTAssertEqual(summary.keyConcepts, ["least privilege", "IAM", "account"])
    }

    func testDeadlinesComeBeforeGeneralAdvice() {
        let advice = (0..<10).map { "You should read chapter \($0) again." }
        let summary = DeterministicSummaryEngine.makeSummary(
            for: document(terms: [], sentences: advice + ["The assignment is due on Friday."])
        )

        XCTAssertEqual(summary.actionItems.count, 8)
        XCTAssertEqual(summary.actionItems.first, "[01:40] The assignment is due on Friday.")
    }

    func testMarkersBelongToTheCaptionBeingSpoken() {
        let session = document(terms: [], sentences: ["One.", "Two.", "Three."])
        let markers = [
            SessionMarker(timestamp: 14, kind: .important),
            SessionMarker(timestamp: 500, kind: .question),
        ]
        let placed = MarkerPlacement.markersBySegment(markers, segments: session.segments)

        XCTAssertEqual(placed[session.segments[1].id]?.map(\.kind), [.important])
        XCTAssertEqual(placed[session.segments[2].id]?.map(\.kind), [.question])
        XCTAssertNil(placed[session.segments[0].id])
        XCTAssertTrue(MarkerPlacement.markersBySegment(markers, segments: []).isEmpty)
    }

    func testSummaryPromptHasTheTranscriptMarkersAndSpeakers() {
        var session = document(terms: [], sentences: ["Shall we ship it?", "Yes, on Monday."])
        session.configuration.kind = .meeting
        session.segments[0].speaker = "1"
        session.segments[1].speaker = "2"
        session.markers = [SessionMarker(timestamp: 11, kind: .actionItem)]
        let prompt = SummaryPrompt.make(for: session)

        XCTAssertTrue(prompt.contains("这场会议"))
        XCTAssertTrue(prompt.contains("[00:00] 说话人 1：Shall we ship it?"))
        XCTAssertTrue(prompt.contains("[00:10] 说话人 2：Yes, on Monday.【我标记的任务】"))
    }

    func testMeetingsSkipCampusVocabulary() {
        let lecture = CourseTermSeedBuilder.suggestions(
            courseName: "Weekly sync",
            schoolName: "University of Waikato"
        )
        let meeting = CourseTermSeedBuilder.suggestions(
            courseName: "Weekly sync",
            schoolName: "University of Waikato",
            kind: .meeting
        )

        XCTAssertTrue(lecture.contains("peer evaluation"))
        XCTAssertFalse(meeting.contains("peer evaluation"))
        XCTAssertFalse(meeting.contains("University of Waikato"))
        XCTAssertTrue(meeting.contains("Weekly sync"))
    }

    func testRecordingCaptionsSplitWhenTheSpeakerChanges() throws {
        func token(_ text: String, _ start: Double, _ speaker: String?) -> SonioxToken {
            SonioxToken(
                text: text,
                startMilliseconds: speaker == nil ? nil : start,
                endMilliseconds: speaker == nil ? nil : start + 900,
                isFinal: true,
                speaker: speaker,
                translationStatus: speaker == nil ? "translation" : "original"
            )
        }
        let segments = try SonioxTranscriptSegmenter.segments(from: [
            token("Ready?", 0, "1"),
            token("准备好了吗？", 0, nil),
            token("Yes.", 1_000, "2"),
            token("好了。", 0, nil),
        ])

        XCTAssertEqual(segments.map(\.speaker), ["1", "2"])
        XCTAssertEqual(segments.map(\.translatedText), ["准备好了吗？", "好了。"])
    }

    func testReplacingASessionKeepsABackupThatIsNotListed() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateReplace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SessionStore(directoryURL: directory)
        var session = document(terms: [], sentences: ["Old."])
        try await store.save(session)
        session.segments[0].sourceText = "New."
        try await store.replace(session)

        let listed = try await store.list()
        XCTAssertEqual(listed.map { $0.segments[0].sourceText }, ["New."])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)

        try await store.delete(id: session.id)
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty
        )
    }

    private func document(terms: [String], sentences: [String]) -> SessionDocument {
        SessionDocument(
            configuration: SessionConfiguration(
                course: Course(name: "Cloud", recognitionTerms: terms)
            ),
            segments: sentences.enumerated().map { index, sentence in
                TranscriptSegment(
                    startTime: Double(index * 10),
                    endTime: Double(index * 10 + 5),
                    sourceText: sentence,
                    state: .final,
                    provider: "test"
                )
            }
        )
    }
}
