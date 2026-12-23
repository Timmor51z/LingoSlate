@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import LingoSlateCore
import Foundation

public struct MicrophoneInputDevice: Identifiable, Hashable, Sendable {
    public var id: String { uid }
    public var uid: String
    public var name: String

    public init(uid: String, name: String) {
        self.uid = uid
        self.name = name
    }
}

public enum MicrophoneDeviceCatalog {
    public static func availableInputDevices() -> [MicrophoneInputDevice] {
        CoreAudioInputDevices.devices().map { device in
            MicrophoneInputDevice(uid: device.uid, name: device.name)
        }
    }

    public static func defaultInputDeviceUID() -> String? {
        CoreAudioInputDevices.defaultDevice()?.uid
    }
}

public enum MicrophoneCaptureError: LocalizedError, Sendable {
    case permissionDenied
    case unavailable
    case invalidFormat
    case conversionFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "没有麦克风权限，请在系统设置的隐私与安全性中允许访问"
        case .unavailable:
            return "没有找到可用的麦克风"
        case .invalidFormat:
            return "麦克风返回了不支持的音频格式"
        case let .conversionFailed(message):
            return "音频转换失败：\(message)"
        case .cancelled:
            return "麦克风启动已取消"
        }
    }
}

public actor MicrophoneAudioCapture: RecordingAudioCaptureEngine {
    private static let outputSampleRate = 16_000.0
    private static let stallTimeout: TimeInterval = 3

    public nonisolated let events: AsyncStream<AudioCaptureEvent>
    public nonisolated let recordingFrames: AsyncStream<AudioFrame>

    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingContinuation: AsyncStream<AudioFrame>.Continuation
    private var audioEngine: AVAudioEngine?
    private var tapState: TapState?
    private var configurationObserver: NSObjectProtocol?
    private var monitorTask: Task<Void, Never>?
    private var isRunning = false
    private var isFinished = false
    private var isRestarting = false
    private var inputDeviceID: AudioDeviceID?
    /// Set by the first device, because one recording has a single sample rate.
    private var recordingSampleRate: Double?
    private let inputDeviceIsAvailable: @Sendable () -> Bool
    private let preferredDeviceUID: String?
    private var inputDeviceName: String?
    private var inputDeviceUID: String?
    private var inputSampleRate: Double?
    private var lastDiagnostics: AudioCaptureDiagnostics?

    public init(deviceUID: String? = nil) {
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
        inputDeviceIsAvailable = {
            AVCaptureDevice.default(for: .audio) != nil
        }
        preferredDeviceUID = deviceUID
    }

    init(inputDeviceIsAvailable: @escaping @Sendable () -> Bool) {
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
        self.inputDeviceIsAvailable = inputDeviceIsAvailable
        preferredDeviceUID = nil
    }

    public func requestPermission() async -> Bool {
        await MicrophonePermission.request()
    }

    public func start() async throws {
        guard !isRunning else { return }
        guard !isFinished else { throw MicrophoneCaptureError.cancelled }
        guard inputDeviceIsAvailable() else {
            throw MicrophoneCaptureError.unavailable
        }
        guard await requestPermission() else {
            throw MicrophoneCaptureError.permissionDenied
        }

        // Permission can be granted long after the user cancelled.
        guard !isFinished else { throw MicrophoneCaptureError.cancelled }
        guard !isRunning else { return }

        try startEngine(deviceUID: preferredDeviceUID)
        lastDiagnostics = nil
        isRunning = true
        continuation.yield(.started(sampleRate: Self.outputSampleRate))
        // After sleep or a driver fault the engine can look alive without delivering audio.
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await self?.restartIfStalled()
            }
        }
    }

    private func startEngine(deviceUID: String?) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let selectedDevice = deviceUID.flatMap(CoreAudioInputDevices.device(forUID:))
            ?? CoreAudioInputDevices.defaultDevice()
        if deviceUID != nil, selectedDevice?.uid != deviceUID {
            throw MicrophoneCaptureError.unavailable
        }
        if let selectedDevice {
            try CoreAudioInputDevices.select(selectedDevice.id, for: inputNode)
        }
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw MicrophoneCaptureError.unavailable
        }
        let tapState = try TapState(
            inputFormat: inputFormat,
            recordingSampleRate: recordingSampleRate,
            continuation: continuation,
            recordingContinuation: recordingContinuation,
            counters: self.tapState?.diagnosticCounters ?? (0, 0, 0)
        )
        recordingSampleRate = tapState.recordingSampleRate
        inputNode.installTap(
            onBus: 0,
            bufferSize: 2_048,
            format: inputFormat
        ) { buffer, _ in
            tapState.consume(buffer)
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw error
        }

        audioEngine = engine
        self.tapState = tapState
        let fallbackDevice = AVCaptureDevice.default(for: .audio)
        inputDeviceID = selectedDevice?.id
        inputDeviceName = selectedDevice?.name ?? fallbackDevice?.localizedName
        inputDeviceUID = selectedDevice?.uid ?? fallbackDevice?.uniqueID
        inputSampleRate = inputFormat.sampleRate
        // The engine must not be torn down inside its own notification, so hop to the actor.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.handleConfigurationChange() }
        }
    }

    private func stopEngine() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
    }

    /// AVAudioEngine stops itself when the hardware sample rate or channel count changes,
    /// for example when a Bluetooth headset switches profile. Restart it, or say so.
    private func handleConfigurationChange() async {
        guard isRunning, !isFinished, !isRestarting, let audioEngine else { return }
        let hasChangedDevice = MicrophoneRouteChangePolicy.hasChangedDevice(
            expectedDeviceID: inputDeviceID,
            currentDeviceID: CoreAudioInputDevices.currentDeviceID(for: audioEngine.inputNode)
        )
        // Starting an engine also posts this notification while it keeps running.
        guard hasChangedDevice || !audioEngine.isRunning else { return }
        await restart()
    }

    private func restartIfStalled() async {
        guard isRunning, !isFinished, !isRestarting, let tapState else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard tapState.secondsSinceLastBuffer(at: now) > Self.stallTimeout else { return }
        await restart()
    }

    /// Keeps the same microphone while it exists. When it is gone, for example because a
    /// headset ran out of battery, another one is better than losing the rest of the class.
    private func restart() async {
        isRestarting = true
        defer { isRestarting = false }
        tapState?.recordRouteChange()
        let previousDeviceUID = inputDeviceUID
        for delay in MicrophoneRouteChangePolicy.restartDelaysMilliseconds {
            stopEngine()
            try? await Task.sleep(for: .milliseconds(delay))
            guard isRunning, !isFinished else { return }
            let deviceUID = previousDeviceUID.flatMap {
                CoreAudioInputDevices.device(forUID: $0)?.uid
            }
            guard (try? startEngine(deviceUID: deviceUID)) != nil else { continue }
            // start() can succeed and the engine still stop again while the route settles.
            try? await Task.sleep(for: .milliseconds(300))
            guard isRunning, !isFinished else { return }
            if audioEngine?.isRunning == true {
                if inputDeviceUID != previousDeviceUID {
                    continuation.yield(.inputDeviceChanged(name: inputDeviceName ?? "默认麦克风"))
                }
                return
            }
        }
        stopEngine()
        continuation.yield(.failed(message: "麦克风音频中断且无法自动恢复，请重新开始课堂"))
    }

    public func stop() async {
        guard !isFinished else { return }
        monitorTask?.cancel()
        monitorTask = nil
        stopEngine()
        lastDiagnostics = makeDiagnostics()
        tapState = nil
        isRunning = false
        isFinished = true
        continuation.yield(.stopped)
        continuation.finish()
        recordingContinuation.finish()
    }

    public func captureDiagnostics() async -> AudioCaptureDiagnostics? {
        lastDiagnostics ?? makeDiagnostics()
    }

    private func makeDiagnostics() -> AudioCaptureDiagnostics {
        let counters = tapState?.diagnosticCounters ?? (0, 0, 0)
        return AudioCaptureDiagnostics(
            inputDeviceName: inputDeviceName,
            inputDeviceUID: inputDeviceUID,
            inputSampleRate: inputSampleRate,
            recognitionDroppedFrameCount: counters.0,
            recordingDroppedFrameCount: counters.1,
            routeChangeCount: counters.2
        )
    }
}

enum MicrophonePermission {
    static func request() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}

enum CoreAudioInputDevices {
    struct Device {
        var id: AudioDeviceID
        var uid: String
        var name: String
    }

    static func devices() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size
        ) == noErr else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = Array(repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &ids
        ) == noErr else { return [] }

        return ids.compactMap { id in
            guard hasInputStreams(id),
                  let uid = stringProperty(kAudioDevicePropertyDeviceUID, deviceID: id),
                  let name = stringProperty(kAudioObjectPropertyName, deviceID: id) else {
                return nil
            }
            return Device(id: id, uid: uid, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultDevice() -> Device? {
        guard let id = defaultDeviceID(kAudioHardwarePropertyDefaultInputDevice) else {
            return nil
        }
        return devices().first { $0.id == id }
    }

    static func defaultOutputDevice() -> Device? {
        guard let id = defaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice),
              let uid = stringProperty(kAudioDevicePropertyDeviceUID, deviceID: id) else {
            return nil
        }
        return Device(
            id: id,
            uid: uid,
            name: stringProperty(kAudioObjectPropertyName, deviceID: id) ?? uid
        )
    }

    static func sampleRate(of deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sampleRate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &sampleRate
        ) == noErr, sampleRate > 0 else { return nil }
        return sampleRate
    }

    private static func defaultDeviceID(
        _ selector: AudioObjectPropertySelector
    ) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &id
        ) == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    static func device(forUID uid: String) -> Device? {
        devices().first { $0.uid == uid }
    }

    static func select(_ deviceID: AudioDeviceID, for inputNode: AVAudioInputNode) throws {
        guard let audioUnit = inputNode.audioUnit else {
            throw MicrophoneCaptureError.unavailable
        }
        var deviceID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw MicrophoneCaptureError.unavailable
        }
    }

    static func currentDeviceID(for inputNode: AVAudioInputNode) -> AudioDeviceID? {
        guard let audioUnit = inputNode.audioUnit else { return nil }
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &deviceID,
            &size
        )
        guard status == noErr, deviceID != 0 else { return nil }
        return deviceID
    }

    private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(
            deviceID,
            &address,
            0,
            nil,
            &size
        ) == noErr && size >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func stringProperty(
        _ selector: AudioObjectPropertySelector,
        deviceID: AudioDeviceID
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(
            deviceID,
            &address,
            0,
            nil,
            &size,
            &value
        ) == noErr else { return nil }
        return value?.takeUnretainedValue() as String?
    }
}

enum MicrophoneRouteChangePolicy {
    static let restartDelaysMilliseconds = [100, 300, 700, 1_500, 3_000]

    static func hasChangedDevice(
        expectedDeviceID: AudioDeviceID?,
        currentDeviceID: AudioDeviceID?
    ) -> Bool {
        guard let expectedDeviceID, let currentDeviceID else { return false }
        return expectedDeviceID != currentDeviceID
    }
}

/// Converts captured buffers for recognition and for the recording.
final class TapState: @unchecked Sendable {
    private static let recognitionSampleRate = 16_000.0
    private static let maximumRecordingSampleRate = 48_000.0

    private let converter: AVAudioConverter
    private let recordingConverter: AVAudioConverter
    private let continuation: AsyncStream<AudioCaptureEvent>.Continuation
    private let recordingContinuation: AsyncStream<AudioFrame>.Continuation
    private let diagnosticsLock = NSLock()
    private var recognitionDroppedFrameCount = 0
    private var recordingDroppedFrameCount = 0
    private var routeChangeCount = 0
    private var lastLevelEmissionTime: TimeInterval = 0
    private var lastBufferTime = ProcessInfo.processInfo.systemUptime

    init(
        inputFormat: AVAudioFormat,
        recordingSampleRate: Double?,
        continuation: AsyncStream<AudioCaptureEvent>.Continuation,
        recordingContinuation: AsyncStream<AudioFrame>.Continuation,
        counters: (Int, Int, Int)
    ) throws {
        func makeConverter(sampleRate: Double) throws -> AVAudioConverter {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: inputFormat, to: format) else {
                throw MicrophoneCaptureError.invalidFormat
            }
            return converter
        }
        converter = try makeConverter(sampleRate: Self.recognitionSampleRate)
        recordingConverter = try makeConverter(
            sampleRate: recordingSampleRate
                ?? min(inputFormat.sampleRate, Self.maximumRecordingSampleRate)
        )
        self.continuation = continuation
        self.recordingContinuation = recordingContinuation
        recognitionDroppedFrameCount = counters.0
        recordingDroppedFrameCount = counters.1
        routeChangeCount = counters.2
    }

    var recordingSampleRate: Double { recordingConverter.outputFormat.sampleRate }

    var diagnosticCounters: (Int, Int, Int) {
        diagnosticsLock.withLock {
            (recognitionDroppedFrameCount, recordingDroppedFrameCount, routeChangeCount)
        }
    }

    func secondsSinceLastBuffer(at now: TimeInterval) -> TimeInterval {
        diagnosticsLock.withLock { now - lastBufferTime }
    }

    func recordRouteChange() {
        diagnosticsLock.withLock {
            routeChangeCount += 1
        }
    }

    func consume(_ inputBuffer: AVAudioPCMBuffer) {
        diagnosticsLock.withLock { lastBufferTime = ProcessInfo.processInfo.systemUptime }
        let recordingFrame: AudioFrame?
        let frame: AudioFrame?
        do {
            // The recording keeps the microphone's quality; recognition needs 16 kHz.
            recordingFrame = try convert(inputBuffer, with: recordingConverter)
            frame = try convert(inputBuffer, with: converter)
        } catch {
            continuation.yield(.failed(message: error.localizedDescription))
            return
        }

        if let recordingFrame, case .dropped = recordingContinuation.yield(recordingFrame) {
            diagnosticsLock.withLock {
                recordingDroppedFrameCount += 1
            }
        }
        guard let frame else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastLevelEmissionTime >= 0.1 {
            lastLevelEmissionTime = now
            continuation.yield(.inputLevel(frame.normalizedLevel))
        }
        if case .dropped = continuation.yield(.frame(frame)) {
            diagnosticsLock.withLock {
                recognitionDroppedFrameCount += 1
            }
        }
    }

    private func convert(
        _ inputBuffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter
    ) throws -> AudioFrame? {
        let format = converter.outputFormat
        let ratio = format.sampleRate / inputBuffer.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 1
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: capacity
        ) else {
            throw MicrophoneCaptureError.invalidFormat
        }

        let inputProvider = ConverterInputProvider(buffer: inputBuffer)
        var conversionError: NSError?
        let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
            inputProvider.next(inputStatus)
        }
        if status == .error {
            throw MicrophoneCaptureError.conversionFailed(
                conversionError?.localizedDescription ?? "未知错误"
            )
        }
        guard outputBuffer.frameLength > 0,
              let channel = outputBuffer.floatChannelData?[0] else { return nil }
        return AudioFrame(
            samples: Array(
                UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength))
            ),
            sampleRate: format.sampleRate,
            capturedAt: ProcessInfo.processInfo.systemUptime
        )
    }
}

private final class ConverterInputProvider: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func next(
        _ status: UnsafeMutablePointer<AVAudioConverterInputStatus>
    ) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = .noDataNow
            return nil
        }
        self.buffer = nil
        status.pointee = .haveData
        return buffer
    }
}
