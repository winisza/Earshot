import Accelerate
import AVFoundation
import Foundation

enum RecorderError: LocalizedError {
    case appNotRunning(String)
    case appHasNoAudio(String)
    case deviceMissing(String)
    case unsupportedFormat
    case noSource

    var errorDescription: String? {
        switch self {
        case .appNotRunning(let name):
            return "\(name) isn't running. Open it, then press Record."
        case .appHasNoAudio(let name):
            return "\(name) hasn't played any sound yet. Start playback in it, then press Record."
        case .deviceMissing(let name):
            return "\(name) isn't connected."
        case .unsupportedFormat:
            return "This source uses an audio format Earshot can't record."
        case .noSource:
            return "Pick a source to record from."
        }
    }
}

enum RecordingFormat: String, CaseIterable, Identifiable {
    case aac, alac, wav

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aac: return "AAC 256 kbps (.m4a)"
        case .alac: return "Apple Lossless (.m4a)"
        case .wav: return "WAV 24-bit (.wav)"
        }
    }

    var shortTitle: String {
        switch self {
        case .aac: return "AAC"
        case .alac: return "Apple Lossless"
        case .wav: return "WAV"
        }
    }

    var fileExtension: String { self == .wav ? "wav" : "m4a" }

    func settings(sampleRate: Double, channels: Int) -> [String: Any] {
        switch self {
        case .aac:
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: Self.aacBitRate(sampleRate: sampleRate, channels: channels),
                AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue,
            ]
        case .alac:
            return [
                AVFormatIDKey: kAudioFormatAppleLossless,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitDepthHintKey: 24,
            ]
        case .wav:
            return [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        }
    }

    /// 256 kbps stereo / 128 kbps mono, or the most the encoder allows. Low sample rates, like
    /// Bluetooth microphones use, have lower limits, and asking for more makes writing fail.
    private static func aacBitRate(sampleRate: Double, channels: Int) -> Int {
        let wanted = channels == 1 ? 128_000 : 256_000
        let aac: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                                  AVNumberOfChannelsKey: channels]
        guard let input = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)),
              let output = AVAudioFormat(settings: aac),
              let allowed = AVAudioConverter(from: input, to: output)?.applicableEncodeBitRates?.map(\.intValue)
        else { return wanted }
        return allowed.filter { $0 > 0 && $0 <= wanted }.max() ?? wanted
    }
}

/// Writes buffers to disk off the audio thread and keeps peak levels for the meter.
final class RecordingWriter {
    let url: URL

    private var file: AVAudioFile?
    /// Set while the incoming audio's format differs from the file's.
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat
    private let queue = DispatchQueue(label: "earshot.writer", qos: .userInitiated)
    private let lock = NSLock()
    private var secondsWritten: TimeInterval = 0
    private var peaks: [Float]
    private var failure: Error?

    init(url: URL, format: RecordingFormat, input: AVAudioFormat) throws {
        self.url = url
        var fileRate = input.sampleRate
        if format == .aac && fileRate > 48_000 { fileRate = 48_000 } // AAC tops out at 48 kHz
        let file = try AVAudioFile(forWriting: url,
                                   settings: format.settings(sampleRate: fileRate, channels: Int(input.channelCount)),
                                   commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        inputFormat = input
        converter = Self.converter(from: input, to: file.processingFormat)
        self.file = file
        peaks = Array(repeating: 0, count: Int(input.channelCount))
    }

    var seconds: TimeInterval {
        locked { secondsWritten }
    }

    var error: Error? { locked { failure } }

    /// Highest level per channel since the last call.
    func takePeaks() -> [Float] {
        locked {
            let current = peaks
            peaks = Array(repeating: 0, count: current.count)
            return current
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        queue.async { [self] in
            measure(buffer)
            guard let file else { return }
            if buffer.format != inputFormat { // the device switched to another sample rate
                inputFormat = buffer.format
                converter = Self.converter(from: inputFormat, to: file.processingFormat)
            }
            do {
                if let converter {
                    try file.write(from: convert(buffer, using: converter, to: file.processingFormat))
                } else {
                    try file.write(from: buffer)
                }
            } catch {
                locked { if failure == nil { failure = error } }
            }
        }
    }

    /// Flushes everything queued so far, closes the file, then calls back on the main thread.
    func finish(_ completion: @escaping () -> Void) {
        queue.async { [self] in
            if #available(macOS 15.0, *) { file?.close() }
            file = nil
            converter = nil
            DispatchQueue.main.async(execute: completion)
        }
    }

    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = vDSP_Length(buffer.frameLength)
        var newPeaks = [Float](repeating: 0, count: Int(buffer.format.channelCount))
        for channel in newPeaks.indices {
            vDSP_maxmgv(data[channel], 1, &newPeaks[channel], frames)
        }
        locked {
            secondsWritten += Double(buffer.frameLength) / buffer.format.sampleRate
            for channel in newPeaks.indices where channel < peaks.count {
                peaks[channel] = max(peaks[channel], newPeaks[channel])
            }
        }
    }

    private static func converter(from input: AVAudioFormat, to output: AVAudioFormat) -> AVAudioConverter? {
        guard input.sampleRate != output.sampleRate || input.channelCount != output.channelCount else { return nil }
        return AVAudioConverter(from: input, to: output)
    }

    private func convert(_ buffer: AVAudioPCMBuffer, using converter: AVAudioConverter,
                         to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw RecorderError.unsupportedFormat
        }
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error, let conversionError { throw conversionError }
        return output
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
