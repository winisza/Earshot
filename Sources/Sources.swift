import AppKit
import CoreAudio

struct SourceOption: Identifiable, Hashable {
    enum Kind: Hashable {
        case system
        case app(bundleID: String)
        case input(uid: String)
    }

    let kind: Kind
    let name: String
    var isPlaying = false
    var isAvailable = true
    var icon: NSImage?

    var id: String {
        switch kind {
        case .system: return "system"
        case .app(let bundleID): return "app:" + bundleID
        case .input(let uid): return "input:" + uid
        }
    }

    static let system = SourceOption(kind: .system, name: "All system audio")

    static func == (lhs: SourceOption, rhs: SourceOption) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.isPlaying == rhs.isPlaying
            && lhs.isAvailable == rhs.isAvailable
    }

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum SourceCatalog {
    private static var iconCache: [String: NSImage] = [:]

    /// Running apps, with the ones playing sound right now first.
    static func apps() -> [SourceOption] {
        // Credit sound from helper processes to the app responsible for them.
        var playing = Set<pid_t>()
        for object in CA.processObjects() where CA.isRunningOutput(object) {
            playing.insert(Responsibility.responsiblePID(for: CA.pid(ofProcess: object)))
        }

        let me = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var result: [SourceOption] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let bundleID = app.bundleIdentifier, app.processIdentifier != me,
                  !seen.contains(bundleID),
                  // Skip helpers (e.g. "Safari Graphics and Media"); they're recorded with their app.
                  Responsibility.responsiblePID(for: app.processIdentifier) == app.processIdentifier
            else { continue }
            let isPlaying = playing.contains(app.processIdentifier)
            guard app.activationPolicy == .regular || isPlaying else { continue }
            seen.insert(bundleID)
            result.append(SourceOption(kind: .app(bundleID: bundleID),
                                       name: app.localizedName ?? bundleID,
                                       isPlaying: isPlaying,
                                       icon: icon(for: app, bundleID: bundleID)))
        }
        return result.sorted {
            ($0.isPlaying ? 0 : 1, $0.name.localizedLowercase) < ($1.isPlaying ? 0 : 1, $1.name.localizedLowercase)
        }
    }

    /// Microphones, audio interfaces and virtual input devices.
    static func inputs() -> [SourceOption] {
        let defaultInput = CA.defaultInputDevice()
        return CA.allDevices().compactMap { device -> SourceOption? in
            guard CA.inputChannels(device) > 0, let uid = CA.deviceUID(device) else { return nil }
            var name = CA.deviceName(device) ?? "Input device"
            if device == defaultInput { name += " (default)" }
            return SourceOption(kind: .input(uid: uid), name: name)
        }
        .sorted { $0.name.localizedLowercase < $1.name.localizedLowercase }
    }

    /// Every Core Audio process that belongs to the app: the app itself plus helpers it
    /// is responsible for (web content, GPU and renderer processes).
    static func processObjects(forApp pid: pid_t, bundleID: String) -> [AudioObjectID] {
        CA.processObjects().filter { object in
            let processPID = CA.pid(ofProcess: object)
            if processPID == pid || Responsibility.responsiblePID(for: processPID) == pid { return true }
            if let processBundle = CA.bundleID(ofProcess: object), processBundle.hasPrefix(bundleID + ".") {
                return true
            }
            return false
        }
    }

    private static func icon(for app: NSRunningApplication, bundleID: String) -> NSImage? {
        if let cached = iconCache[bundleID] { return cached }
        guard let original = app.icon, let icon = original.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        iconCache[bundleID] = icon
        return icon
    }
}
