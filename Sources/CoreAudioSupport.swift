import AudioToolbox
import CoreAudio
import Foundation

// MARK: - Errors

struct CoreAudioError: LocalizedError {
    let action: String
    let status: OSStatus

    var errorDescription: String? {
        "\(action) failed (Core Audio error \(status)\(fourCharCode.map { " “\($0)”" } ?? ""))."
    }

    private var fourCharCode: String? {
        let value = UInt32(bitPattern: status)
        let bytes = [24, 16, 8, 0].map { UInt8((value >> $0) & 0xFF) }
        guard bytes.allSatisfy({ (32..<127).contains($0) }) else { return nil }
        return String(bytes: bytes, encoding: .ascii)
    }
}

func check(_ status: OSStatus, _ action: @autoclosure () -> String) throws {
    guard status == noErr else { throw CoreAudioError(action: action(), status: status) }
}

// MARK: - Property access

enum CA {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    static let unknownObject = AudioObjectID(kAudioObjectUnknown)

    static func propertyAddress(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    /// Reads a fixed-size, plain-data property.
    static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        default defaultValue: T) throws -> T {
        var addr = propertyAddress(selector, scope: scope)
        var size = UInt32(MemoryLayout<T>.size)
        var value = defaultValue
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        try check(status, "Reading audio property")
        return value
    }

    static func readArray<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                             filler: T) -> [T] {
        var addr = propertyAddress(selector, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var items = [T](repeating: filler, count: Int(size) / MemoryLayout<T>.stride)
        let status = items.withUnsafeMutableBytes { buffer in
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }
        return Array(items.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    static func readString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                           scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var addr = propertyAddress(selector, scope: scope)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    // MARK: Processes

    static func processObjects() -> [AudioObjectID] {
        readArray(systemObject, kAudioHardwarePropertyProcessObjectList, filler: AudioObjectID(0))
    }

    static func pid(ofProcess object: AudioObjectID) -> pid_t {
        (try? read(object, kAudioProcessPropertyPID, default: pid_t(-1))) ?? -1
    }

    static func bundleID(ofProcess object: AudioObjectID) -> String? {
        readString(object, kAudioProcessPropertyBundleID)
    }

    static func isRunningOutput(_ object: AudioObjectID) -> Bool {
        ((try? read(object, kAudioProcessPropertyIsRunningOutput, default: UInt32(0))) ?? 0) != 0
    }

    static func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = propertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var result = unknownObject
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(systemObject, &addr, UInt32(MemoryLayout<pid_t>.size),
                                                &qualifier, &size, &result)
        return status == noErr && result != unknownObject ? result : nil
    }

    // MARK: Devices

    static func allDevices() -> [AudioObjectID] {
        readArray(systemObject, kAudioHardwarePropertyDevices, filler: AudioObjectID(0))
    }

    static func defaultOutputDevice() -> AudioObjectID? {
        let id = (try? read(systemObject, kAudioHardwarePropertyDefaultOutputDevice, default: unknownObject)) ?? unknownObject
        return id == unknownObject ? nil : id
    }

    static func defaultInputDevice() -> AudioObjectID? {
        let id = (try? read(systemObject, kAudioHardwarePropertyDefaultInputDevice, default: unknownObject)) ?? unknownObject
        return id == unknownObject ? nil : id
    }

    static func deviceUID(_ device: AudioObjectID) -> String? {
        readString(device, kAudioDevicePropertyDeviceUID)
    }

    static func deviceName(_ device: AudioObjectID) -> String? {
        readString(device, kAudioObjectPropertyName)
    }

    static func device(withUID uid: String) -> AudioObjectID? {
        allDevices().first { deviceUID($0) == uid }
    }

    static func transportType(_ device: AudioObjectID) -> UInt32 {
        (try? read(device, kAudioDevicePropertyTransportType, default: UInt32(0))) ?? 0
    }

    /// Channel count of every stream in the given direction.
    static func streamChannels(_ device: AudioObjectID, scope: AudioObjectPropertyScope) -> [Int] {
        var addr = propertyAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return [] }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.map { Int($0.mNumberChannels) }
    }

    static func inputChannels(_ device: AudioObjectID) -> Int {
        streamChannels(device, scope: kAudioObjectPropertyScopeInput).reduce(0, +)
    }

    static func outputChannels(_ device: AudioObjectID) -> Int {
        streamChannels(device, scope: kAudioObjectPropertyScopeOutput).reduce(0, +)
    }

    static func inputStreams(_ device: AudioObjectID) -> [AudioObjectID] {
        readArray(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput, filler: AudioObjectID(0))
    }

    static func streamFormat(_ stream: AudioObjectID) -> AudioStreamBasicDescription? {
        try? read(stream, kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
    }

    /// The rate a device really runs at. Go by this rather than by a stream's format: a tap's stream
    /// keeps saying 48 kHz even when its aggregate device runs (and delivers audio) at 44.1 kHz.
    static func nominalSampleRate(_ device: AudioObjectID) -> Double? {
        guard let rate = try? read(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)), rate > 0 else { return nil }
        return rate
    }

    /// An output-only device to act as the clock for a tap's aggregate device.
    /// Devices with inputs are avoided on purpose: pulling them into the aggregate
    /// would open their microphone (and push Bluetooth headphones into call mode).
    static func clockDeviceUID() -> String? {
        func outputOnly(_ device: AudioObjectID) -> Bool {
            inputChannels(device) == 0 && outputChannels(device) > 0
        }
        if let device = defaultOutputDevice(), outputOnly(device), let uid = deviceUID(device) {
            return uid
        }
        let candidates = allDevices().filter(outputOnly)
        let builtIn = candidates.first { transportType($0) == kAudioDeviceTransportTypeBuiltIn }
        return (builtIn ?? candidates.first).flatMap(deviceUID)
    }
}

extension AudioStreamBasicDescription {
    var isFloat32: Bool {
        mFormatID == kAudioFormatLinearPCM && (mFormatFlags & kAudioFormatFlagIsFloat) != 0 && mBitsPerChannel == 32
    }

    var isNonInterleaved: Bool { (mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 }

    var summary: String {
        let kind = (mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "float" : "int"
        return "\(Int(mSampleRate)) Hz, \(mChannelsPerFrame) ch, \(mBitsPerChannel)-bit \(kind), "
            + (isNonInterleaved ? "non-interleaved" : "interleaved")
    }
}

// MARK: - Which app owns a helper process

/// Browsers play audio from helper processes (Safari: WebKit GPU process, Chrome: Chrome Helper).
/// macOS tracks the "responsible" app for those; we use it to group helpers under their app.
enum Responsibility {
    private typealias Function = @convention(c) (pid_t) -> pid_t

    private static let function: Function? = {
        guard let handle = dlopen(nil, RTLD_NOW),
              let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: Function.self)
    }()

    static func responsiblePID(for pid: pid_t) -> pid_t {
        guard pid > 0, let function else { return pid }
        let result = function(pid)
        return result > 0 ? result : pid
    }
}

// MARK: - System audio recording permission

/// macOS has no public API to check the "System Audio Recording" permission, so this
/// uses the TCC framework directly. If that ever disappears, the system still shows its
/// prompt the first time recording starts.
enum AudioCapturePermission {
    enum Status { case authorized, denied, unknown }

    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    static var status: Status {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    static func request(_ completion: @escaping (Bool) -> Void) {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else {
            completion(true)
            return
        }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in completion(granted) }
    }
}

// MARK: - Log file (~/Library/Logs/Earshot.log)

enum Log {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Earshot.log")
    private static let queue = DispatchQueue(label: "earshot.log")

    static func write(_ message: String) {
        let line = "\(Date().formatted(.iso8601)) \(message)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: fileURL)
            }
        }
    }
}
