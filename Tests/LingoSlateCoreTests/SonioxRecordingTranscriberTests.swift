import AVFoundation
import LingoSlateAudio
import LingoSlateCore
import XCTest
@testable import LingoSlateSoniox

final class SonioxRecordingTranscriberTests: XCTestCase {
    func testUploadsPollsAndDeletesTheRecording() async throws {
        let server = StubServer()
        StubServer.current = server
        let results = try await makeTranscriber().transcribe(
            fileURL: try makeFile(),
            configuration: RecognitionConfiguration(
                course: Course(name: "Cloud"),
                translationTargetLanguage: "zh"
            )
        )

        XCTAssertEqual(results.map(\.sourceText), ["Welcome back."])
        XCTAssertEqual(results.map(\.translatedText), ["欢迎回来。"])
        XCTAssertEqual(server.requests, [
            "POST /v1/files",
            "POST /v1/transcriptions",
            "GET /v1/transcriptions/job",
            "GET /v1/transcriptions/job",
            "GET /v1/transcriptions/job/transcript",
            "DELETE /v1/transcriptions/job",
            "DELETE /v1/files/file",
        ])
        XCTAssertEqual(server.authorizations, ["Bearer secret"])
    }

    func testDeletesTheUploadWhenTheJobFails() async throws {
        let server = StubServer()
        server.finalStatus = #"{"status":"error","error_message":"broken audio"}"#
        StubServer.current = server

        do {
            _ = try await makeTranscriber().transcribe(
                fileURL: try makeFile(),
                configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
            )
            XCTFail("Expected the job to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "broken audio")
        }
        XCTAssertEqual(server.requests.last, "DELETE /v1/files/file")
    }

    func testSegmenterKeepsEachTranslationWithItsSentence() throws {
        let segments = try SonioxTranscriptSegmenter.segments(from: [
            token("First sentence.", 0, 7_000),
            translation("第一句。"),
            token(" Second", 7_000, 9_000),
            token(" sentence.", 9_000, 15_000),
            translation("第二句。"),
        ])

        XCTAssertEqual(segments.map(\.sourceText), ["First sentence.", "Second sentence."])
        XCTAssertEqual(segments.map(\.translatedText), ["第一句。", "第二句。"])
        XCTAssertEqual(segments.last?.startTime ?? 0, 7, accuracy: 0.001)
    }

    func testSegmenterRejectsTranslationsThatCannotBeMatched() {
        XCTAssertThrowsError(
            try SonioxTranscriptSegmenter.segments(from: [
                token("First sentence.", 0, 200_000),
                token(" Second sentence.", 200_000, 400_000),
                translation("第一句。第二句。"),
            ])
        )
    }

    func testReplayResamplesNativeRateRecordings() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateReplay48k-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let buffer = SessionAudioBuffer()
        try await buffer.prepareRecording(to: directory.appendingPathComponent("session.m4a"))
        for _ in 0..<30 {
            try await buffer.append(
                AudioFrame(
                    samples: Array(repeating: 0.05, count: 4_800),
                    sampleRate: 48_000,
                    capturedAt: 0
                )
            )
        }
        let engine = SampleCountingEngine()
        try await buffer.replay(into: engine)

        let sampleRates = await engine.sampleRates
        let sampleCount = await engine.sampleCount
        XCTAssertEqual(sampleRates, [16_000])
        XCTAssertEqual(Double(sampleCount), 48_000, accuracy: 1_500)
    }

    private func makeTranscriber() -> SonioxRecordingTranscriber {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServerProtocol.self]
        return SonioxRecordingTranscriber(
            apiKey: "secret",
            session: URLSession(configuration: configuration),
            pollInterval: .milliseconds(1)
        )
    }

    private func makeFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LingoSlateUpload-\(UUID().uuidString).m4a")
        try Data("audio".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func token(_ text: String, _ start: Double, _ end: Double) -> SonioxToken {
        SonioxToken(
            text: text,
            startMilliseconds: start,
            endMilliseconds: end,
            isFinal: true,
            language: "en",
            translationStatus: "original"
        )
    }

    private func translation(_ text: String) -> SonioxToken {
        SonioxToken(
            text: text,
            isFinal: true,
            language: "zh",
            translationStatus: "translation",
            sourceLanguage: "en"
        )
    }
}

private actor SampleCountingEngine: SpeechRecognitionEngine {
    nonisolated let events = AsyncStream<RecognitionEvent> { $0.finish() }
    private(set) var sampleRates: Set<Double> = []
    private(set) var sampleCount = 0

    func start(configuration: RecognitionConfiguration) async throws {}

    func accept(_ frame: AudioFrame) async throws {
        sampleRates.insert(frame.sampleRate)
        sampleCount += frame.samples.count
    }

    func finalize() async throws {}
}

private final class StubServer: @unchecked Sendable {
    nonisolated(unsafe) static var current = StubServer()

    var finalStatus = #"{"status":"completed"}"#
    private let lock = NSLock()
    private var log: [String] = []
    private var keys: Set<String> = []
    private var polls = 0

    var requests: [String] { lock.withLock { log } }
    var authorizations: Set<String> { lock.withLock { keys } }

    func respond(to request: URLRequest) -> String {
        lock.withLock {
            let line = "\(request.httpMethod ?? "") \(request.url?.path ?? "")"
            log.append(line)
            keys.insert(request.value(forHTTPHeaderField: "Authorization") ?? "none")
            switch line {
            case "POST /v1/files":
                return #"{"id":"file"}"#
            case "POST /v1/transcriptions":
                return #"{"id":"job","status":"queued"}"#
            case "GET /v1/transcriptions/job":
                polls += 1
                return polls == 1 ? #"{"status":"processing"}"# : finalStatus
            case "GET /v1/transcriptions/job/transcript":
                return #"""
                {"id":"job","text":"","tokens":[
                {"text":"Welcome","start_ms":0,"end_ms":500,"translation_status":"original"},
                {"text":" back.","start_ms":500,"end_ms":900,"translation_status":"original"},
                {"text":"欢迎回来。","translation_status":"translation"}]}
                """#
            default:
                return "{}"
            }
        }
    }
}

private final class StubServerProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = StubServer.current.respond(to: request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
