import LingoSlateCore
@preconcurrency import AVFoundation
import Foundation

public enum SessionAudioBufferError: LocalizedError {
    case noAudio
    case notPrepared
    case inconsistentSampleRate
    case cannotCreateBuffer

    public var errorDescription: String? {
        switch self {
        case .noAudio:
            return "没有可保存的录音"
        case .notPrepared:
            return "录音文件尚未准备好"
        case .inconsistentSampleRate:
            return "录音采样率不一致"
        case .cannotCreateBuffer:
            return "无法创建音频编码缓冲区"
        }
    }
}

/// Records to an uncompressed scratch file and encodes the final M4A when recording ends.
///
/// An M4A is unreadable until its index is written on close, so recording straight into one
/// loses everything if the app quits or crashes. Raw samples stay readable at every point.
public actor SessionAudioBuffer {
    private static let writeChunkSize = 8_192
    private static let replaySampleRate = 16_000.0
    private static let replayChunkSize = 16_000
    private static let rawFileExtension = "pcm"
    private static let encodingFilePrefix = "encoding-"
    private static let bytesPerSample = MemoryLayout<Int16>.size

    private var rawFile: FileHandle?
    /// True once encoding failed, so the raw samples are kept for recovery on next launch.
    private var keepsTemporaryFile = false
    private var temporaryURL: URL?
    private var destinationURL: URL?
    private var savedURL: URL?
    private var sampleRate: Double?
    private var sampleCount: Int64 = 0
    private var pendingSamples: [Float] = []

    public init() {}

    public nonisolated static func recoverStaleRecordings(
        in directoryURL: URL,
        fileManager: FileManager = .default
    ) -> [URL] {
        guard let files = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return [] }

        // Leftovers of an encode that was cut short; the raw samples are still there.
        for url in files where url.lastPathComponent.hasPrefix(encodingFilePrefix) {
            let modifiedAt = (try? fileManager.attributesOfItem(atPath: url.path))?[
                .modificationDate
            ] as? Date
            if let modifiedAt, Date().timeIntervalSince(modifiedAt) > 60 * 60 {
                try? fileManager.removeItem(at: url)
            }
        }

        var recovered: [URL] = []
        for temporaryURL in files
        where temporaryURL.pathExtension == "m4a"
            || temporaryURL.pathExtension == rawFileExtension {
            let name = temporaryURL.deletingPathExtension().lastPathComponent
            guard name.first == ".", name.count > 37 else { continue }
            let start = name.index(after: name.startIndex)
            let end = name.index(start, offsetBy: 36)
            let sessionID = String(name[start..<end])
            guard UUID(uuidString: sessionID) != nil else { continue }

            let destinationURL = directoryURL.appendingPathComponent("\(sessionID).m4a")
            if temporaryURL.pathExtension == rawFileExtension {
                if recoverRawRecording(
                    at: temporaryURL,
                    to: destinationURL,
                    fileManager: fileManager
                ) {
                    recovered.append(destinationURL)
                }
                continue
            }
            guard !fileManager.fileExists(atPath: destinationURL.path),
                  let file = try? AVAudioFile(forReading: temporaryURL),
                  file.length > 0,
                  (try? fileManager.moveItem(at: temporaryURL, to: destinationURL)) != nil else {
                continue
            }
            recovered.append(destinationURL)
        }
        return recovered
    }

    private nonisolated static func recoverRawRecording(
        at rawURL: URL,
        to destinationURL: URL,
        fileManager: FileManager
    ) -> Bool {
        // A lock that is still held means another window or process is recording into it.
        guard let handle = try? FileHandle(forUpdating: rawURL) else { return false }
        defer { try? handle.close() }
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { return false }

        if let existing = try? AVAudioFile(forReading: destinationURL), existing.length > 0 {
            try? fileManager.removeItem(at: rawURL)
            return false
        }
        guard let sampleRate = rawSampleRate(of: rawURL) else { return false }
        do {
            guard try encodeRawRecording(
                at: rawURL,
                sampleRate: sampleRate,
                to: destinationURL
            ) else {
                try? fileManager.removeItem(at: rawURL)
                return false
            }
            try? fileManager.removeItem(at: rawURL)
            return true
        } catch {
            return false
        }
    }

    /// The sample rate is part of the name because raw samples carry no header.
    private nonisolated static func rawFileURL(
        for destinationURL: URL,
        sampleRate: Double
    ) -> URL {
        let sessionName = destinationURL.deletingPathExtension().lastPathComponent
        return destinationURL.deletingLastPathComponent().appendingPathComponent(
            ".\(sessionName)-\(UUID().uuidString)-\(Int(sampleRate)).\(rawFileExtension)"
        )
    }

    private nonisolated static func rawSampleRate(of url: URL) -> Double? {
        url.deletingPathExtension().lastPathComponent
            .split(separator: "-").last
            .flatMap { Double($0) }
            .flatMap { $0 >= 8_000 && $0 <= 192_000 ? $0 : nil }
    }

    /// Returns false when the raw file holds no samples.
    private nonisolated static func encodeRawRecording(
        at rawURL: URL,
        sampleRate: Double,
        to destinationURL: URL
    ) throws -> Bool {
        let fileManager = FileManager.default
        let encodedURL = destinationURL.deletingLastPathComponent().appendingPathComponent(
            "\(encodingFilePrefix)\(UUID().uuidString).m4a"
        )
        defer { try? fileManager.removeItem(at: encodedURL) }
        guard try writeM4A(from: rawURL, sampleRate: sampleRate, to: encodedURL) else {
            return false
        }
        if fileManager.fileExists(atPath: destinationURL.path) {
            _ = try fileManager.replaceItemAt(destinationURL, withItemAt: encodedURL)
        } else {
            try fileManager.moveItem(at: encodedURL, to: destinationURL)
        }
        return true
    }

    /// Kept separate so the audio file is released, and its index written, on return.
    private nonisolated static func writeM4A(
        from rawURL: URL,
        sampleRate: Double,
        to encodedURL: URL
    ) throws -> Bool {
        let input = try FileHandle(forReadingFrom: rawURL)
        defer { try? input.close() }
        let output = try AVAudioFile(
            forWriting: encodedURL,
            settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: sampleRate > 24_000 ? 64_000 : 48_000,
            ],
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )

        var hasSamples = false
        while true {
            let sampleCount: Int = try autoreleasepool {
                let data = try input.read(upToCount: writeChunkSize * bytesPerSample) ?? Data()
                // A crash can leave half a sample at the end of the file.
                let sampleCount = data.count / bytesPerSample
                guard sampleCount > 0 else { return 0 }
                guard let buffer = AVAudioPCMBuffer(
                    pcmFormat: output.processingFormat,
                    frameCapacity: AVAudioFrameCount(sampleCount)
                ), let channel = buffer.floatChannelData?[0] else {
                    throw SessionAudioBufferError.cannotCreateBuffer
                }
                data.withUnsafeBytes { bytes in
                    for index in 0..<sampleCount {
                        let value = Int16(littleEndian: bytes.loadUnaligned(
                            fromByteOffset: index * bytesPerSample,
                            as: Int16.self
                        ))
                        channel[index] = Float(value) / Float(Int16.max)
                    }
                }
                buffer.frameLength = AVAudioFrameCount(sampleCount)
                try output.write(from: buffer)
                return sampleCount
            }
            guard sampleCount > 0 else { break }
            hasSamples = true
        }
        return hasSamples
    }

    public var isEmpty: Bool {
        sampleCount == 0
    }

    public var duration: TimeInterval {
        guard let sampleRate, sampleRate > 0 else { return 0 }
        return Double(sampleCount) / sampleRate
    }

    public func prepareRecording(to url: URL) throws {
        clearState(removingTemporaryFile: true)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        destinationURL = url
        pendingSamples.reserveCapacity(Self.writeChunkSize * 2)
    }

    public func append(_ frame: AudioFrame) throws {
        guard let destinationURL, savedURL == nil else {
            throw SessionAudioBufferError.notPrepared
        }
        guard !frame.samples.isEmpty else { return }
        guard frame.sampleRate > 0 else {
            throw SessionAudioBufferError.inconsistentSampleRate
        }

        if let sampleRate {
            guard abs(frame.sampleRate - sampleRate) < 0.5 else {
                throw SessionAudioBufferError.inconsistentSampleRate
            }
        } else {
            try openRawFile(for: destinationURL, sampleRate: frame.sampleRate)
            sampleRate = frame.sampleRate
        }

        pendingSamples.append(contentsOf: frame.samples)
        sampleCount += Int64(frame.samples.count)
        if pendingSamples.count >= Self.writeChunkSize {
            try flushPendingSamples()
        }
    }

    @discardableResult
    public func finishWriting() throws -> URL? {
        if let savedURL { return savedURL }
        guard let destinationURL else {
            throw SessionAudioBufferError.notPrepared
        }
        guard sampleCount > 0, let temporaryURL, let sampleRate else { return nil }

        // Until the M4A is in place, the raw samples are the only copy.
        keepsTemporaryFile = true
        // A failed flush loses at most the last half second; still encode the rest.
        try? flushPendingSamples()
        guard try Self.encodeRawRecording(
            at: temporaryURL,
            sampleRate: sampleRate,
            to: destinationURL
        ) else {
            throw SessionAudioBufferError.noAudio
        }
        keepsTemporaryFile = false
        try? rawFile?.close()
        rawFile = nil
        try? FileManager.default.removeItem(at: temporaryURL)
        self.temporaryURL = nil
        savedURL = destinationURL
        return destinationURL
    }

    public func replay(into engine: any SpeechRecognitionEngine) async throws {
        guard let url = try finishWriting() else {
            throw SessionAudioBufferError.noAudio
        }
        let file = try AVAudioFile(forReading: url)
        // Recordings keep the microphone's sample rate, but recognition needs 16 kHz. One
        // converter for the whole file avoids gaps between chunks.
        guard file.processingFormat.channelCount == 1,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: Self.replaySampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
            throw SessionAudioBufferError.cannotCreateBuffer
        }
        let source = ReplaySource(file: file, chunkSize: AVAudioFrameCount(Self.replayChunkSize))

        var emittedSampleCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(Self.replayChunkSize)
            ) else {
                throw SessionAudioBufferError.cannotCreateBuffer
            }
            var conversionError: NSError?
            let status = converter.convert(to: buffer, error: &conversionError) { _, inputStatus in
                source.next(inputStatus)
            }
            if let error = source.error ?? conversionError { throw error }
            let frameLength = Int(buffer.frameLength)
            if frameLength > 0, let channel = buffer.floatChannelData?[0] {
                try await engine.accept(
                    AudioFrame(
                        samples: Array(UnsafeBufferPointer(start: channel, count: frameLength)),
                        sampleRate: format.sampleRate,
                        capturedAt: Double(emittedSampleCount) / format.sampleRate
                    )
                )
                emittedSampleCount += Int64(frameLength)
            }
            guard status == .haveData, frameLength > 0 else { break }
        }
    }

    public func reset() {
        clearState(removingTemporaryFile: true)
    }

    private func openRawFile(for destinationURL: URL, sampleRate: Double) throws {
        let url = Self.rawFileURL(for: destinationURL, sampleRate: sampleRate)
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        // Marks the file as in use so that recovery leaves it alone.
        _ = flock(handle.fileDescriptor, LOCK_EX | LOCK_NB)
        rawFile = handle
        temporaryURL = url
    }

    private func flushPendingSamples() throws {
        guard !pendingSamples.isEmpty else { return }
        guard let rawFile else {
            throw SessionAudioBufferError.notPrepared
        }
        let values = pendingSamples.map { sample -> Int16 in
            Int16((min(max(sample, -1), 1) * Float(Int16.max)).rounded()).littleEndian
        }
        try rawFile.write(contentsOf: values.withUnsafeBytes { Data($0) })
        pendingSamples.removeAll(keepingCapacity: true)
    }

    private func clearState(removingTemporaryFile: Bool) {
        try? rawFile?.close()
        rawFile = nil
        if removingTemporaryFile, !keepsTemporaryFile, let temporaryURL {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
        keepsTemporaryFile = false
        temporaryURL = nil
        destinationURL = nil
        savedURL = nil
        sampleRate = nil
        sampleCount = 0
        pendingSamples.removeAll(keepingCapacity: false)
    }
}

/// Feeds a file to an audio converter piece by piece.
private final class ReplaySource: @unchecked Sendable {
    private let file: AVAudioFile
    private let chunkSize: AVAudioFrameCount
    private(set) var error: Error?

    init(file: AVAudioFile, chunkSize: AVAudioFrameCount) {
        self.file = file
        self.chunkSize = chunkSize
    }

    func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        let remaining = file.length - file.framePosition
        guard error == nil, remaining > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat,
                  frameCapacity: chunkSize
              ) else {
            status.pointee = .endOfStream
            return nil
        }
        do {
            let count = min(AVAudioFramePosition(chunkSize), remaining)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        } catch {
            self.error = error
        }
        guard error == nil, buffer.frameLength > 0 else {
            status.pointee = .endOfStream
            return nil
        }
        status.pointee = .haveData
        return buffer
    }
}
