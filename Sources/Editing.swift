import Accelerate
import AVFoundation
import Foundation

enum EditError: LocalizedError {
    case cantRead(String)
    case cantTrash(String)

    var errorDescription: String? {
        switch self {
        case .cantRead(let name): return "Couldn't read “\(name)”."
        case .cantTrash(let name): return "Couldn't move “\(name)” to the Trash, so it wasn't replaced. Save a copy instead."
        }
    }
}

// MARK: - The edit

/// What's kept of a recording, in order. Editing only changes this list; the file itself
/// isn't touched until the edit is saved. All positions are in frames (samples per channel).
struct AudioEdit: Equatable {
    struct Segment: Equatable {
        var start: Int64
        var end: Int64
        var length: Int64 { end - start }
    }

    private(set) var segments: [Segment]
    var fadeIn: Int64 = 0
    var fadeOut: Int64 = 0

    init(length: Int64) {
        segments = [Segment(start: 0, end: length)]
    }

    var length: Int64 { segments.reduce(0) { $0 + $1.length } }

    /// Positions in the edited recording where something was cut out.
    var joins: [Int64] {
        var offset: Int64 = 0
        return segments.dropLast().map { offset += $0.length; return offset }
    }

    mutating func remove(_ range: Range<Int64>) {
        var result: [Segment] = []
        var offset: Int64 = 0
        for segment in segments {
            let from = max(0, range.lowerBound - offset)
            let to = min(segment.length, range.upperBound - offset)
            offset += segment.length
            guard from < to else {
                result.append(segment)
                continue
            }
            if from > 0 { result.append(Segment(start: segment.start, end: segment.start + from)) }
            if to < segment.length { result.append(Segment(start: segment.start + to, end: segment.end)) }
        }
        segments = result
    }

    mutating func keep(_ range: Range<Int64>) {
        let total = length
        if range.upperBound < total { remove(range.upperBound..<total) }
        if range.lowerBound > 0 { remove(0..<range.lowerBound) }
    }

    /// The parts of the original file heard in `range` of the edited recording.
    func sourceRanges(in range: Range<Int64>) -> [Range<Int64>] {
        var result: [Range<Int64>] = []
        var offset: Int64 = 0
        for segment in segments {
            let from = max(0, range.lowerBound - offset)
            let to = min(segment.length, range.upperBound - offset)
            if from < to { result.append(segment.start + from ..< segment.start + to) }
            offset += segment.length
            if offset >= range.upperBound { break }
        }
        return result
    }

    /// Volume (0…1) at a position, from the fades.
    func fadeGain(at frame: Int64, length: Int64) -> Float {
        var gain: Float = 1
        let fadeIn = min(self.fadeIn, length), fadeOut = min(self.fadeOut, length)
        if fadeIn > 0 { gain *= min(1, (Float(frame) + 0.5) / Float(fadeIn)) }
        if fadeOut > 0 { gain *= min(1, (Float(length - frame) - 0.5) / Float(fadeOut)) }
        return max(0, gain)
    }
}

// MARK: - Rendering

/// Produces the edited sound from the original file, a chunk at a time. Used for both playback
/// and saving, so what you hear is what gets saved.
final class EditRenderer {
    let format: AVAudioFormat
    let length: Int64

    private struct Piece {
        let segment: AudioEdit.Segment
        let offset: Int64   // where it starts in the edited recording
        let inHalf: Int64   // half the crossfade with the piece before
        let outHalf: Int64  // half the crossfade with the piece after
    }

    private let file: AVAudioFile
    private let pieces: [Piece]
    private let fadeIn: Int64
    private let fadeOut: Int64
    private var mixBuffer: AVAudioPCMBuffer?
    private var readBuffer: AVAudioPCMBuffer?

    init(url: URL, edit: AudioEdit) throws {
        file = try AVAudioFile(forReading: url)
        format = file.processingFormat
        length = edit.length

        // Cuts are joined with a 10 ms crossfade, and trimmed ends get a 5 ms fade, so they don't click.
        let half = Int64(format.sampleRate * 0.005)
        let segments = edit.segments
        let sourceLength = file.length
        let halves: [Int64] = zip(segments, segments.dropFirst()).map { before, after in
            max(0, min(half, before.length / 2, after.length / 2, sourceLength - before.end, after.start))
        }
        var pieces: [Piece] = []
        var offset: Int64 = 0
        for (index, segment) in segments.enumerated() {
            pieces.append(Piece(segment: segment, offset: offset,
                                inHalf: index > 0 ? halves[index - 1] : 0,
                                outHalf: index < halves.count ? halves[index] : 0))
            offset += segment.length
        }
        self.pieces = pieces
        let trimmedStart = (segments.first?.start ?? 0) > 0
        let trimmedEnd = (segments.last?.end ?? sourceLength) < sourceLength
        fadeIn = min(length, max(edit.fadeIn, trimmedStart ? half : 0))
        fadeOut = min(length, max(edit.fadeOut, trimmedEnd ? half : 0))
    }

    /// Fills `buffer` with the edited sound from `position`, up to its capacity, `limit` or the end.
    func render(from position: Int64, limit: Int64? = nil, into buffer: AVAudioPCMBuffer) throws {
        let end = min(length, limit ?? length, position + Int64(buffer.frameCapacity))
        let count = Int(max(0, end - position))
        buffer.frameLength = AVAudioFrameCount(count)
        guard count > 0, let output = buffer.floatChannelData else { return }
        let channels = Int(format.channelCount)
        for channel in 0..<channels { vDSP_vclr(output[channel], 1, vDSP_Length(count)) }

        let mix = try scratch(&mixBuffer, frames: count)
        guard let mixed = mix.floatChannelData else { return }
        for piece in pieces {
            let pieceEnd = piece.offset + piece.segment.length
            let from = max(position, piece.offset - piece.inHalf)
            let to = min(end, pieceEnd + piece.outHalf)
            guard from < to else { continue }
            let frames = Int(to - from)
            try read(from: piece.segment.start + (from - piece.offset), count: frames, into: mixed)
            Self.ramp(mixed, channels: channels, window: from..<to,
                      over: piece.offset - piece.inHalf ..< piece.offset + piece.inHalf, rising: true)
            Self.ramp(mixed, channels: channels, window: from..<to,
                      over: pieceEnd - piece.outHalf ..< pieceEnd + piece.outHalf, rising: false)
            let at = Int(from - position)
            for channel in 0..<channels {
                vDSP_vadd(output[channel] + at, 1, mixed[channel], 1, output[channel] + at, 1, vDSP_Length(frames))
            }
        }
        Self.ramp(output, channels: channels, window: position..<end, over: 0..<fadeIn, rising: true)
        Self.ramp(output, channels: channels, window: position..<end, over: length - fadeOut ..< length, rising: false)
    }

    /// Multiplies the part of `data` (which holds `window`) inside `region` by a straight fade.
    private static func ramp(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, channels: Int,
                             window: Range<Int64>, over region: Range<Int64>, rising: Bool) {
        let part = window.clamped(to: region)
        guard !region.isEmpty, !part.isEmpty else { return }
        let size = Double(region.count)
        let first = (Double(part.lowerBound - region.lowerBound) + 0.5) / size
        for channel in 0..<channels {
            var start = Float(rising ? first : 1 - first)
            var step = Float((rising ? 1 : -1) / size)
            let samples = data[channel] + Int(part.lowerBound - window.lowerBound)
            vDSP_vrampmul(samples, 1, &start, &step, samples, 1, vDSP_Length(part.count))
        }
    }

    private func read(from start: Int64, count: Int, into target: UnsafePointer<UnsafeMutablePointer<Float>>) throws {
        if file.framePosition != start { file.framePosition = start }
        let chunk = try scratch(&readBuffer, frames: count)
        var filled = 0
        // A read may return less than asked for, so keep going until it's all there.
        while filled < count {
            try file.read(into: chunk, frameCount: AVAudioFrameCount(count - filled))
            let got = Int(chunk.frameLength)
            guard got > 0, let samples = chunk.floatChannelData else { break }
            for channel in 0..<Int(format.channelCount) {
                (target[channel] + filled).update(from: samples[channel], count: got)
            }
            filled += got
        }
        if filled < count {
            for channel in 0..<Int(format.channelCount) {
                vDSP_vclr(target[channel] + filled, 1, vDSP_Length(count - filled))
            }
        }
    }

    private func scratch(_ buffer: inout AVAudioPCMBuffer?, frames: Int) throws -> AVAudioPCMBuffer {
        if let buffer, Int(buffer.frameCapacity) >= frames { return buffer }
        guard let new = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw RecorderError.unsupportedFormat
        }
        buffer = new
        return new
    }
}

// MARK: - Saving

enum EditSaver {
    enum Destination { case copy, replaceOriginal }

    /// Writes the edited recording in the original's format and returns the new file.
    /// Replacing moves the original to the Trash. The new file is written completely before
    /// anything happens to the original.
    static func save(source: URL, edit: AudioEdit, destination: Destination,
                     trash: (URL) throws -> URL? = moveToTrash,
                     progress: (Double) -> Void = { _ in }) throws -> URL {
        let files = FileManager.default
        let folder = source.deletingLastPathComponent()
        let format = try matchingFormat(for: source)
        // Hidden, so a half-written file never shows up in the list.
        let temporary = folder.appendingPathComponent(".earshot-edit-\(UUID().uuidString).\(format.fileExtension)")
        do {
            try write(source: source, edit: edit, format: format, to: temporary, progress: progress)
            switch destination {
            case .copy:
                let url = copyURL(for: source, fileExtension: format.fileExtension)
                try files.moveItem(at: temporary, to: url)
                return url

            case .replaceOriginal:
                let created = try? files.attributesOfItem(atPath: source.path)[.creationDate]
                if let created { try? files.setAttributes([.creationDate: created], ofItemAtPath: temporary.path) }
                var url = source.deletingPathExtension().appendingPathExtension(format.fileExtension)
                if url.path != source.path && files.fileExists(atPath: url.path) {
                    url = copyURL(for: source, fileExtension: format.fileExtension)
                }
                let trashed: URL?
                do { trashed = try trash(source) } catch { throw EditError.cantTrash(source.lastPathComponent) }
                do {
                    try files.moveItem(at: temporary, to: url)
                } catch {
                    if let trashed { try? files.moveItem(at: trashed, to: source) } // put the original back
                    throw error
                }
                return url
            }
        } catch {
            try? files.removeItem(at: temporary)
            throw error
        }
    }

    static func moveToTrash(_ url: URL) throws -> URL? {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    static func matchingFormat(for url: URL) throws -> RecordingFormat {
        guard let file = try? AVAudioFile(forReading: url) else { throw EditError.cantRead(url.lastPathComponent) }
        let id = (file.fileFormat.settings[AVFormatIDKey] as? NSNumber)?.uint32Value
        switch id {
        case kAudioFormatLinearPCM: return .wav
        case kAudioFormatAppleLossless: return .alac
        default: return file.fileFormat.sampleRate > 48_000 ? .alac : .aac
        }
    }

    /// "Name (edited)", then "Name (edited 2)" and so on.
    static func copyURL(for source: URL, fileExtension: String) -> URL {
        let folder = source.deletingLastPathComponent()
        let name = source.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: #" \(edited( \d+)?\)$"#, with: "", options: .regularExpression)
        var url = folder.appendingPathComponent("\(name) (edited).\(fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) (edited \(counter)).\(fileExtension)")
            counter += 1
        }
        return url
    }

    private static func write(source: URL, edit: AudioEdit, format: RecordingFormat, to url: URL,
                              progress: (Double) -> Void) throws {
        let renderer = try EditRenderer(url: source, edit: edit)
        let settings = format.settings(sampleRate: renderer.format.sampleRate,
                                       channels: Int(renderer.format.channelCount))
        let output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                     interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: renderer.format, frameCapacity: 65_536) else {
            throw RecorderError.unsupportedFormat
        }
        var position: Int64 = 0
        while position < renderer.length {
            try renderer.render(from: position, into: buffer)
            try output.write(from: buffer)
            position += Int64(buffer.frameLength)
            progress(Double(position) / Double(renderer.length))
        }
        if #available(macOS 15.0, *) { output.close() }
    }
}

// MARK: - Waveform data

/// Loudest sample in every 64 frames of the original file: fine enough to zoom in for precise cuts,
/// and about 11 MB for an hour of sound.
struct SourcePeaks {
    static let framesPerBin: Int64 = 64
    let bins: [Float]
    let loudest: Float

    init?(url: URL) {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return nil }
        let size = Self.framesPerBin
        var bins = [Float](repeating: 0, count: Int((file.length + size - 1) / size))
        let channels = Int(buffer.format.channelCount)
        var position: Int64 = 0
        while position < file.length {
            do { try file.read(into: buffer) } catch { break }
            let frames = Int64(buffer.frameLength)
            guard frames > 0, let samples = buffer.floatChannelData else { break }
            var start = position
            while start < position + frames {
                let bin = start / size
                let end = min(position + frames, (bin + 1) * size)
                for channel in 0..<channels where Int(bin) < bins.count {
                    var peak: Float = 0
                    vDSP_maxmgv(samples[channel] + Int(start - position), 1, &peak, vDSP_Length(end - start))
                    bins[Int(bin)] = max(bins[Int(bin)], peak)
                }
                start = end
            }
            position += frames
        }
        self.bins = bins
        loudest = max(vDSP.maximum(bins), 0.000_1)
    }

    func peak(in range: Range<Int64>) -> Float {
        let first = max(0, Int(range.lowerBound / Self.framesPerBin))
        let last = min(bins.count - 1, Int((range.upperBound - 1) / Self.framesPerBin))
        guard first <= last else { return 0 }
        return bins.withUnsafeBufferPointer { pointer in
            var peak: Float = 0
            vDSP_maxv(pointer.baseAddress! + first, 1, &peak, vDSP_Length(last - first + 1))
            return peak
        }
    }
}

// MARK: - Playback of the unsaved edit

/// Plays an edit without saving it, rendering about a second ahead.
final class EditPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var feeder: Feeder?
    private var range: Range<Int64> = 0..<0
    private var fileRate = 48_000.0
    private var observer: NSObjectProtocol?

    /// Called on the main thread when the sound reaches the end.
    var onFinish: (() -> Void)?
    /// Called on the main thread when the output device changes mid-playback.
    var onInterruption: (() -> Void)?

    init() {
        engine.attach(node)
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                                          queue: .main) { [weak self] _ in
            guard let self, self.feeder != nil else { return }
            self.onInterruption?()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        stop()
    }

    func play(url: URL, edit: AudioEdit, range: Range<Int64>) throws {
        stop()
        let renderer = try EditRenderer(url: url, edit: edit)
        self.range = range
        fileRate = renderer.format.sampleRate
        engine.connect(node, to: engine.mainMixerNode, format: renderer.format)
        engine.prepare()
        try engine.start()

        let feeder = Feeder(renderer: renderer, node: node, range: range)
        feeder.onFinish = { [weak self, weak feeder] in
            guard let self, let feeder, self.feeder === feeder else { return }
            self.stop()
            self.onFinish?()
        }
        self.feeder = feeder
        feeder.fill()
        node.play()
    }

    func stop() {
        guard let feeder else { return }
        self.feeder = nil
        feeder.cancel()
        node.stop()
        engine.stop()
    }

    /// Where playback is in the edited recording.
    var position: Int64? {
        guard feeder != nil, let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
              let time = node.playerTime(forNodeTime: nodeTime), time.sampleRate > 0 else { return nil }
        let played = Int64(Double(max(0, time.sampleTime)) / time.sampleRate * fileRate)
        return min(range.upperBound, range.lowerBound + played)
    }

    private final class Feeder {
        private let renderer: EditRenderer
        private let node: AVAudioPlayerNode
        private let end: Int64
        private var position: Int64
        private let queue = DispatchQueue(label: "earshot.edit-player", qos: .userInitiated)
        private let lock = NSLock()
        private var cancelled = false
        var onFinish: (() -> Void)?

        init(renderer: EditRenderer, node: AVAudioPlayerNode, range: Range<Int64>) {
            self.renderer = renderer
            self.node = node
            position = range.lowerBound
            end = min(range.upperBound, renderer.length)
        }

        func fill() {
            queue.sync { for _ in 0..<4 { scheduleNext() } }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        private var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        private func scheduleNext() {
            guard !isCancelled, position < end,
                  let buffer = AVAudioPCMBuffer(pcmFormat: renderer.format,
                                                frameCapacity: AVAudioFrameCount(renderer.format.sampleRate / 4)) else { return }
            do {
                try renderer.render(from: position, limit: end, into: buffer)
            } catch {
                Log.write("Edit playback stopped: \(error)")
                DispatchQueue.main.async { self.onFinish?() }
                return
            }
            position += Int64(buffer.frameLength)
            if position >= end {
                node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    DispatchQueue.main.async { self?.onFinish?() }
                }
            } else {
                node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
                    guard let self else { return }
                    self.queue.async { self.scheduleNext() }
                }
            }
        }
    }
}
