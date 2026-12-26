import Accelerate
import AVFoundation
import SwiftUI

/// Plays recordings inside Earshot. Earshot's own sound is excluded from "All system audio",
/// so previewing while recording doesn't end up in the recording.
final class PreviewPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = PreviewPlayer()

    @Published private(set) var url: URL?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var peaks: [Float] = []
    @Published var errorMessage: String?

    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var peakCache: [URL: (date: Date?, peaks: [Float])] = [:]

    var progress: Double { duration > 0 ? currentTime / duration : 0 }

    func isCurrent(_ url: URL) -> Bool { self.url == url }

    /// Plays `url`, or pauses/resumes it if it's already loaded.
    func play(_ url: URL) {
        if self.url == url, player != nil {
            togglePlayPause()
            return
        }
        guard load(url) else { return }
        resume()
    }

    /// Opens `url` in the player without starting it.
    func show(_ url: URL) { load(url) }

    func togglePlayPause() {
        guard let player else { return }
        player.isPlaying ? pause() : resume()
    }

    func seek(to fraction: Double) {
        guard let player, duration > 0 else { return }
        player.currentTime = max(0, min(duration, fraction * duration))
        currentTime = player.currentTime
    }

    func skip(by seconds: TimeInterval) {
        guard let player else { return }
        player.currentTime = max(0, min(duration, player.currentTime + seconds))
        currentTime = player.currentTime
    }

    func close() {
        stopTimer()
        player?.stop()
        player = nil
        url = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        peaks = []
    }

    /// Closes the player if it has one of these files open (e.g. they were moved to the Trash).
    func closeIfShowing(_ urls: [URL]) {
        if let url, urls.contains(url) { close() }
    }

    // MARK: Private

    @discardableResult
    private func load(_ url: URL) -> Bool {
        close()
        errorMessage = nil
        do {
            let newPlayer = try AVAudioPlayer(contentsOf: url)
            newPlayer.delegate = self
            newPlayer.prepareToPlay()
            player = newPlayer
            self.url = url
            duration = newPlayer.duration
            loadPeaks(for: url)
            return true
        } catch {
            errorMessage = "Couldn't play “\(url.lastPathComponent)”: \(error.localizedDescription)"
            return false
        }
    }

    private func resume() {
        guard let player else { return }
        if player.currentTime >= duration - 0.05 { player.currentTime = 0 }
        isPlaying = player.play()
        if isPlaying { startTimer() }
    }

    private func pause() {
        player?.pause()
        isPlaying = false
        stopTimer()
        currentTime = player?.currentTime ?? 0
    }

    private func startTimer() {
        stopTimer()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let player = self.player else { return }
            self.currentTime = player.currentTime
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [self] in
            guard finished === player else { return }
            stopTimer()
            isPlaying = false
            finished.currentTime = 0
            currentTime = 0
        }
    }

    // MARK: Waveform

    private func loadPeaks(for url: URL) {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if let cached = peakCache[url], cached.date == modified {
            peaks = cached.peaks
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.computePeaks(url: url, bins: 180)
            DispatchQueue.main.async { [self] in
                peakCache[url] = (modified, result)
                if self.url == url { peaks = result }
            }
        }
    }

    /// Loudest sample in each of `bins` equal slices of the file, read in chunks so long
    /// recordings don't have to fit in memory.
    static func computePeaks(url: URL, bins: Int) -> [Float] {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return [] }
        let total = file.length
        let binCount = Int64(bins)
        var result = [Float](repeating: 0, count: bins)
        var position: Int64 = 0

        while position < total {
            do { try file.read(into: buffer) } catch { break }
            let frames = Int64(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { break }
            let chunkEnd = position + frames
            var start = position
            while start < chunkEnd {
                let bin = min(binCount - 1, start * binCount / total)
                let binEnd = min(chunkEnd, max(start + 1, ((bin + 1) * total + binCount - 1) / binCount))
                let offset = Int(start - position)
                let length = vDSP_Length(binEnd - start)
                for channel in 0..<Int(buffer.format.channelCount) {
                    var peak: Float = 0
                    vDSP_maxmgv(channels[channel] + offset, 1, &peak, length)
                    result[Int(bin)] = max(result[Int(bin)], peak)
                }
                start = binEnd
            }
            position = chunkEnd
        }
        return result
    }
}

// MARK: - Views

struct PlayerBar: View {
    @EnvironmentObject private var player: PreviewPlayer

    var body: some View {
        if let url = player.url {
            HStack(spacing: 12) {
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18))
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.space, modifiers: [])
                .help(player.isPlaying ? "Pause (Space)" : "Play (Space)")

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(url.deletingPathExtension().lastPathComponent)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        // Duration rounded, like the list; elapsed counts up in whole seconds.
                        Text("\(Self.time(min(player.currentTime, player.duration.rounded()))) / \(Self.time(player.duration.rounded()))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    WaveformScrubber(peaks: player.peaks, progress: player.progress) { player.seek(to: $0) }
                        .frame(height: 30)
                }

                Button {
                    player.close()
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Close preview")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
            .background {
                // ← / → skip 5 seconds
                Group {
                    Button("") { player.skip(by: -5) }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button("") { player.skip(by: 5) }.keyboardShortcut(.rightArrow, modifiers: [])
                }
                .opacity(0)
                .accessibilityHidden(true)
            }
        }
    }

    static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.isFinite ? seconds : 0)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The recording's waveform; the played part is tinted. Click or drag to seek.
struct WaveformScrubber: View {
    let peaks: [Float]
    let progress: Double
    let onSeek: (Double) -> Void

    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let played = Color.accentColor
                let unplayed = Color.primary.opacity(0.22)
                guard !peaks.isEmpty else {
                    // Waveform still loading: a plain progress track.
                    let track = CGRect(x: 0, y: size.height / 2 - 2, width: size.width, height: 4)
                    context.fill(Path(roundedRect: track, cornerRadius: 2), with: .color(unplayed))
                    var done = track
                    done.size.width = size.width * progress
                    context.fill(Path(roundedRect: done, cornerRadius: 2), with: .color(played))
                    return
                }
                let loudest = max(peaks.max() ?? 0, 0.000_1)
                let step = size.width / CGFloat(peaks.count)
                let barWidth = max(1, step * 0.62)
                for (index, peak) in peaks.enumerated() {
                    let height = max(2, CGFloat(sqrt(peak / loudest)) * size.height)
                    let rect = CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                                      width: barWidth, height: height)
                    let isPlayed = (Double(index) + 0.5) / Double(peaks.count) <= progress
                    context.fill(Path(roundedRect: rect, cornerRadius: barWidth / 2),
                                 with: .color(isPlayed ? played : unplayed))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                onSeek(min(1, max(0, value.location.x / max(geometry.size.width, 1))))
            })
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(Int(progress * 100)) percent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onSeek(min(1, progress + 0.05))
            case .decrement: onSeek(max(0, progress - 0.05))
            @unknown default: break
            }
        }
    }
}
