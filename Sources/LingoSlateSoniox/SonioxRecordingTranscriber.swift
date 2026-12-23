import Foundation
import LingoSlateCore

public enum SonioxRecordingError: LocalizedError, Sendable {
    case missingAPIKey
    case request(status: Int, message: String?)
    case failed(String)
    case timedOut
    case unusableResult

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置 Soniox API Key"
        case .request(status: 401, message: _):
            return "Soniox 拒绝了 API Key"
        case .request(status: 402, message: _):
            return "Soniox 账户余额不足"
        case let .request(status, message):
            return message ?? "Soniox 返回错误 \(status)"
        case let .failed(message):
            return message
        case .timedOut:
            return "Soniox 处理超时"
        case .unusableResult:
            return "返回的译文无法与原文对应"
        }
    }
}

/// Transcribes a finished recording with Soniox's asynchronous model, which hears the whole
/// lecture at once, and deletes the upload afterwards.
public struct SonioxRecordingTranscriber: RecordingTranscriptionEngine {
    private static let baseURL = URL(string: "https://api.soniox.com/v1")!
    private static let maximumPollFailures = 5

    private let apiKey: String
    private let session: URLSession
    private let pollInterval: Duration
    private let timeout: Duration

    public init(
        apiKey: String,
        session: URLSession = .shared,
        pollInterval: Duration = .seconds(3),
        timeout: Duration = .seconds(30 * 60)
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
        self.pollInterval = pollInterval
        self.timeout = timeout
    }

    public func transcribe(
        fileURL: URL,
        configuration: RecognitionConfiguration
    ) async throws -> [BilingualRecognitionResult] {
        guard !apiKey.isEmpty else { throw SonioxRecordingError.missingAPIKey }
        let fileID = try await upload(fileURL)
        var transcriptionID: String?
        do {
            let id = try await createTranscription(fileID: fileID, configuration: configuration)
            transcriptionID = id
            try await waitUntilCompleted(id)
            let transcript: Transcript = try await send(
                makeRequest("GET", "transcriptions/\(id)/transcript")
            )
            await cleanUp(fileID: fileID, transcriptionID: id)
            return try SonioxTranscriptSegmenter.segments(from: transcript.tokens.map(\.token))
        } catch {
            await cleanUp(fileID: fileID, transcriptionID: transcriptionID)
            throw error
        }
    }

    private func upload(_ fileURL: URL) async throws -> String {
        let boundary = "LingoSlate-\(UUID().uuidString)"
        var request = makeRequest("POST", "files")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data(
            "Content-Disposition: form-data; name=\"file\"; filename=\"recording.m4a\"\r\n".utf8
        ))
        body.append(Data("Content-Type: audio/mp4\r\n\r\n".utf8))
        body.append(try Data(contentsOf: fileURL, options: .mappedIfSafe))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        let file: Identifier = try await send(request)
        return file.id
    }

    private func createTranscription(
        fileID: String,
        configuration: RecognitionConfiguration
    ) async throws -> String {
        var request = makeRequest("POST", "transcriptions")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var options = SonioxStartRequestBuilder.sharedOptions(configuration: configuration)
        options["model"] = SonioxModel.recording
        options["file_id"] = fileID
        request.httpBody = try JSONSerialization.data(withJSONObject: options)
        let transcription: Identifier = try await send(request)
        return transcription.id
    }

    private func waitUntilCompleted(_ id: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        var failures = 0
        while clock.now < deadline {
            do {
                let status: Status = try await send(makeRequest("GET", "transcriptions/\(id)"))
                failures = 0
                switch status.status {
                case "completed":
                    return
                case "error":
                    throw SonioxRecordingError.failed(status.errorMessage ?? "Soniox 处理失败")
                default:
                    break
                }
            } catch let error as URLError where error.code != .cancelled {
                // The job runs on the server, so a short outage here is harmless.
                failures += 1
                if failures >= Self.maximumPollFailures { throw error }
            }
            try await Task.sleep(for: pollInterval)
        }
        throw SonioxRecordingError.timedOut
    }

    /// Runs in its own task, because the upload must also go when the user cancels.
    private func cleanUp(fileID: String, transcriptionID: String?) async {
        var requests: [URLRequest] = []
        if let transcriptionID {
            requests.append(makeRequest("DELETE", "transcriptions/\(transcriptionID)"))
        }
        requests.append(makeRequest("DELETE", "files/\(fileID)"))
        await Task { [session, requests] in
            for var request in requests {
                request.timeoutInterval = 10
                _ = try? await session.data(for: request)
            }
        }.value
    }

    private func makeRequest(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 120
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard 200..<300 ~= status else {
            let message = (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.message
            throw SonioxRecordingError.request(status: status, message: message)
        }
        return try JSONDecoder().decode(Response.self, from: data)
    }

    private struct Identifier: Decodable {
        var id: String
    }

    private struct Status: Decodable {
        var status: String
        var errorMessage: String?

        enum CodingKeys: String, CodingKey {
            case status
            case errorMessage = "error_message"
        }
    }

    private struct ErrorResponse: Decodable {
        var message: String?
    }

    private struct Transcript: Decodable {
        var tokens: [RecordedToken]
    }

    /// Like a live token, but always final.
    private struct RecordedToken: Decodable {
        var text: String
        var startMilliseconds: Double?
        var endMilliseconds: Double?
        var speaker: String?
        var language: String?
        var translationStatus: String?
        var sourceLanguage: String?

        enum CodingKeys: String, CodingKey {
            case text
            case startMilliseconds = "start_ms"
            case endMilliseconds = "end_ms"
            case speaker
            case language
            case translationStatus = "translation_status"
            case sourceLanguage = "source_language"
        }

        var token: SonioxToken {
            SonioxToken(
                text: text,
                startMilliseconds: startMilliseconds,
                endMilliseconds: endMilliseconds,
                isFinal: true,
                speaker: speaker,
                language: language,
                translationStatus: translationStatus,
                sourceLanguage: sourceLanguage
            )
        }
    }
}

/// Splits one long token stream into captions, keeping each translation with its source.
enum SonioxTranscriptSegmenter {
    private static let minimumDuration: TimeInterval = 6
    private static let maximumDuration: TimeInterval = 180

    static func segments(from tokens: [SonioxToken]) throws -> [BilingualRecognitionResult] {
        var assembler = SonioxUtteranceAssembler(
            expectsTranslation: true,
            softCommitMinimumDuration: minimumDuration
        )
        var events: [SonioxAssembledEvent] = []
        var run: [SonioxToken] = []
        var currentSpeaker: String?
        for token in tokens {
            let isTranslation = token.translationStatus == "translation"
            if let last = run.last, (last.translationStatus == "translation") != isTranslation {
                events += assembler.consume(SonioxResponse(tokens: run))
                run.removeAll(keepingCapacity: true)
                // Everything so far is translated, so the next speaker can start a caption.
                if !isTranslation, let speaker = token.speaker, let currentSpeaker,
                   speaker != currentSpeaker, let finished = assembler.finish() {
                    events.append(finished)
                }
            }
            if !isTranslation, let speaker = token.speaker { currentSpeaker = speaker }
            run.append(token)
        }
        if !run.isEmpty { events += assembler.consume(SonioxResponse(tokens: run)) }
        if let last = assembler.finish() { events.append(last) }

        let results = events.compactMap { event -> BilingualRecognitionResult? in
            guard case let .bilingualFinal(result) = event else { return nil }
            return result
        }
        // Without translations between the sentences there is nowhere to split.
        guard results.allSatisfy({ $0.endTime - $0.startTime <= maximumDuration }) else {
            throw SonioxRecordingError.unusableResult
        }
        return results
    }
}
