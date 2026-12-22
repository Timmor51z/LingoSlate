#if os(iOS)
import AVFAudio
import AudioToolbox
import Foundation
import LingoSlateCore

public actor IOSMicrophoneCapture: AudioCaptureEngine {
    public nonisolated let events: AsyncStream<AudioCaptureEvent>

    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingURL: URL
    private var engine: AVAudioEngine?
    private var recordingFile: AVAudioFile?
    private var observers: [NSObjectProtocol] = []
    private var isRunning = false
    private var isFinished = false
    private var isRestarting = false
    private var inputSampleRate: Double?

    public init(recordingURL: URL) {
        let pair = AsyncStream<AudioCaptureEvent>.makeStream(
            bufferingPolicy: .bufferingNewest(256)
        )
        events = pair.stream
        continuation = pair.continuation
        self.recordingURL = recordingURL
    }

    public func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission {
                continuation.resume(returning: $0)
            }
        }
    }

    public func start() async throws {
        guard !isRunning else { return }
        // Permission can be granted long after the user cancelled.
        guard !isFinished else { throw CancellationError() }
        do {
            try startEngine()
        } catch {
            try? AVAudioSession.sharedInstance().setActive(false)
            throw error
        }
        isRunning = true
        observeAudioSession()
        continuation.yield(.started(sampleRate: 16_000))
    }

    private func startEngine() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        try session.setPreferredSampleRate(16_000)
        try session.setActive(true)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0,
              inputFormat.channelCount > 0,
              let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
              ),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw IOSMicrophoneError.invalidFormat
        }
        let recordingFile = try self.recordingFile ?? makeRecordingFile(format: inputFormat)
        self.recordingFile = recordingFile

        // A new route can have another format, and one file only accepts its own.
        var recordingConverter: AVAudioConverter?
        if recordingFile.processingFormat != inputFormat {
            recordingConverter = AVAudioConverter(
                from: inputFormat,
                to: recordingFile.processingFormat
            )
            guard recordingConverter != nil else { throw IOSMicrophoneError.invalidFormat }
        }

        let tap = IOSTapState(
            converter: converter,
            outputFormat: outputFormat,
            recordingFile: recordingFile,
            recordingConverter: recordingConverter,
            continuation: continuation
        )
        input.installTap(onBus: 0, bufferSize: 2_048, format: inputFormat) { buffer, _ in
            tap.consume(buffer)
        }
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        inputSampleRate = inputFormat.sampleRate
    }

    private func makeRecordingFile(format: AVAudioFormat) throws -> AVAudioFile {
        try FileManager.default.createDirectory(
            at: recordingURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        return try AVAudioFile(
            forWriting: recordingURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: 64_000,
            ],
            commonFormat: format.commonFormat,
            interleaved: format.isInterleaved
        )
    }

    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let rawValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: rawValue) == .ended else { return }
            Task { await self?.restartIfStopped() }
        })
        // A headset connecting or disconnecting stops the engine without an interruption.
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.restartIfStopped() }
        })
    }

    private func restartIfStopped() async {
        guard isRunning, !isFinished, !isRestarting, engine?.isRunning != true else { return }
        isRestarting = true
        defer { isRestarting = false }
        for delay in [100, 300, 700, 1_500, 3_000] {
            stopEngine()
            try? await Task.sleep(for: .milliseconds(delay))
            guard isRunning, !isFinished else { return }
            guard (try? startEngine()) != nil else { continue }
            // start() can succeed and the engine still stop again while the route settles.
            try? await Task.sleep(for: .milliseconds(300))
            guard isRunning, !isFinished else { return }
            if engine?.isRunning == true { return }
        }
        stopEngine()
        continuation.yield(.failed(message: "录音被系统中断且无法自动恢复，请重新开始课堂"))
    }

    private func stopEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    public func stop() async {
        guard !isFinished else { return }
        isFinished = true
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        stopEngine()
        // Releasing the file writes the index that makes the recording playable.
        recordingFile = nil
        if isRunning {
            isRunning = false
            try? AVAudioSession.sharedInstance().setActive(
                false,
                options: .notifyOthersOnDeactivation
            )
            continuation.yield(.stopped)
        }
        continuation.finish()
    }

    public func captureDiagnostics() async -> AudioCaptureDiagnostics? {
        AudioCaptureDiagnostics(
            inputDeviceName: AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName,
            inputDeviceUID: AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid,
            inputSampleRate: inputSampleRate
        )
    }
}

private enum IOSMicrophoneError: LocalizedError {
    case invalidFormat

    var errorDescription: String? {
        "无法读取当前麦克风音频格式"
    }
}

private final class IOSTapState: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let recordingFile: AVAudioFile
    private let recordingConverter: AVAudioConverter?
    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private var lastLevelEmissionTime: TimeInterval = 0

    init(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        recordingFile: AVAudioFile,
        recordingConverter: AVAudioConverter?,
        continuation: AsyncStream<AudioCaptureEvent>.Continuation
    ) {
        self.converter = converter
        self.outputFormat = outputFormat
        self.recordingFile = recordingFile
        self.recordingConverter = recordingConverter
        self.continuation = continuation
    }

    func consume(_ inputBuffer: AVAudioPCMBuffer) {
        do {
            if let recordingConverter {
                if let converted = try convert(inputBuffer, with: recordingConverter) {
                    try recordingFile.write(from: converted)
                }
            } else {
                try recordingFile.write(from: inputBuffer)
            }
        } catch {
            continuation.yield(.failed(message: "课堂录音保存失败：\(error.localizedDescription)"))
            return
        }

        let outputBuffer: AVAudioPCMBuffer
        do {
            guard let converted = try convert(inputBuffer, with: converter) else { return }
            outputBuffer = converted
        } catch {
            continuation.yield(.failed(message: error.localizedDescription))
            return
        }
        guard let channel = outputBuffer.floatChannelData?[0] else { return }

        let frame = AudioFrame(
            samples: Array(UnsafeBufferPointer(
                start: channel,
                count: Int(outputBuffer.frameLength)
            )),
            sampleRate: outputFormat.sampleRate,
            capturedAt: ProcessInfo.processInfo.systemUptime
        )
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLevelEmissionTime >= 0.1 {
            lastLevelEmissionTime = now
            continuation.yield(.inputLevel(frame.normalizedLevel))
        }
        continuation.yield(.frame(frame))
    }

    private func convert(
        _ inputBuffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter
    ) throws -> AVAudioPCMBuffer? {
        let format = converter.outputFormat
        let ratio = format.sampleRate / inputBuffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 1
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: capacity
        ) else { return nil }

        let provider = IOSConverterInputProvider(buffer: inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            provider.next(status)
        }
        if let conversionError { throw conversionError }
        guard status != .error, outputBuffer.frameLength > 0 else { return nil }
        return outputBuffer
    }
}

private final class IOSConverterInputProvider: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = .noDataNow
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}
#endif
