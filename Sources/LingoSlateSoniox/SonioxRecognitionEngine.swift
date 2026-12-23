import LingoSlateCore
import Foundation

public enum SonioxRecognitionError: LocalizedError, Sendable {
    case missingAPIKey
    case notStarted
    case invalidSampleRate(Double)
    case unauthorized
    case server(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "尚未配置 Soniox API Key"
        case .notStarted:
            return "Soniox 转写尚未启动"
        case let .invalidSampleRate(sampleRate):
            return "Soniox 需要 16 kHz 音频，当前为 \(Int(sampleRate)) Hz"
        case .unauthorized:
            return "Soniox 拒绝了 API Key，请在设置中检查"
        case let .server(message):
            return "Soniox 转写失败：\(message)"
        }
    }
}

public actor SonioxRecognitionEngine: SpeechRecognitionEngine {
    /// Called for every connection, because broker-issued keys only open one stream.
    public typealias APIKeyProvider = @Sendable () async throws -> String

    public nonisolated let events: AsyncStream<RecognitionEvent>

    static let defaultEndpointURL = URL(
        string: "wss://stt-rt.soniox.com/transcribe-websocket"
    )!
    fileprivate static let sampleRate = 16_000.0
    /// 60 ms: every batch waits to fill up, so its length adds to the caption delay.
    private static let audioBatchSampleCount = 960
    private static let audioQueueCapacity = 1_024
    private static let replayCapacitySeconds = 30.0
    private static let connectionTimeout = Duration.seconds(10)
    private static let pingInterval = Duration.seconds(5)
    private static let pongTimeout = Duration.seconds(15)
    /// Ending a class waits this long at most, which leaves time to save before a quit.
    private static let finalizationLimit = Duration.seconds(45)
    private static let maximumBackfillCount = 5

    private let apiKeyProvider: APIKeyProvider
    private let session: URLSession
    private let endpointURL: URL
    /// Ending a class stops waiting when Soniox processes no more audio for this long.
    private let stallTimeout: Duration
    private let isBackfill: Bool
    private let clock = ContinuousClock()
    private let continuation: AsyncStream<RecognitionEvent>.Continuation
    private var configuration: RecognitionConfiguration?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var audioContinuation: AsyncStream<SonioxAudioChunk>.Continuation?
    private var audioSendTask: Task<Void, Never>?
    private var isAudioDrained = false
    private var assembler = SonioxUtteranceAssembler()
    private var expectsTranslation = false

    // Positions count captured samples since the session started, so timestamps stay
    // aligned with the recording even when audio is dropped or sent again.
    private var acceptedSampleCount = 0
    private var lostBeforePosition = 0
    private var streamStartPosition = 0
    private var streamPosition: Int?
    private var unconfirmedAudio: SonioxAudioHistory
    private var replayQueue: [SonioxAudioChunk] = []
    /// Audio before this position was captured before the current connection opened.
    private var liveStartPosition = 0
    private var backfills: [UUID: SonioxRecognitionEngine] = [:]
    private var isMissingBackfill = false

    private var connectedAt: ContinuousClock.Instant?
    private var lastPongAt: ContinuousClock.Instant?
    private var reconnectTask: Task<Void, Error>?
    private var reconnectGeneration = 0
    private var consecutiveReconnectAttempts = 0
    private var isInterrupted = false
    private var processedMilliseconds = 0.0
    private var lastProgressAt = ContinuousClock.now
    private var isFinalizing = false
    private var isStreamComplete = false
    private var isFinished = false
    private var terminalError: SonioxRecognitionError?

    public init(apiKey: String, session: URLSession = .shared) {
        self.init(apiKeyProvider: { apiKey }, session: session)
    }

    public init(
        apiKeyProvider: @escaping APIKeyProvider,
        session: URLSession = .shared
    ) {
        self.init(
            apiKeyProvider: apiKeyProvider,
            session: session,
            endpointURL: Self.defaultEndpointURL
        )
    }

    init(
        apiKeyProvider: @escaping APIKeyProvider,
        session: URLSession,
        endpointURL: URL,
        stallTimeout: Duration = .seconds(20),
        isBackfill: Bool = false
    ) {
        let pair = AsyncStream<RecognitionEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        events = pair.stream
        continuation = pair.continuation
        self.apiKeyProvider = apiKeyProvider
        self.session = session
        self.endpointURL = endpointURL
        self.stallTimeout = stallTimeout
        self.isBackfill = isBackfill
        unconfirmedAudio = SonioxAudioHistory(
            // A backfill lags behind its upload, and has only its own audio to keep.
            capacity: isBackfill ? .max : Int(Self.replayCapacitySeconds * Self.sampleRate)
        )
    }

    public func start(configuration: RecognitionConfiguration) async throws {
        guard !isFinished else { throw CancellationError() }
        guard socket == nil else { return }

        self.configuration = configuration
        expectsTranslation = configuration.translationTargetLanguage != nil
        assembler = SonioxUtteranceAssembler(expectsTranslation: expectsTranslation)
        consecutiveReconnectAttempts = 0
        let socket = try await openSocket()
        guard !Task.isCancelled, !isFinished else {
            socket.cancel(with: .goingAway, reason: nil)
            throw CancellationError()
        }

        // When the network is slow, keep the newest audio: live captions matter most, and
        // the local recording has everything.
        let audioPair = AsyncStream<SonioxAudioChunk>.makeStream(
            bufferingPolicy: .bufferingNewest(Self.audioQueueCapacity)
        )
        audioContinuation = audioPair.continuation
        audioSendTask = Task { [weak self] in
            await self?.sendAudio(audioPair.stream)
        }
        use(socket)
        continuation.yield(.started)
    }

    public func accept(_ frame: AudioFrame) async throws {
        if let terminalError { throw terminalError }
        guard !isFinalizing, !isFinished else { return }
        guard let audioContinuation else {
            throw SonioxRecognitionError.notStarted
        }
        guard abs(frame.sampleRate - Self.sampleRate) < 1 else {
            throw SonioxRecognitionError.invalidSampleRate(frame.sampleRate)
        }
        guard !frame.samples.isEmpty else { return }
        let chunk = SonioxAudioChunk(start: acceptedSampleCount, samples: frame.samples)
        acceptedSampleCount = chunk.end
        if case let .dropped(oldest) = audioContinuation.yield(chunk) {
            lostBeforePosition = max(lostBeforePosition, oldest.end)
        }
    }

    public func finalize() async throws {
        if let terminalError { throw terminalError }
        guard !isFinished, !isFinalizing else { return }
        guard let audioContinuation else {
            // Cancelled while connecting: make start() drop the socket it is opening.
            close()
            throw SonioxRecognitionError.notStarted
        }
        isFinalizing = true
        audioContinuation.finish()
        self.audioContinuation = nil

        try await finishStream(by: clock.now.advanced(by: Self.finalizationLimit))
    }

    /// Transcribes audio that an outage held back. Retries until it is done or closed.
    private func backfill(
        _ chunks: [SonioxAudioChunk],
        configuration: RecognitionConfiguration
    ) async throws {
        self.configuration = configuration
        expectsTranslation = configuration.translationTargetLanguage != nil
        replayQueue = chunks
        isAudioDrained = true
        isFinalizing = true
        try await finishStream(by: nil)
    }

    private func finishStream(by deadline: ContinuousClock.Instant?) async throws {
        lastProgressAt = clock.now
        var endedSocket: URLSessionWebSocketTask?
        while !isFinished, terminalError == nil, !Task.isCancelled {
            if let deadline {
                guard clock.now < deadline, await !isStalled() else { break }
            }
            // A reconnect replaces the socket, and the new stream needs its own end marker.
            if isAudioDrained, !isStreamComplete, let socket, endedSocket !== socket {
                do {
                    if let last = replayQueue.last { splitBacklog(continuingAt: last.end) }
                    try await sendReplay(on: socket)
                    try await socket.send(.string(""))
                    endedSocket = socket
                    continue
                } catch {
                    reconnectInBackground(after: error, failedSocket: socket)
                }
            } else if socket == nil, reconnectTask == nil {
                reconnectInBackground(after: nil, failedSocket: nil)
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        if let terminalError { throw terminalError }
        if !isFinished {
            // Captions so far are already delivered, so a missing part must not fail the class.
            if !backfills.isEmpty { isMissingBackfill = true }
            if !isStreamComplete {
                continuation.yield(
                    .interrupted(message: "结束时未收到 Soniox 的最后结果，结尾几秒字幕可能缺失")
                )
            }
            finishSuccessfully()
        }
    }

    private func isStalled() async -> Bool {
        var latest = lastProgressAt
        for backfill in backfills.values {
            latest = max(latest, await backfill.lastProgressAt)
        }
        return latest.duration(to: clock.now) > stallTimeout
    }

    private func sendAudio(_ stream: AsyncStream<SonioxAudioChunk>) async {
        defer { isAudioDrained = true }
        var batcher = SonioxAudioBatcher(targetSampleCount: Self.audioBatchSampleCount)
        var batchStart = 0
        var expectedStart = 0
        do {
            for await chunk in stream {
                try Task.checkCancellation()
                if chunk.start != expectedStart {
                    _ = batcher.finish()
                    batchStart = chunk.start
                }
                expectedStart = chunk.end
                for samples in batcher.append(chunk.samples) {
                    let batch = SonioxAudioChunk(start: batchStart, samples: samples)
                    batchStart = batch.end
                    try await send(batch)
                }
            }
            if let samples = batcher.finish() {
                try await send(SonioxAudioChunk(start: batchStart, samples: samples))
            }
        } catch is CancellationError {
            return
        } catch {
            fail(error as? SonioxRecognitionError ?? .server(error.localizedDescription))
        }
    }

    private func send(_ batch: SonioxAudioChunk) async throws {
        while true {
            try Task.checkCancellation()
            // Audio right after this batch was dropped, so the stream resumes later.
            guard batch.end > lostBeforePosition else { return }
            guard let currentSocket = socket else {
                try await reconnect(after: nil, failedSocket: nil)
                continue
            }
            // Audio from before the connection opened is all queued already, so it arrives
            // here at once and is divided when the first live batch follows.
            if batch.start < liveStartPosition {
                replayQueue.append(batch)
                return
            }
            do {
                splitBacklog(continuingAt: batch.start)
                try await sendReplay(on: currentSocket)
                if let streamPosition, streamPosition != batch.start {
                    // Soniox timestamps assume gapless audio; a new stream restarts them.
                    throw SonioxRetriableServerError(message: "网络过慢，部分音频未能上传")
                }
                try await transmit(batch, on: currentSocket)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await reconnect(after: error, failedSocket: currentSocket)
            }
        }
    }

    private func sendReplay(on currentSocket: URLSessionWebSocketTask) async throws {
        while let chunk = replayQueue.first {
            try await transmit(chunk, on: currentSocket)
            replayQueue.removeFirst()
        }
    }

    /// Leaves only the last seconds of a long backlog on the live connection.
    private func splitBacklog(continuingAt position: Int) {
        guard !isBackfill, !replayQueue.isEmpty else { return }
        let parts = SonioxBacklog.split(replayQueue, continuingAt: position)
        replayQueue = parts.live
        parts.backfills.forEach(startBackfill)
    }

    private func startBackfill(_ chunks: [SonioxAudioChunk]) {
        guard let configuration, backfills.count < Self.maximumBackfillCount else {
            isMissingBackfill = true
            return
        }
        let id = UUID()
        let engine = SonioxRecognitionEngine(
            apiKeyProvider: apiKeyProvider,
            session: session,
            endpointURL: endpointURL,
            isBackfill: true
        )
        backfills[id] = engine
        Task { [weak self] in
            async let isComplete = (try? await engine.backfill(
                chunks,
                configuration: configuration
            )) != nil
            for await event in engine.events {
                switch event {
                case .final, .bilingualFinal:
                    await self?.receiveBackfill(event)
                default:
                    // The live connection owns the unfinished caption and the status.
                    break
                }
            }
            await self?.finishBackfill(id, isComplete: isComplete)
        }
    }

    private func receiveBackfill(_ event: RecognitionEvent) {
        guard !isFinished else { return }
        continuation.yield(event)
    }

    private func finishBackfill(_ id: UUID, isComplete: Bool) {
        backfills[id] = nil
        if !isComplete { isMissingBackfill = true }
        if isStreamComplete, backfills.isEmpty { finishSuccessfully() }
    }

    private func transmit(
        _ chunk: SonioxAudioChunk,
        on currentSocket: URLSessionWebSocketTask
    ) async throws {
        if let connectedAt {
            let delay = SonioxCatchUpPolicy.delaySeconds(
                sentSeconds: Double((streamPosition ?? chunk.start) - streamStartPosition)
                    / Self.sampleRate,
                elapsedSeconds: connectedAt.duration(to: clock.now).timeInterval
            )
            if streamPosition != nil, delay > 0 {
                try await Task.sleep(for: .milliseconds(Int(delay * 1_000)))
            }
        }
        try ensureCurrent(currentSocket)
        if streamPosition == nil {
            streamStartPosition = chunk.start
            assembler.startTimeline(at: Double(chunk.start) / Self.sampleRate)
        }
        try await currentSocket.send(.data(SonioxPCMEncoder.encode(chunk.samples)))
        try ensureCurrent(currentSocket)
        streamPosition = chunk.end
        unconfirmedAudio.append(chunk)
    }

    /// The receive loop can replace the socket while a send is suspended.
    private func ensureCurrent(_ currentSocket: URLSessionWebSocketTask) throws {
        guard socket === currentSocket else {
            throw SonioxRetriableServerError(message: "连接已更换")
        }
    }

    private func openSocket() async throws -> URLSessionWebSocketTask {
        guard let configuration else { throw SonioxRecognitionError.notStarted }
        let apiKey = try await apiKeyProvider()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { throw SonioxRecognitionError.missingAPIKey }
        let startRequest = try SonioxStartRequestBuilder.make(configuration: configuration)

        // Soniox refuses keys sent in the start request from 15 January 2027.
        var request = URLRequest(url: endpointURL)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.resume()
        let timeout = Task {
            try await Task.sleep(for: Self.connectionTimeout)
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        do {
            try await socket.send(.string(String(decoding: startRequest, as: UTF8.self)))
            return socket
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            if let status = (socket.response as? HTTPURLResponse)?.statusCode,
               let rejection = SonioxReconnectPolicy.permanentRejection(status: status) {
                throw rejection
            }
            throw error
        }
    }

    private func use(_ newSocket: URLSessionWebSocketTask) {
        socket = newSocket
        streamPosition = nil
        processedMilliseconds = 0
        connectedAt = clock.now
        lastPongAt = clock.now
        receiveTask = Task { [weak self, newSocket] in
            await self?.receiveMessages(from: newSocket)
        }
        pingTask?.cancel()
        pingTask = Task { [weak self, newSocket] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard !Task.isCancelled,
                      await self?.checkConnection(newSocket) == true else { return }
            }
        }
    }

    /// A Wi-Fi change can leave the socket open but dead for a long time.
    private func checkConnection(_ currentSocket: URLSessionWebSocketTask) -> Bool {
        guard !isFinished, !isStreamComplete, socket === currentSocket, let lastPongAt else {
            return false
        }
        if lastPongAt.duration(to: clock.now) > Self.pongTimeout {
            Task {
                try? await self.reconnect(
                    after: SonioxRetriableServerError(message: "连接无响应"),
                    failedSocket: currentSocket
                )
            }
            return false
        }
        currentSocket.sendPing { [weak self] error in
            guard error == nil else { return }
            Task { [weak self] in await self?.recordPong(from: currentSocket) }
        }
        return true
    }

    private func recordPong(from currentSocket: URLSessionWebSocketTask) {
        guard socket === currentSocket else { return }
        lastPongAt = clock.now
    }

    private func receiveMessages(from currentSocket: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled, !isFinished, !isStreamComplete {
                let message = try await currentSocket.receive()
                // Audio behind late results from a replaced connection is sent again.
                guard socket === currentSocket else { return }
                let data: Data
                switch message {
                case let .data(value):
                    data = value
                case let .string(value):
                    data = Data(value.utf8)
                @unknown default:
                    continue
                }
                try receive(data)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !isFinished else { return }
            do {
                try await reconnect(after: error, failedSocket: currentSocket)
            } catch is CancellationError {
                return
            } catch {
                fail(error as? SonioxRecognitionError ?? .server(error.localizedDescription))
            }
        }
    }

    private func receive(_ data: Data) throws {
        let response = try JSONDecoder().decode(SonioxResponse.self, from: data)
        if let errorType = response.errorType {
            let message = [errorType, response.errorMessage]
                .compactMap { $0 }
                .joined(separator: ": ")
            if SonioxReconnectPolicy.shouldReconnect(errorType: errorType) {
                throw SonioxRetriableServerError(message: message)
            }
            fail(message)
            return
        }
        consecutiveReconnectAttempts = 0
        if isInterrupted {
            isInterrupted = false
            continuation.yield(.started)
        }
        let processed = max(
            response.finalAudioProcessedMilliseconds ?? 0,
            response.totalAudioProcessedMilliseconds ?? 0
        )
        if processed > processedMilliseconds {
            processedMilliseconds = processed
            lastProgressAt = clock.now
        }
        if let finalMilliseconds = response.finalAudioProcessedMilliseconds {
            unconfirmedAudio.discard(
                before: streamStartPosition
                    + Int(finalMilliseconds / 1_000 * Self.sampleRate)
            )
        }

        for event in assembler.consume(response) {
            continuation.yield(event.recognitionEvent)
        }
        if response.finished == true {
            guard isFinalizing else {
                throw SonioxRetriableServerError(message: "服务端提前结束了连接")
            }
            isStreamComplete = true
            if let final = assembler.finish() {
                continuation.yield(final.recognitionEvent)
            }
            if backfills.isEmpty { finishSuccessfully() }
        }
    }

    private func reconnect(
        after error: Error?,
        failedSocket: URLSessionWebSocketTask?
    ) async throws {
        guard !isFinished else { throw CancellationError() }
        if let currentSocket = socket, currentSocket !== failedSocket { return }
        if let reconnectTask {
            try await reconnectTask.value
            return
        }

        if let failedSocket, socket === failedSocket {
            socket = nil
            failedSocket.cancel(with: .goingAway, reason: nil)
        }
        reconnectGeneration += 1
        let generation = reconnectGeneration
        let lastErrorMessage = error?.localizedDescription ?? "连接已断开"
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.performReconnect(lastErrorMessage: lastErrorMessage)
        }
        reconnectTask = task
        do {
            try await task.value
            if reconnectGeneration == generation { reconnectTask = nil }
        } catch {
            if reconnectGeneration == generation { reconnectTask = nil }
            throw error
        }
    }

    private func reconnectInBackground(
        after error: Error?,
        failedSocket: URLSessionWebSocketTask?
    ) {
        Task {
            do {
                try await reconnect(after: error, failedSocket: failedSocket)
            } catch is CancellationError {
                return
            } catch {
                fail(error as? SonioxRecognitionError ?? .server(error.localizedDescription))
            }
        }
    }

    /// Retries until it succeeds or the session ends: the recording keeps running, so an
    /// outage should only cost the captions it covers.
    private func performReconnect(lastErrorMessage: String) async throws {
        if !isInterrupted {
            isInterrupted = true
            continuation.yield(.interrupted(message: lastErrorMessage))
        }
        while true {
            consecutiveReconnectAttempts += 1
            let delay = Duration.milliseconds(
                SonioxReconnectPolicy.delayMilliseconds(
                    forAttempt: consecutiveReconnectAttempts
                )
            )
            try await waitBeforeReconnecting(delay)

            let newSocket: URLSessionWebSocketTask
            do {
                newSocket = try await openSocket()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as SonioxRecognitionError {
                throw error
            } catch {
                try Task.checkCancellation()
                continue
            }
            guard !isFinished, !Task.isCancelled else {
                newSocket.cancel(with: .goingAway, reason: nil)
                throw CancellationError()
            }
            if let partial = assembler.finish() {
                continuation.yield(partial.recognitionEvent)
            }
            assembler = SonioxUtteranceAssembler(expectsTranslation: expectsTranslation)
            replayQueue = unconfirmedAudio.drain() + replayQueue
            liveStartPosition = acceptedSampleCount
            use(newSocket)
            return
        }
    }

    /// Ends a long wait early when the user stops, because the last sentences are still due.
    private func waitBeforeReconnecting(_ delay: Duration) async throws {
        let start = clock.now
        while start.duration(to: clock.now)
            < (isFinalizing && !isBackfill ? min(delay, .seconds(1)) : delay) {
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private func finishSuccessfully() {
        guard !isFinished else { return }
        if let final = assembler.finish() {
            continuation.yield(final.recognitionEvent)
        }
        if isMissingBackfill {
            continuation.yield(.interrupted(message: "断网期间的部分字幕未能补上"))
        }
        continuation.yield(.finished)
        close()
    }

    private func fail(_ message: String) {
        fail(.server(message))
    }

    private func fail(_ error: SonioxRecognitionError) {
        guard !isFinished else { return }
        terminalError = error
        if let final = assembler.finish() {
            continuation.yield(final.recognitionEvent)
        }
        continuation.yield(.failed(message: error.localizedDescription))
        close()
    }

    private func close() {
        isFinished = true
        continuation.finish()
        audioContinuation?.finish()
        audioContinuation = nil
        audioSendTask?.cancel()
        audioSendTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        pingTask?.cancel()
        pingTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        receiveTask = nil
        for backfill in backfills.values {
            Task { await backfill.close() }
        }
        backfills.removeAll()
        replayQueue.removeAll()
        _ = unconfirmedAudio.drain()
    }
}

private struct SonioxRetriableServerError: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? { message }
}

struct SonioxAudioChunk: Equatable, Sendable {
    var start: Int
    var samples: [Float]

    var end: Int { start + samples.count }
}

/// Audio that was sent but not yet turned into final text. It is sent again after a
/// reconnect, so an interruption does not swallow the sentence being spoken.
struct SonioxAudioHistory {
    private let capacity: Int
    private var chunks: [SonioxAudioChunk] = []
    private var sampleCount = 0

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    mutating func append(_ chunk: SonioxAudioChunk) {
        chunks.append(chunk)
        sampleCount += chunk.samples.count
        while sampleCount > capacity, !chunks.isEmpty {
            sampleCount -= chunks.removeFirst().samples.count
        }
    }

    mutating func discard(before position: Int) {
        while let first = chunks.first, first.start < position {
            if first.end <= position {
                sampleCount -= chunks.removeFirst().samples.count
            } else {
                let excess = position - first.start
                chunks[0] = SonioxAudioChunk(
                    start: position,
                    samples: Array(first.samples.dropFirst(excess))
                )
                sampleCount -= excess
            }
        }
    }

    mutating func drain() -> [SonioxAudioChunk] {
        defer {
            chunks.removeAll()
            sampleCount = 0
        }
        return chunks
    }
}

/// In a real class Soniox worked through a backlog only about 1.1 times as fast as real time,
/// so audio that waited out an outage would hold back every later caption by nearly as much.
/// A long backlog gets connections of its own.
enum SonioxBacklog {
    static let maximumLiveSeconds = 5.0
    static let maximumPieceSeconds = 30.0
    /// A cut may move this far to land in a pause instead of inside a word.
    static let pauseSearchSeconds = 3.0

    static func split(
        _ chunks: [SonioxAudioChunk],
        continuingAt position: Int
    ) -> (backfills: [[SonioxAudioChunk]], live: [SonioxAudioChunk]) {
        // One stream cannot contain gaps: Soniox timestamps assume continuous audio.
        var runs: [[SonioxAudioChunk]] = []
        for chunk in chunks {
            if runs.last?.last?.end == chunk.start {
                runs[runs.count - 1].append(chunk)
            } else {
                runs.append([chunk])
            }
        }

        var live: [SonioxAudioChunk] = []
        if let run = runs.last, run.last?.end == position {
            runs.removeLast()
            if sampleCount(run) <= samples(maximumLiveSeconds) {
                live = run
            } else {
                let cut = quietestIndex(
                    in: run,
                    from: position - samples(pauseSearchSeconds),
                    to: position
                )
                runs.append(Array(run[..<cut]))
                live = Array(run[cut...])
            }
        }
        return (runs.flatMap(pieces), live)
    }

    /// Pieces are transcribed side by side, so the whole backlog takes as long as one piece.
    private static func pieces(of run: [SonioxAudioChunk]) -> [[SonioxAudioChunk]] {
        let length = sampleCount(run)
        let limit = samples(maximumPieceSeconds)
        let count = (length + limit - 1) / limit
        var pieces: [[SonioxAudioChunk]] = []
        var remaining = run
        for number in stride(from: 1, to: count, by: 1) {
            let target = run[0].start + length * number / count
            let margin = samples(pauseSearchSeconds) / 2
            let cut = quietestIndex(in: remaining, from: target - margin, to: target + margin)
            pieces.append(Array(remaining[..<cut]))
            remaining = Array(remaining[cut...])
        }
        return (pieces + [remaining]).filter { !$0.isEmpty }
    }

    /// The chunk in the range that is quietest together with the one before it.
    private static func quietestIndex(
        in chunks: [SonioxAudioChunk],
        from lowerBound: Int,
        to upperBound: Int
    ) -> Int {
        let candidates = chunks.indices.dropFirst().filter {
            chunks[$0].start >= lowerBound && chunks[$0].start < upperBound
        }
        return candidates.min {
            energy(chunks[$0 - 1]) + energy(chunks[$0])
                < energy(chunks[$1 - 1]) + energy(chunks[$1])
        } ?? chunks.endIndex
    }

    private static func energy(_ chunk: SonioxAudioChunk) -> Float {
        chunk.samples.reduce(0) { $0 + $1 * $1 } / Float(max(1, chunk.samples.count))
    }

    private static func sampleCount(_ run: [SonioxAudioChunk]) -> Int {
        (run.last?.end ?? 0) - (run.first?.start ?? 0)
    }

    private static func samples(_ seconds: Double) -> Int {
        Int(seconds * SonioxRecognitionEngine.sampleRate)
    }
}

/// Soniox may drop clients that upload long bursts, so backlog is sent at a limited pace.
enum SonioxCatchUpPolicy {
    static let initialBurstSeconds = 5.0
    static let maximumSpeed = 4.0

    static func delaySeconds(sentSeconds: Double, elapsedSeconds: Double) -> Double {
        max(0, (sentSeconds - initialBurstSeconds) / maximumSpeed - elapsedSeconds)
    }
}

private extension Duration {
    var timeInterval: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}

enum SonioxReconnectPolicy {
    static func shouldReconnect(errorType: String) -> Bool {
        switch errorType {
        case "service_unavailable", "request_timeout", "internal_error",
             "max_duration_reached", "limit_exceeded",
             "max_concurrent_connections_reached":
            return true
        default:
            return false
        }
    }

    /// Statuses that retrying cannot fix, when the connection is refused before it opens.
    static func permanentRejection(status: Int) -> SonioxRecognitionError? {
        switch status {
        case 401, 403:
            return .unauthorized
        case 402:
            return .server("账户余额不足")
        default:
            return nil
        }
    }

    static func delayMilliseconds(forAttempt attempt: Int) -> Int {
        min(5_000, 1_000 * (1 << min(max(attempt - 1, 0), 3)))
    }
}

enum SonioxModel {
    static let realtime = "stt-rt-v6"
    static let recording = "stt-async-v6"
}

enum SonioxStartRequestBuilder {
    static func make(configuration: RecognitionConfiguration) throws -> Data {
        // Soniox's default endpoint timing is the most accurate, and words are shown before
        // the endpoint anyway, so waiting longer does not delay the captions.
        var request: [String: Any] = [
            "model": SonioxModel.realtime,
            "audio_format": "pcm_s16le",
            "sample_rate": Int(SonioxRecognitionEngine.sampleRate),
            "num_channels": 1,
            "enable_endpoint_detection": true,
        ]
        request.merge(sharedOptions(configuration: configuration)) { _, new in new }
        return try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
    }

    /// Options that live and recorded audio have in common.
    static func sharedOptions(configuration: RecognitionConfiguration) -> [String: Any] {
        var options: [String: Any] = [
            "language_hints": ["en", "zh"],
            "language_hints_strict": true,
            "enable_language_identification": true,
            "enable_speaker_diarization": configuration.identifiesSpeakers,
            "client_reference_id": "lingoslate",
        ]
        if let targetLanguage = configuration.translationTargetLanguage {
            options["translation"] = [
                "type": "one_way",
                "target_language": targetLanguage,
            ]
        }
        let context = makeContext(for: configuration)
        if !context.isEmpty { options["context"] = context }
        return options
    }

    private static func makeContext(for configuration: RecognitionConfiguration) -> [String: Any] {
        var terms: [String] = []
        var seen: Set<String> = []
        let courseTerms = configuration.course.recognitionTerms ?? []
        let glossaryTerms = configuration.approvedTerms.flatMap { [$0.source] + $0.aliases }
        for term in configuration.recognitionHints + courseTerms + glossaryTerms {
            guard let term = recognitionHint(
                for: term.trimmingCharacters(in: .whitespacesAndNewlines)
            ) else { continue }
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { continue }
            terms.append(String(term.prefix(120)))
        }

        var general: [[String: String]] = []
        func append(_ key: String, _ value: String?) {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return }
            general.append(["key": key, "value": String(value.prefix(500))])
        }
        append("course", configuration.course.name)
        append("course_code", configuration.course.code)
        append("domain", configuration.course.domain)
        append("topic", configuration.course.roughDescription)
        append("organization", configuration.organizationName)
        append("lecturer", configuration.course.lecturerNames.joined(separator: ", "))
        append("lecturer_accent", configuration.course.lecturerAccent?.displayName)

        var context: [String: Any] = [:]
        if !general.isEmpty { context["general"] = general }
        if !terms.isEmpty { context["terms"] = Array(terms.prefix(200)) }
        if configuration.translationTargetLanguage != nil {
            var translationTerms: [[String: String]] = []
            var seenTranslationSources: Set<String> = []
            for term in configuration.approvedTerms {
                let target = term.target.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !target.isEmpty else { continue }
                for source in [term.source] + term.aliases {
                    let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !source.isEmpty,
                          seenTranslationSources.insert(source.lowercased()).inserted else {
                        continue
                    }
                    translationTerms.append([
                        "source": String(source.prefix(120)),
                        "target": String(target.prefix(120)),
                    ])
                }
            }
            if !translationTerms.isEmpty {
                context["translation_terms"] = Array(translationTerms.prefix(200))
            }
        }

        return context
    }

    private static func recognitionHint(for term: String) -> String? {
        switch term.lowercased() {
        case "cloudtrail", "cloud trail", "aws cloudtrail":
            return nil
        default:
            return term
        }
    }
}

struct SonioxAudioBatcher {
    private let targetSampleCount: Int
    private var pendingSamples: [Float] = []

    init(targetSampleCount: Int) {
        self.targetSampleCount = max(1, targetSampleCount)
        pendingSamples.reserveCapacity(self.targetSampleCount * 2)
    }

    mutating func append(_ samples: [Float]) -> [[Float]] {
        guard !samples.isEmpty else { return [] }
        pendingSamples.append(contentsOf: samples)

        var batches: [[Float]] = []
        var consumed = 0
        while pendingSamples.count - consumed >= targetSampleCount {
            let end = consumed + targetSampleCount
            batches.append(Array(pendingSamples[consumed..<end]))
            consumed = end
        }
        if consumed > 0 {
            pendingSamples.removeFirst(consumed)
        }
        return batches
    }

    mutating func finish() -> [Float]? {
        guard !pendingSamples.isEmpty else { return nil }
        defer { pendingSamples.removeAll(keepingCapacity: false) }
        return pendingSamples
    }
}

private enum SonioxPCMEncoder {
    static func encode(_ samples: [Float]) -> Data {
        let values = samples.map { sample -> Int16 in
            let clipped = min(max(sample, -1), 1)
            return Int16((clipped * Float(Int16.max)).rounded()).littleEndian
        }
        return values.withUnsafeBytes { Data($0) }
    }
}

struct SonioxResponse: Decodable {
    var tokens: [SonioxToken] = []
    var finalAudioProcessedMilliseconds: Double? = nil
    var totalAudioProcessedMilliseconds: Double? = nil
    var finished: Bool? = nil
    var errorType: String? = nil
    var errorMessage: String? = nil

    enum CodingKeys: String, CodingKey {
        case tokens
        case finalAudioProcessedMilliseconds = "final_audio_proc_ms"
        case totalAudioProcessedMilliseconds = "total_audio_proc_ms"
        case finished
        case errorType = "error_type"
        case errorMessage = "error_message"
    }
}

struct SonioxToken: Decodable, Equatable {
    var text: String
    var startMilliseconds: Double?
    var endMilliseconds: Double?
    var isFinal: Bool
    var speaker: String?
    var language: String?
    var translationStatus: String? = nil
    var sourceLanguage: String? = nil

    enum CodingKeys: String, CodingKey {
        case text
        case startMilliseconds = "start_ms"
        case endMilliseconds = "end_ms"
        case isFinal = "is_final"
        case speaker
        case language
        case translationStatus = "translation_status"
        case sourceLanguage = "source_language"
    }
}

enum SonioxAssembledEvent: Equatable {
    static let provider = "soniox-\(SonioxModel.realtime)"
    static let translationProvider = "soniox-translation-\(SonioxModel.realtime)"

    case provisional(
        id: UUID,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        provider: String
    )
    case final(
        id: UUID,
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        speaker: String?,
        provider: String
    )
    case bilingualProvisional(BilingualRecognitionResult)
    case bilingualFinal(BilingualRecognitionResult)

    var recognitionEvent: RecognitionEvent {
        switch self {
        case let .provisional(id, text, startTime, endTime, provider):
            return .provisional(
                id: id,
                text: text,
                startTime: startTime,
                endTime: endTime,
                provider: provider
            )
        case let .final(id, text, startTime, endTime, speaker, provider):
            return .final(
                id: id,
                text: text,
                startTime: startTime,
                endTime: endTime,
                speaker: speaker,
                provider: provider
            )
        case let .bilingualProvisional(result):
            return .bilingualProvisional(result)
        case let .bilingualFinal(result):
            return .bilingualFinal(result)
        }
    }
}

struct SonioxUtteranceAssembler {
    private static let softCommitFallbackDuration: TimeInterval = 30

    private let expectsTranslation: Bool
    private let softCommitMinimumDuration: TimeInterval
    private var timeOffset: TimeInterval
    private var segmentID = UUID()
    private var finalSourceTokens: [SonioxToken] = []
    private var finalTranslationTokens: [SonioxToken] = []
    private var lastAudioTime: TimeInterval = 0

    init(
        expectsTranslation: Bool = false,
        timeOffset: TimeInterval = 0,
        softCommitMinimumDuration: TimeInterval = 12
    ) {
        self.expectsTranslation = expectsTranslation
        self.softCommitMinimumDuration = softCommitMinimumDuration
        self.timeOffset = max(0, timeOffset)
    }

    mutating func startTimeline(at offset: TimeInterval) {
        timeOffset = max(0, offset)
    }

    mutating func consume(_ response: SonioxResponse) -> [SonioxAssembledEvent] {
        lastAudioTime = max(
            lastAudioTime,
            timeOffset + (response.totalAudioProcessedMilliseconds ?? 0) / 1_000
        )
        var events: [SonioxAssembledEvent] = []
        var provisionalSourceTokens: [SonioxToken] = []
        var provisionalTranslationTokens: [SonioxToken] = []
        var reachedEndpoint = false

        for token in response.tokens {
            if token.isFinal, token.text == "<end>" || token.text == "<fin>" {
                reachedEndpoint = true
            } else if token.translationStatus == "translation" {
                if token.isFinal {
                    finalTranslationTokens.append(token)
                } else {
                    provisionalTranslationTokens.append(token)
                }
            } else if token.isFinal {
                finalSourceTokens.append(token)
            } else {
                provisionalSourceTokens.append(token)
            }
        }

        if reachedEndpoint {
            finalSourceTokens.append(contentsOf: provisionalSourceTokens)
            finalTranslationTokens.append(contentsOf: provisionalTranslationTokens)
            if let final = flush() { events.append(final) }
            return events
        }

        if shouldSoftCommit(), let final = flush() {
            events.append(final)
        }

        let visibleSourceTokens = finalSourceTokens + provisionalSourceTokens
        let visibleTranslationTokens = finalTranslationTokens + provisionalTranslationTokens
        if let text = joinedText(visibleSourceTokens) {
            let times = timeRange(visibleSourceTokens)
            if expectsTranslation {
                events.append(
                    .bilingualProvisional(
                        bilingualResult(
                            sourceText: text,
                            translatedText: joinedText(visibleTranslationTokens),
                            sourceTokens: visibleSourceTokens,
                            startTime: times.start,
                            endTime: times.end
                        )
                    )
                )
            } else {
                events.append(
                    .provisional(
                        id: segmentID,
                        text: text,
                        startTime: times.start,
                        endTime: times.end,
                        provider: SonioxAssembledEvent.provider
                    )
                )
            }
        }
        return events
    }

    mutating func finish() -> SonioxAssembledEvent? {
        flush()
    }

    private mutating func flush() -> SonioxAssembledEvent? {
        defer {
            finalSourceTokens.removeAll(keepingCapacity: true)
            finalTranslationTokens.removeAll(keepingCapacity: true)
            segmentID = UUID()
        }
        guard let text = joinedText(finalSourceTokens) else { return nil }
        let times = timeRange(finalSourceTokens)
        if expectsTranslation {
            return .bilingualFinal(
                bilingualResult(
                    sourceText: text,
                    translatedText: joinedText(finalTranslationTokens),
                    sourceTokens: finalSourceTokens,
                    startTime: times.start,
                    endTime: times.end
                )
            )
        }
        return .final(
            id: segmentID,
            text: text,
            startTime: times.start,
            endTime: times.end,
            speaker: dominantSpeaker(finalSourceTokens),
            provider: SonioxAssembledEvent.provider
        )
    }

    private func bilingualResult(
        sourceText: String,
        translatedText: String?,
        sourceTokens: [SonioxToken],
        startTime: TimeInterval,
        endTime: TimeInterval
    ) -> BilingualRecognitionResult {
        BilingualRecognitionResult(
            id: segmentID,
            sourceText: sourceText,
            translatedText: translatedText,
            sourceLanguage: dominantLanguage(sourceTokens),
            startTime: startTime,
            endTime: endTime,
            speaker: dominantSpeaker(sourceTokens),
            recognitionProvider: SonioxAssembledEvent.provider,
            translationProvider: SonioxAssembledEvent.translationProvider
        )
    }

    private func joinedText(_ tokens: [SonioxToken]) -> String? {
        let text = tokens.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func timeRange(_ tokens: [SonioxToken]) -> (start: TimeInterval, end: TimeInterval) {
        let start = tokens.compactMap(\.startMilliseconds).min()
            .map { timeOffset + $0 / 1_000 }
            ?? lastAudioTime
        let end = tokens.compactMap(\.endMilliseconds).max()
            .map { timeOffset + $0 / 1_000 }
            ?? lastAudioTime
        return (max(0, start), max(start, end))
    }

    private func dominantSpeaker(_ tokens: [SonioxToken]) -> String? {
        let counts = tokens.compactMap(\.speaker).reduce(into: [String: Int]()) {
            $0[$1, default: 0] += 1
        }
        return counts.max { $0.value < $1.value }?.key
    }

    private func dominantLanguage(_ tokens: [SonioxToken]) -> String? {
        let counts = tokens.compactMap(\.language).reduce(into: [String: Int]()) {
            $0[$1, default: 0] += 1
        }
        return counts.max { $0.value < $1.value }?.key
            ?? finalTranslationTokens.compactMap(\.sourceLanguage).first
    }

    private func shouldSoftCommit() -> Bool {
        guard let sourceText = joinedText(finalSourceTokens),
              hasSentenceTerminator(sourceText) else { return false }
        let times = timeRange(finalSourceTokens)
        guard times.end - times.start >= softCommitMinimumDuration else {
            return false
        }
        // Speech that is already in the target language arrives without a translation.
        guard expectsTranslation,
              let translatableText = joinedText(
                  finalSourceTokens.filter { $0.translationStatus != "none" }
              ) else { return true }
        guard let translatedText = joinedText(finalTranslationTokens),
              hasSentenceTerminator(translatedText) else { return false }
        // Translation tokens trail the source. Committing while a sentence is still
        // untranslated would attach its translation to the next caption.
        return sentenceCount(translatedText) >= sentenceCount(translatableText)
            || times.end - times.start >= Self.softCommitFallbackDuration
    }

    private func sentenceCount(_ text: String) -> Int {
        let characters = Array(text)
        return characters.indices.filter { index in
            if "。！？".contains(characters[index]) { return true }
            guard ".!?".contains(characters[index]) else { return false }
            // Skip decimals, versions and domains such as "3.5".
            let next = index + 1
            return next == characters.count || !characters[next].isLetter
                && !characters[next].isNumber && !".!?".contains(characters[next])
        }.count
    }

    private func hasSentenceTerminator(_ text: String) -> Bool {
        let trailingCharacters = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: "\"'”’)]}》」』")
        )
        guard let finalCharacter = text
            .trimmingCharacters(in: trailingCharacters)
            .last else { return false }
        return ".!?。！？".contains(finalCharacter)
    }
}
