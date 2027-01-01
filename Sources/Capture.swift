import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

// MARK: - Process tap (system audio or one app's audio)

/// A Core Audio process tap wrapped in a private aggregate device, so it can be
/// read like any input device.
final class ProcessTap {
    enum Target {
        case everything(excluding: [AudioObjectID])
        case processes([AudioObjectID])
    }

    let tapID: AudioObjectID
    let aggregateID: AudioObjectID
    /// Format of the buffers the aggregate device delivers for the tap. Its sample rate can be wrong
    /// (see CA.nominalSampleRate).
    let ioFormat: AudioStreamBasicDescription
    /// How many input buffers at the end of each IO callback belong to the tap.
    let tapBufferCount: Int

    private let tapDescription: CATapDescription
    private var currentProcesses: [AudioObjectID]
    private var destroyed = false
    private let lock = NSLock()

    init(target: Target) throws {
        let desc: CATapDescription
        switch target {
        case .everything(let excluded):
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
            currentProcesses = excluded
        case .processes(let ids):
            desc = CATapDescription(stereoMixdownOfProcesses: ids)
            currentProcesses = ids
        }
        desc.uuid = UUID()
        desc.name = "Earshot"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var tap = CA.unknownObject
        try check(AudioHardwareCreateProcessTap(desc, &tap), "Creating the audio tap")

        var composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earshot Recorder",
            kAudioAggregateDeviceUIDKey: "earshot.tap." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        let clockUID = CA.clockDeviceUID()
        if let clockUID {
            composition[kAudioAggregateDeviceMainSubDeviceKey] = clockUID
            composition[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: clockUID]]
        }

        var aggregate = CA.unknownObject
        let status = AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate)
        guard status == noErr else {
            AudioHardwareDestroyProcessTap(tap)
            throw CoreAudioError(action: "Creating the recording device", status: status)
        }

        // The clock device is output-only, so every input stream of the aggregate is the tap.
        let tapFormat = try? CA.read(tap, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        let streams = CA.inputStreams(aggregate)
        let streamFormat = streams.last.flatMap(CA.streamFormat)
        guard let format = streamFormat ?? tapFormat, format.mChannelsPerFrame > 0 else {
            AudioHardwareDestroyAggregateDevice(aggregate)
            AudioHardwareDestroyProcessTap(tap)
            throw RecorderError.unsupportedFormat
        }

        tapDescription = desc
        tapID = tap
        aggregateID = aggregate
        ioFormat = format
        tapBufferCount = max(1, streams.count)
        Log.write("Tap ready. tap format: \(tapFormat?.summary ?? "?"); io format: \(format.summary); "
                  + "device rate: \(CA.nominalSampleRate(aggregate).map { "\(Int($0)) Hz" } ?? "?"); "
                  + "input streams: \(streams.count); clock: \(clockUID ?? "none"); processes: \(currentProcesses)")
    }

    /// Re-points an app tap at the app's current audio processes (browsers start new
    /// helper processes as you open tabs).
    func updateProcesses(_ ids: [AudioObjectID]) {
        lock.lock()
        defer { lock.unlock() }
        guard !destroyed, Set(ids) != Set(currentProcesses) else { return }
        tapDescription.processes = ids
        var addr = CA.propertyAddress(kAudioTapPropertyDescription)
        var desc: CATapDescription = tapDescription
        let status = withUnsafeMutablePointer(to: &desc) {
            AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        if status == noErr { currentProcesses = ids }
        Log.write("Updated tapped processes to \(ids): status \(status)")
    }

    func destroy() {
        lock.lock()
        defer { lock.unlock() }
        guard !destroyed else { return }
        destroyed = true
        AudioHardwareDestroyAggregateDevice(aggregateID)
        AudioHardwareDestroyProcessTap(tapID)
    }

    deinit { destroy() }
}

// MARK: - Reading audio from a device

/// Runs an IO callback on a device (a real input device, or a tap's aggregate device)
/// and hands out the first one or two channels as standard Float32 buffers.
final class DeviceCapture {
    enum BufferSelection {
        case leading
        case trailing(Int)
    }

    let deviceID: AudioObjectID
    /// Format of the buffers handed out from now on. The sample rate follows the device's, which can
    /// change while capturing, so go by each buffer's own format.
    var outputFormat: AVAudioFormat {
        formatLock.lock()
        defer { formatLock.unlock() }
        return currentFormat
    }
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    private let selection: BufferSelection
    private let channelCount: Int
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "earshot.io", qos: .userInteractive)
    private var loggedLayout = false
    private let formatLock = NSLock()
    private var currentFormat: AVAudioFormat
    private let rateQueue = DispatchQueue(label: "earshot.sample-rate")
    private var rateListener: AudioObjectPropertyListenerBlock?

    init(deviceID: AudioObjectID, streamFormat: AudioStreamBasicDescription, channels: Int,
         selection: BufferSelection) throws {
        guard streamFormat.isFloat32, streamFormat.mSampleRate > 0, channels > 0 else {
            Log.write("Unsupported device format: \(streamFormat.summary)")
            throw RecorderError.unsupportedFormat
        }
        self.deviceID = deviceID
        self.selection = selection
        channelCount = min(channels, 2)
        let rate = CA.nominalSampleRate(deviceID) ?? streamFormat.mSampleRate
        guard let format = Self.format(sampleRate: rate, channels: channelCount) else {
            throw RecorderError.unsupportedFormat
        }
        currentFormat = format
    }

    private static func format(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                      channels: AVAudioChannelCount(channels), interleaved: false)
    }

    func start() throws {
        let block: AudioDeviceIOBlock = { [weak self] _, input, _, _, _ in
            self?.process(input)
        }
        var newProcID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&newProcID, deviceID, ioQueue, block), "Setting up audio input")
        guard let newProcID else { throw RecorderError.unsupportedFormat }
        watchSampleRate()
        let status = AudioDeviceStart(deviceID, newProcID)
        guard status == noErr else {
            stopWatchingSampleRate()
            AudioDeviceDestroyIOProcID(deviceID, newProcID)
            throw CoreAudioError(action: "Starting the audio device", status: status)
        }
        procID = newProcID
    }

    func stop() {
        guard let procID else { return }
        stopWatchingSampleRate()
        AudioDeviceStop(deviceID, procID)
        AudioDeviceDestroyIOProcID(deviceID, procID)
        self.procID = nil
    }

    deinit { stop() }

    private func watchSampleRate() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.updateSampleRate() }
        var addr = CA.propertyAddress(kAudioDevicePropertyNominalSampleRate)
        if AudioObjectAddPropertyListenerBlock(deviceID, &addr, rateQueue, listener) == noErr {
            rateListener = listener
        }
        updateSampleRate() // in case it changed since init
    }

    private func stopWatchingSampleRate() {
        guard let rateListener else { return }
        var addr = CA.propertyAddress(kAudioDevicePropertyNominalSampleRate)
        AudioObjectRemovePropertyListenerBlock(deviceID, &addr, rateQueue, rateListener)
        self.rateListener = nil
    }

    private func updateSampleRate() {
        guard let rate = CA.nominalSampleRate(deviceID) else { return }
        formatLock.lock()
        defer { formatLock.unlock() }
        guard rate != currentFormat.sampleRate,
              let format = Self.format(sampleRate: rate, channels: channelCount) else { return }
        Log.write("Sample rate changed from \(Int(currentFormat.sampleRate)) to \(Int(rate)) Hz")
        currentFormat = format
    }

    private func process(_ input: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count > 0 else { return }

        if !loggedLayout {
            loggedLayout = true
            let layout = list.map { "\($0.mNumberChannels)ch/\($0.mDataByteSize)B" }.joined(separator: ", ")
            Log.write("First audio callback: \(list.count) buffer(s): \(layout)")
        }

        let range: Range<Int>
        switch selection {
        case .leading: range = 0..<list.count
        case .trailing(let count): range = max(0, list.count - count)..<list.count
        }

        // Collect pointers to the first `channelCount` channels, wherever they live.
        var sources: [(pointer: UnsafePointer<Float>?, stride: Int)] = []
        var frames = Int.max
        for index in range where sources.count < channelCount {
            let buffer = list[index]
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0 else { continue }
            frames = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
            let base = buffer.mData?.assumingMemoryBound(to: Float.self)
            for channel in 0..<channels where sources.count < channelCount {
                sources.append((base.map { UnsafePointer($0 + channel) }, channels))
            }
        }
        guard frames != .max, frames > 0, !sources.isEmpty,
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frames)),
              let destination = output.floatChannelData else { return }
        output.frameLength = AVAudioFrameCount(frames)

        for channel in 0..<channelCount {
            let source = sources[min(channel, sources.count - 1)]
            let target = destination[channel]
            guard let pointer = source.pointer else {
                target.update(repeating: 0, count: frames)
                continue
            }
            if source.stride == 1 {
                target.update(from: pointer, count: frames)
            } else {
                for frame in 0..<frames { target[frame] = pointer[frame * source.stride] }
            }
        }
        onBuffer?(output)
    }
}

// MARK: - Watching for new audio processes

final class ProcessListWatcher {
    private let queue = DispatchQueue(label: "earshot.process-list")
    private var block: AudioObjectPropertyListenerBlock?

    init(onChange: @escaping () -> Void) {
        let listener: AudioObjectPropertyListenerBlock = { _, _ in onChange() }
        var addr = CA.propertyAddress(kAudioHardwarePropertyProcessObjectList)
        if AudioObjectAddPropertyListenerBlock(CA.systemObject, &addr, queue, listener) == noErr {
            block = listener
        }
    }

    func invalidate() {
        guard let block else { return }
        var addr = CA.propertyAddress(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(CA.systemObject, &addr, queue, block)
        self.block = nil
        queue.sync {}
    }

    deinit { invalidate() }
}
