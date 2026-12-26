import Accelerate
import AppKit
import AVFoundation
import CoreAudio

/// Everything needed to pull audio from one source: a process tap (system audio or one app)
/// or an input device. Used both for recordings and for the live monitors.
final class CaptureChain {
    let capture: DeviceCapture
    /// For app sources, the app's process, so callers can notice when it quits.
    let appPID: pid_t?
    private var tap: ProcessTap?
    private var watcher: ProcessListWatcher?

    init(source: SourceOption) throws {
        switch source.kind {
        case .system:
            // Leave Earshot's own sound (previews) out of system recordings.
            let excluded = CA.processObject(forPID: getpid()).map { [$0] } ?? []
            let tap = try ProcessTap(target: .everything(excluding: excluded))
            self.tap = tap
            appPID = nil
            capture = try DeviceCapture(deviceID: tap.aggregateID, streamFormat: tap.ioFormat,
                                        channels: Int(tap.ioFormat.mChannelsPerFrame),
                                        selection: .trailing(tap.tapBufferCount))

        case .app(let bundleID):
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
                throw RecorderError.appNotRunning(source.name)
            }
            let pid = app.processIdentifier
            let processes = SourceCatalog.processObjects(forApp: pid, bundleID: bundleID)
            guard !processes.isEmpty else { throw RecorderError.appHasNoAudio(source.name) }
            let tap = try ProcessTap(target: .processes(processes))
            self.tap = tap
            appPID = pid
            watcher = ProcessListWatcher { [weak tap] in
                tap?.updateProcesses(SourceCatalog.processObjects(forApp: pid, bundleID: bundleID))
            }
            capture = try DeviceCapture(deviceID: tap.aggregateID, streamFormat: tap.ioFormat,
                                        channels: Int(tap.ioFormat.mChannelsPerFrame),
                                        selection: .trailing(tap.tapBufferCount))

        case .input(let uid):
            guard let device = CA.device(withUID: uid),
                  let stream = CA.inputStreams(device).first,
                  let format = CA.streamFormat(stream) else {
                throw RecorderError.deviceMissing(source.name)
            }
            appPID = nil
            capture = try DeviceCapture(deviceID: device, streamFormat: format,
                                        channels: CA.inputChannels(device), selection: .leading)
        }
    }

    func start() throws { try capture.start() }

    func stop() {
        capture.stop()
        watcher?.invalidate()
        watcher = nil
        tap?.destroy()
        tap = nil
    }

    deinit { stop() }
}

/// Highest level per channel since the last read. Safe to feed from the audio thread.
final class PeakMeter {
    private let lock = NSLock()
    private var peaks: [Float]

    init(channels: Int) {
        peaks = Array(repeating: 0, count: max(1, channels))
    }

    func measure(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = vDSP_Length(buffer.frameLength)
        var newPeaks = [Float](repeating: 0, count: Int(buffer.format.channelCount))
        for channel in newPeaks.indices {
            vDSP_maxmgv(data[channel], 1, &newPeaks[channel], frames)
        }
        lock.lock()
        for channel in newPeaks.indices where channel < peaks.count {
            peaks[channel] = max(peaks[channel], newPeaks[channel])
        }
        lock.unlock()
    }

    func take() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let current = peaks
        peaks = Array(repeating: 0, count: current.count)
        return current
    }
}

/// Listens to a source without recording it, only to show its level.
final class LevelMonitor {
    let sourceID: String
    let appPID: pid_t?
    private let chain: CaptureChain
    private let meter: PeakMeter

    init(source: SourceOption) throws {
        chain = try CaptureChain(source: source)
        sourceID = source.id
        appPID = chain.appPID
        let meter = PeakMeter(channels: Int(chain.capture.outputFormat.channelCount))
        self.meter = meter
        chain.capture.onBuffer = { meter.measure($0) }
        try chain.start()
        Log.write("Monitoring \(source.name)")
    }

    func takePeaks() -> [Float] { meter.take() }

    func stop() { chain.stop() }
}

enum MonitorStatus: Equatable {
    case off
    case starting
    case live
    case recording
    case waiting(String)
    case blocked(String)
    case failed(String)
}
