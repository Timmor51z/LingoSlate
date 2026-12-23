import AudioToolbox
@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import LingoSlateCore

public enum SystemAudioCaptureError: LocalizedError, Sendable {
    case noOutputDevice
    case noMicrophone
    case unavailable(step: String, status: Int32)

    public var errorDescription: String? {
        switch self {
        case .noOutputDevice:
            return "没有找到正在使用的耳机或扬声器"
        case .noMicrophone:
            return "没有找到可用的麦克风"
        case let .unavailable(step, status):
            return "无法收取电脑声音（\(step)，错误 \(status)）"
        }
    }
}

/// Captures what the Mac plays, so meetings can be captioned with headphones on, and
/// optionally mixes in a microphone.
public actor SystemAudioCapture: RecordingAudioCaptureEngine {
    private static let outputSampleRate = 16_000.0
    private static let stallTimeout: TimeInterval = 3
    private static let minimumReconnectInterval: TimeInterval = 10
    private static let maximumReconnectFailures = 10

    public nonisolated let events: AsyncStream<AudioCaptureEvent>
    public nonisolated let recordingFrames: AsyncStream<AudioFrame>

    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingContinuation: AsyncStream<AudioFrame>.Continuation
    private let includesMicrophone: Bool
    private let microphoneUID: String?
    private let sink: SystemAudioSink
    private var tap: SystemAudioTap?
    private var route: SystemAudioRoute?
    private var monitorTask: Task<Void, Never>?
    private var connectedAt: TimeInterval = 0
    private var reconnectFailures = 0
    private var isRunning = false
    private var isFinished = false
    private var isConnecting = false
    private var lastDiagnostics: AudioCaptureDiagnostics?

    public init(includesMicrophone: Bool, microphoneUID: String? = nil) {
        let pair = AsyncStream<AudioCaptureEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        let recordingPair = AsyncStream<AudioFrame>.makeStream(
            bufferingPolicy: .bufferingNewest(1_024)
        )
        events = pair.stream
        continuation = pair.continuation
        recordingFrames = recordingPair.stream
        recordingContinuation = recordingPair.continuation
        self.includesMicrophone = includesMicrophone
        self.microphoneUID = microphoneUID
        sink = SystemAudioSink(
            includesMicrophone: includesMicrophone,
            continuation: pair.continuation,
            recordingContinuation: recordingPair.continuation
        )
    }

    /// macOS asks about system audio itself when the capture starts, and reports a refusal
    /// only as silence.
    public func requestPermission() async -> Bool {
        includesMicrophone ? await MicrophonePermission.request() : true
    }

    public func start() async throws {
        guard !isRunning, !isConnecting else { return }
        guard !isFinished else { throw MicrophoneCaptureError.cancelled }
        try await connect()
        isRunning = true
        continuation.yield(.started(sampleRate: Self.outputSampleRate))
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.monitor()
            }
        }
    }

    public func stop() async {
        guard !isFinished else { return }
        lastDiagnostics = makeDiagnostics()
        isFinished = true
        isRunning = false
        monitorTask?.cancel()
        monitorTask = nil
        disconnect()
        continuation.yield(.stopped)
        continuation.finish()
        recordingContinuation.finish()
    }

    public func captureDiagnostics() async -> AudioCaptureDiagnostics? {
        lastDiagnostics ?? makeDiagnostics()
    }

    private func connect() async throws {
        isConnecting = true
        defer { isConnecting = false }
        let route = try SystemAudioRoute.current(
            includesMicrophone: includesMicrophone,
            microphoneUID: microphoneUID
        )
        let tap = try await Self.makeTap(route: route, sink: sink)
        guard !isFinished else {
            Self.stopInBackground(tap)
            throw MicrophoneCaptureError.cancelled
        }
        self.tap = tap
        self.route = route
        sink.begin()
        connectedAt = ProcessInfo.processInfo.systemUptime
    }

    private func disconnect() {
        if let tap { Self.stopInBackground(tap) }
        tap = nil
    }

    /// Core Audio blocks until the user answers the permission prompt, so it runs on a
    /// background thread and cancelling does not wait for the answer.
    private static func makeTap(
        route: SystemAudioRoute,
        sink: SystemAudioSink
    ) async throws -> SystemAudioTap {
        let taps = AsyncThrowingStream<SystemAudioTap, Error> { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.yield(try SystemAudioTap(route: route, sink: sink))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        for try await tap in taps { return tap }
        throw CancellationError()
    }

    private static func stopInBackground(_ tap: SystemAudioTap) {
        DispatchQueue.global(qos: .userInitiated).async { tap.stop() }
    }

    /// Headphones that connect, disconnect or switch to call quality change the device or its
    /// sample rate, and the tap has to be created again.
    private func monitor() async {
        guard isRunning, !isFinished, !isConnecting else { return }
        sink.fillSilence()
        let now = ProcessInfo.processInfo.systemUptime
        let current = try? SystemAudioRoute.current(
            includesMicrophone: includesMicrophone,
            microphoneUID: microphoneUID
        )
        let isStalled = sink.secondsSinceLastBuffer(at: now) > Self.stallTimeout
            && now - connectedAt > Self.minimumReconnectInterval
        guard tap == nil || current != route || isStalled else { return }

        disconnect()
        do {
            try await connect()
            reconnectFailures = 0
        } catch {
            guard !isFinished else { return }
            reconnectFailures += 1
            if reconnectFailures == Self.maximumReconnectFailures {
                continuation.yield(.failed(message: error.localizedDescription))
            }
        }
    }

    private func makeDiagnostics() -> AudioCaptureDiagnostics? {
        guard let route else { return nil }
        let counters = sink.diagnosticCounters
        return AudioCaptureDiagnostics(
            inputDeviceName: route.microphone.map { "电脑声音 + \($0.name)" } ?? "电脑声音",
            inputDeviceUID: route.microphone?.uid,
            inputSampleRate: route.main.sampleRate,
            recognitionDroppedFrameCount: counters.0,
            recordingDroppedFrameCount: counters.1,
            routeChangeCount: counters.2
        )
    }
}

struct SystemAudioRoute: Equatable, Sendable {
    struct Device: Equatable, Sendable {
        var uid: String
        var name: String
        var sampleRate: Double
    }

    var output: Device
    var microphone: Device?

    /// Its clock drives the capture.
    var main: Device { microphone ?? output }

    static func current(
        includesMicrophone: Bool,
        microphoneUID: String?
    ) throws -> SystemAudioRoute {
        guard let output = CoreAudioInputDevices.defaultOutputDevice() else {
            throw SystemAudioCaptureError.noOutputDevice
        }
        var microphone: Device?
        if includesMicrophone {
            guard let device = microphoneUID.flatMap(CoreAudioInputDevices.device(forUID:))
                ?? CoreAudioInputDevices.defaultDevice() else {
                throw SystemAudioCaptureError.noMicrophone
            }
            microphone = Device(
                uid: device.uid,
                name: device.name,
                sampleRate: CoreAudioInputDevices.sampleRate(of: device.id) ?? 0
            )
        }
        return SystemAudioRoute(
            output: Device(
                uid: output.uid,
                name: output.name,
                sampleRate: CoreAudioInputDevices.sampleRate(of: output.id) ?? 0
            ),
            microphone: microphone
        )
    }
}

/// Owns the Core Audio objects. A tap only delivers audio inside an aggregate device.
private final class SystemAudioTap: @unchecked Sendable {
    private let lock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procedureID: AudioDeviceIOProcID?

    init(route: SystemAudioRoute, sink: SystemAudioSink) throws {
        do {
            try start(route: route, sink: sink)
        } catch {
            stop()
            throw error
        }
    }

    /// Covers a tap that was finished after the user had already cancelled.
    deinit { stop() }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        if aggregateID != kAudioObjectUnknown {
            if let procedureID {
                AudioDeviceStop(aggregateID, procedureID)
                AudioDeviceDestroyIOProcID(aggregateID, procedureID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procedureID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func start(route: SystemAudioRoute, sink: SystemAudioSink) throws {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        description.name = "LingoSlate"
        description.isPrivate = true
        try check(AudioHardwareCreateProcessTap(description, &tapID), "创建")

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "LingoSlate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: route.main.uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: route.main.uid]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ],
            ],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID),
            "连接"
        )
        let sampleRate = CoreAudioInputDevices.sampleRate(of: aggregateID)
            ?? route.main.sampleRate
        try sink.prepare(sampleRate: sampleRate)

        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procedureID, aggregateID, sink.queue) {
                _, input, _, _, _ in
                sink.receive(input)
            },
            "读取"
        )
        try check(AudioDeviceStart(aggregateID, procedureID), "启动")
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else {
            throw SystemAudioCaptureError.unavailable(step: step, status: status)
        }
    }
}

/// Turns Core Audio callbacks into frames. Its state is only touched on `queue`.
private final class SystemAudioSink: @unchecked Sendable {
    private static let missingAudioNoticeDelay: TimeInterval = 15

    let queue = DispatchQueue(label: "LingoSlate.system-audio", qos: .userInitiated)
    private let includesMicrophone: Bool
    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingContinuation: AsyncStream<AudioFrame>.Continuation
    private var tapState: TapState?
    private var format: AVAudioFormat?
    private var recordingSampleRate: Double?
    private var timeline: CaptureTimeline?
    private var lastBufferAt: TimeInterval = 0
    private var hasHeardSystemAudio = false
    private var hasReportedMissingAudio = false

    init(
        includesMicrophone: Bool,
        continuation: AsyncStream<AudioCaptureEvent>.Continuation,
        recordingContinuation: AsyncStream<AudioFrame>.Continuation
    ) {
        self.includesMicrophone = includesMicrophone
        self.continuation = continuation
        self.recordingContinuation = recordingContinuation
    }

    var diagnosticCounters: (Int, Int, Int) {
        queue.sync { tapState?.diagnosticCounters ?? (0, 0, 0) }
    }

    func secondsSinceLastBuffer(at now: TimeInterval) -> TimeInterval {
        queue.sync { now - lastBufferAt }
    }

    func prepare(sampleRate: Double) throws {
        try queue.sync {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ) else {
                throw MicrophoneCaptureError.invalidFormat
            }
            let isReconnect = tapState != nil
            let newState = try TapState(
                inputFormat: format,
                recordingSampleRate: recordingSampleRate,
                continuation: continuation,
                recordingContinuation: recordingContinuation,
                counters: tapState?.diagnosticCounters ?? (0, 0, 0)
            )
            if isReconnect { newState.recordRouteChange() }
            recordingSampleRate = newState.recordingSampleRate
            tapState = newState
            self.format = format
        }
    }

    /// Call once audio is running, so waiting for permission is not recorded as silence.
    func begin() {
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            timeline = timeline ?? CaptureTimeline(startedAt: now)
            lastBufferAt = now
        }
    }

    /// Runs on `queue`.
    func receive(_ list: UnsafePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let streams = buffers.compactMap { buffer -> SystemAudioMixer.Stream? in
            guard let data = buffer.mData, buffer.mNumberChannels > 0 else { return nil }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            return SystemAudioMixer.Stream(
                samples: Array(
                    UnsafeBufferPointer(
                        start: data.assumingMemoryBound(to: Float.self),
                        count: count
                    )
                ),
                channelCount: Int(buffer.mNumberChannels)
            )
        }
        lastBufferAt = ProcessInfo.processInfo.systemUptime
        if !hasHeardSystemAudio, streams.last?.samples.contains(where: { $0 != 0 }) == true {
            hasHeardSystemAudio = true
            if hasReportedMissingAudio { continuation.yield(.systemAudioMissing(false)) }
        }
        consume(SystemAudioMixer.mix(streams, includesMicrophone: includesMicrophone))
    }

    /// Keeps the recording and the captions on real time when Core Audio pauses.
    func fillSilence() {
        queue.async { [self] in
            guard let format, let timeline else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let missing = timeline.missingSeconds(at: now)
            if missing > 0 {
                consume(Array(repeating: 0, count: Int(missing * format.sampleRate)))
            }
            if !hasHeardSystemAudio, !hasReportedMissingAudio,
               now - timeline.startedAt >= Self.missingAudioNoticeDelay {
                hasReportedMissingAudio = true
                continuation.yield(.systemAudioMissing(true))
            }
        }
    }

    private func consume(_ samples: [Float]) {
        guard !samples.isEmpty, let format, let tapState,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let channel = buffer.floatChannelData?[0] else { return }
        samples.withUnsafeBufferPointer { source in
            channel.update(from: source.baseAddress!, count: source.count)
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        timeline?.append(seconds: Double(samples.count) / format.sampleRate)
        tapState.consume(buffer)
    }
}

/// Compares captured audio with the clock.
struct CaptureTimeline {
    private static let tolerance: TimeInterval = 1

    let startedAt: TimeInterval
    private var capturedSeconds: TimeInterval = 0

    init(startedAt: TimeInterval) {
        self.startedAt = startedAt
    }

    mutating func append(seconds: TimeInterval) {
        capturedSeconds += seconds
    }

    /// Small differences are normal, because audio arrives in batches.
    func missingSeconds(at now: TimeInterval) -> TimeInterval {
        let missing = now - startedAt - capturedSeconds
        return missing > Self.tolerance ? missing : 0
    }
}

enum SystemAudioMixer {
    struct Stream {
        var samples: [Float]
        var channelCount: Int

        func frame(_ index: Int) -> Float {
            let start = index * channelCount
            var sum: Float = 0
            for offset in start..<(start + channelCount) { sum += samples[offset] }
            return sum / Float(channelCount)
        }
    }

    /// The tap is the last stream; the ones before it belong to the main device. A headset
    /// that is also the output device brings its microphone along even when it is unwanted.
    static func mix(_ streams: [Stream], includesMicrophone: Bool) -> [Float] {
        let used = includesMicrophone ? streams : streams.suffix(1)
        guard let frameCount = used.map({ $0.samples.count / $0.channelCount }).min() else {
            return []
        }
        return (0..<frameCount).map { index in
            let sum = used.reduce(Float(0)) { $0 + $1.frame(index) }
            return min(max(sum, -1), 1)
        }
    }
}
