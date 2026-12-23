import LingoSlateCore
import Network
import XCTest
@testable import LingoSlateSoniox

/// Runs the engine against a WebSocket server on this machine.
final class SonioxConnectionTests: XCTestCase {
    func testDroppedConnectionResendsAudioWithTheKeyInTheHeader() async throws {
        let server = try LocalSonioxServer()
        let port = try await server.start()
        defer { server.stop() }
        let engine = SonioxRecognitionEngine(
            apiKeyProvider: { "test-key" },
            session: URLSession(configuration: .ephemeral),
            endpointURL: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)"))
        )
        let collector = Task { () -> [String] in
            var names: [String] = []
            for await event in engine.events {
                switch event {
                case .started: names.append("started")
                case .interrupted: names.append("interrupted")
                case let .final(_, text, _, _, _, _): names.append(text)
                case .finished: names.append("finished")
                case let .failed(message): names.append("failed: \(message)")
                default: break
                }
            }
            return names
        }

        try await engine.start(
            configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
        )
        for index in 0..<20 {
            try await engine.accept(
                AudioFrame(
                    samples: Array(repeating: 0.1, count: 1_600),
                    sampleRate: 16_000,
                    capturedAt: Double(index) / 10
                )
            )
        }
        try await engine.finalize()

        let events = await collector.value
        XCTAssertEqual(events, ["started", "interrupted", "started", "Hello.", "finished"])
        XCTAssertEqual(server.authorizations, ["Bearer test-key", "Bearer test-key"])
        XCTAssertEqual(server.startRequests.count, 2)
        XCTAssertFalse(server.startRequests.contains { $0.contains("api_key") })
        // Nothing was confirmed before the drop, so the second stream gets all the audio.
        XCTAssertEqual(server.audioByteCounts.last, 20 * 1_600 * 2)
    }

    /// Soniox works at about real time, so a backlog on the live connection would keep
    /// every later caption late.
    func testLongBacklogIsTranscribedBesideTheLiveConnection() async throws {
        let server = try LocalSonioxServer()
        let port = try await server.start()
        defer { server.stop() }
        let engine = try makeEngine(port: port)
        let collector = collectCaptions(of: engine)

        try await engine.start(
            configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
        )
        // Twelve seconds of sound with a pause just after ten seconds. Computer audio arrives
        // in frames this small, and none of them may be lost during an outage.
        for index in 0..<1_200 {
            let sample: Float = (1_000..<1_020).contains(index) ? 0 : 0.1
            try await engine.accept(
                AudioFrame(
                    samples: Array(repeating: sample, count: 160),
                    sampleRate: 16_000,
                    capturedAt: Double(index) / 100
                )
            )
        }
        try await engine.finalize()

        let result = await collector.value
        XCTAssertEqual(result.interruptions.count, 1)
        let starts = result.startTimes.sorted()
        XCTAssertEqual(starts.count, 2)
        XCTAssertEqual(try XCTUnwrap(starts.first), 0)
        XCTAssertEqual(try XCTUnwrap(starts.last), 10.1, accuracy: 0.05)
        XCTAssertEqual(server.audioByteCounts.count, 3)
        XCTAssertEqual(server.audioByteCounts.dropFirst().reduce(0, +), 1_200 * 160 * 2)
    }

    func testOutageLongerThanTheQueueIsReported() async throws {
        let server = try LocalSonioxServer()
        let port = try await server.start()
        defer { server.stop() }
        let engine = try makeEngine(port: port)
        let collector = collectCaptions(of: engine)

        try await engine.start(
            configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
        )
        for index in 0..<65 {
            try await engine.accept(
                AudioFrame(
                    samples: Array(repeating: 0.1, count: 16_000),
                    sampleRate: 16_000,
                    capturedAt: Double(index)
                )
            )
        }
        try await engine.finalize()

        let result = await collector.value
        XCTAssertEqual(result.interruptions.last, "断网期间的部分字幕未能补上")
        XCTAssertGreaterThan(server.audioByteCounts.reduce(0, +), 55 * 16_000 * 2)
    }

    func testEndingAClassWaitsWhileSonioxIsStillWorking() async throws {
        let server = try LocalSonioxServer(dropsFirstConnection: false, progressReports: 6)
        let port = try await server.start()
        defer { server.stop() }
        let engine = try makeEngine(port: port, stallTimeout: .milliseconds(900))
        let collector = collectCaptions(of: engine)

        try await engine.start(
            configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
        )
        try await engine.accept(
            AudioFrame(
                samples: Array(repeating: 0.1, count: 1_600),
                sampleRate: 16_000,
                capturedAt: 0
            )
        )
        try await engine.finalize()

        let result = await collector.value
        XCTAssertEqual(result.startTimes, [0])
        XCTAssertTrue(result.interruptions.isEmpty)
    }

    func testEndingAClassStopsWaitingForASilentServer() async throws {
        let server = try LocalSonioxServer(dropsFirstConnection: false, answers: false)
        let port = try await server.start()
        defer { server.stop() }
        let engine = try makeEngine(port: port, stallTimeout: .milliseconds(300))
        let collector = collectCaptions(of: engine)

        try await engine.start(
            configuration: RecognitionConfiguration(course: Course(name: "Cloud"))
        )
        try await engine.finalize()

        let result = await collector.value
        XCTAssertTrue(result.startTimes.isEmpty)
        XCTAssertEqual(result.interruptions.count, 1)
    }

    private func makeEngine(
        port: UInt16,
        stallTimeout: Duration = .seconds(20)
    ) throws -> SonioxRecognitionEngine {
        SonioxRecognitionEngine(
            apiKeyProvider: { "test-key" },
            session: URLSession(configuration: .ephemeral),
            endpointURL: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(port)")),
            stallTimeout: stallTimeout
        )
    }

    private func collectCaptions(
        of engine: SonioxRecognitionEngine
    ) -> Task<(startTimes: [TimeInterval], interruptions: [String]), Never> {
        Task {
            var startTimes: [TimeInterval] = []
            var interruptions: [String] = []
            for await event in engine.events {
                switch event {
                case let .final(_, _, startTime, _, _, _): startTimes.append(startTime)
                case let .interrupted(message): interruptions.append(message)
                default: break
                }
            }
            return (startTimes, interruptions)
        }
    }
}

private final class HeaderLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    var values: [String] { lock.withLock { log } }

    func append(_ value: String) { lock.withLock { log.append(value) } }
}

/// Drops the first connection after a few audio messages and answers on the others.
private final class LocalSonioxServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local-soniox")
    private let listener: NWListener
    private let headerLog = HeaderLog()
    private let dropsFirstConnection: Bool
    private let answers: Bool
    /// Sent 0.3 seconds apart after the end marker, like a server that is behind.
    private let progressReports: Int
    private let lock = NSLock()
    private var starts: [String] = []
    private var audioBytes: [Int] = []

    var authorizations: [String] { headerLog.values }
    var startRequests: [String] { lock.withLock { starts } }
    var audioByteCounts: [Int] { lock.withLock { audioBytes } }

    init(
        dropsFirstConnection: Bool = true,
        answers: Bool = true,
        progressReports: Int = 0
    ) throws {
        self.dropsFirstConnection = dropsFirstConnection
        self.answers = answers
        self.progressReports = progressReports
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        options.setClientRequestHandler(queue) { [headerLog] _, headers in
            headerLog.append(
                headers.first { $0.name.lowercased() == "authorization" }?.value ?? "none"
            )
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let index = self.lock.withLock {
                self.audioBytes.append(0)
                return self.audioBytes.count - 1
            }
            connection.start(queue: self.queue)
            self.receive(on: connection, index: index, messageCount: 0)
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case let .failed(error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func receive(on connection: NWConnection, index: Int, messageCount: Int) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, error == nil else { return }
            let metadata = context?.protocolMetadata(
                definition: NWProtocolWebSocket.definition
            ) as? NWProtocolWebSocket.Metadata
            var messageCount = messageCount
            switch metadata?.opcode {
            case .text:
                if let data, !data.isEmpty {
                    self.lock.withLock { self.starts.append(String(decoding: data, as: UTF8.self)) }
                } else {
                    self.finish(connection, afterReports: self.progressReports)
                }
            case .binary:
                messageCount += 1
                self.lock.withLock { self.audioBytes[index] += data?.count ?? 0 }
                if self.dropsFirstConnection, index == 0, messageCount == 3 {
                    connection.cancel()
                    return
                }
            default:
                break
            }
            self.receive(on: connection, index: index, messageCount: messageCount)
        }
    }

    private func finish(_ connection: NWConnection, afterReports count: Int) {
        guard answers else { return }
        guard count == 0 else {
            let processed = (progressReports - count + 1) * 100
            send(#"{"tokens":[],"total_audio_proc_ms":\#(processed)}"#, on: connection)
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.finish(connection, afterReports: count - 1)
            }
            return
        }
        send(
            #"{"tokens":[{"text":"Hello.","start_ms":0,"end_ms":500,"is_final":true}],"#
                + #""final_audio_proc_ms":2000}"#,
            on: connection
        )
        send(#"{"tokens":[],"final_audio_proc_ms":2000,"finished":true}"#, on: connection)
    }

    private func send(_ text: String, on connection: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        connection.send(
            content: Data(text.utf8),
            contentContext: NWConnection.ContentContext(
                identifier: "response",
                metadata: [metadata]
            ),
            completion: .contentProcessed { _ in }
        )
    }
}
