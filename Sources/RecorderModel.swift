import AppKit
import AVFoundation
import CoreAudio
import SwiftUI

// MARK: - One recording

final class RecordingSession {
    let url: URL
    let sourceID: String
    let writer: RecordingWriter
    private let chain: CaptureChain
    private var activity: NSObjectProtocol?

    init(source: SourceOption, format: RecordingFormat, folder: URL) throws {
        chain = try CaptureChain(source: source)
        sourceID = source.id
        url = Self.makeURL(folder: folder, sourceName: source.name, fileExtension: format.fileExtension)
        writer = try RecordingWriter(url: url, format: format, input: chain.capture.outputFormat)
        Log.write("Recording \(source.name) to \(url.lastPathComponent) as \(format.shortTitle)")
    }

    func start() throws {
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "Recording audio")
        let writer = self.writer
        chain.capture.onBuffer = { writer.append($0) }
        try chain.start()
    }

    func stop(completion: @escaping () -> Void) {
        tearDown()
        writer.finish(completion)
    }

    /// Stops and deletes the file (used when starting fails).
    func discard() {
        tearDown()
        let url = self.url
        writer.finish { try? FileManager.default.removeItem(at: url) }
    }

    private func tearDown() {
        chain.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private static func makeURL(folder: URL, sourceName: String, fileExtension: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stamp = formatter.string(from: Date())
        let safeName = sourceName
            .replacingOccurrences(of: " (default)", with: "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        var url = folder.appendingPathComponent("\(safeName) \(stamp).\(fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(safeName) \(stamp) \(counter).\(fileExtension)")
            counter += 1
        }
        return url
    }
}

// MARK: - Saved recordings

struct RecordingItem: Identifiable, Hashable {
    let url: URL
    let date: Date
    let size: Int64
    let duration: TimeInterval?

    var id: URL { url }
    var name: String { url.deletingPathExtension().lastPathComponent }
}

// MARK: - App state

final class RecorderModel: ObservableObject {
    static let shared = RecorderModel()

    private enum Keys {
        static let source = "selectedSource"
        static let sourceName = "selectedSourceName"
        static let format = "format"
        static let folder = "folder"
        static let computerSource = "monitorComputerSource"
        static let computerSourceName = "monitorComputerSourceName"
        static let monitorComputer = "monitorComputer"
        static let monitorMic = "monitorMic"
        static let monitorMicID = "monitorMicID"
        static let monitorMicName = "monitorMicName"
    }

    @Published private(set) var apps: [SourceOption] = []
    @Published private(set) var inputs: [SourceOption] = []
    @Published var selectedID: String {
        didSet {
            UserDefaults.standard.set(selectedID, forKey: Keys.source)
            if let source = selectedSource, source.isAvailable {
                UserDefaults.standard.set(source.name, forKey: Keys.sourceName)
            }
            errorMessage = nil
            // The monitor of the matching kind follows the source picker.
            if selectedIsInput {
                if monitorMicID != selectedID { monitorMicID = selectedID }
            } else if computerSourceID != selectedID {
                computerSourceID = selectedID
                UserDefaults.standard.set(selectedID, forKey: Keys.computerSource)
                if let source = selectedSource, source.isAvailable {
                    UserDefaults.standard.set(source.name, forKey: Keys.computerSourceName)
                }
            }
            updateMonitors()
        }
    }

    // MARK: Monitoring state

    /// Live level of the computer source (system audio or an app) before recording.
    @Published var monitorComputer: Bool {
        didSet {
            UserDefaults.standard.set(monitorComputer, forKey: Keys.monitorComputer)
            updateMonitors()
        }
    }
    /// Live level of a microphone before recording. Off by default: it turns on the mic indicator.
    @Published var monitorMic: Bool {
        didSet {
            UserDefaults.standard.set(monitorMic, forKey: Keys.monitorMic)
            updateMonitors()
        }
    }
    @Published var monitorMicID: String {
        didSet {
            UserDefaults.standard.set(monitorMicID, forKey: Keys.monitorMicID)
            if let mic = inputs.first(where: { $0.id == monitorMicID }) {
                UserDefaults.standard.set(mic.name, forKey: Keys.monitorMicName)
            }
            // When a mic is the recording source, the mic picker changes it too.
            if selectedIsInput && selectedID != monitorMicID && !isRecording && !isStarting {
                selectedID = monitorMicID
            }
            updateMonitors()
        }
    }
    @Published private(set) var computerSourceID: String
    @Published private(set) var computerLevels: [Float] = [0, 0]
    @Published private(set) var micLevels: [Float] = [0, 0]
    @Published private(set) var computerStatus: MonitorStatus = .off
    @Published private(set) var micStatus: MonitorStatus = .off
    @Published private(set) var computerHearing = false
    @Published private(set) var micHearing = false
    @Published var format: RecordingFormat {
        didSet { UserDefaults.standard.set(format.rawValue, forKey: Keys.format) }
    }
    @Published private(set) var folder: URL
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var fileSize: Int64 = 0
    @Published private(set) var activeSourceName = ""
    @Published var errorMessage: String?
    @Published private(set) var recordings: [RecordingItem] = []
    @Published private(set) var systemAudioAccess: AudioCapturePermission.Status = .unknown
    /// The recording open in the editor.
    @Published var editor: EditorModel?

    private var session: RecordingSession?
    private var startCancelled = false
    private var meterTimer: Timer?
    private var refreshTimer: Timer?
    private var tickCount = 0

    private var computerMonitor: LevelMonitor?
    private var micMonitor: LevelMonitor?
    private var lastComputerSound = Date.distantPast
    private var lastMicSound = Date.distantPast
    private var askingComputerPermission = false
    private var askedComputerPermission = false
    private var askingMicPermission = false

    init() {
        let defaults = UserDefaults.standard
        let selected = defaults.string(forKey: Keys.source) ?? SourceOption.system.id
        selectedID = selected
        format = RecordingFormat(rawValue: defaults.string(forKey: Keys.format) ?? "") ?? .aac
        if let path = defaults.string(forKey: Keys.folder) {
            folder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            folder = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Music/Earshot", isDirectory: true)
        }
        computerSourceID = selected.hasPrefix("input:")
            ? (defaults.string(forKey: Keys.computerSource) ?? SourceOption.system.id)
            : selected
        monitorComputer = defaults.object(forKey: Keys.monitorComputer) as? Bool ?? true
        monitorMic = defaults.object(forKey: Keys.monitorMic) as? Bool ?? false
        monitorMicID = selected.hasPrefix("input:") ? selected : (defaults.string(forKey: Keys.monitorMicID) ?? "")

        refreshSources()
        if monitorMicID.isEmpty {
            // Start with the system's default input.
            let defaultUID = CA.defaultInputDevice().flatMap(CA.deviceUID)
            monitorMicID = inputs.first { $0.id == "input:" + (defaultUID ?? "") }?.id ?? inputs.first?.id ?? ""
        }
        reloadRecordings()

        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.isRecording { self.refreshSources() }
            self.monitorHousekeeping()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer

        // Start monitors once the app has finished launching (a permission prompt may appear).
        DispatchQueue.main.async { self.updateMonitors() }
    }

    // MARK: Sources

    var pickerApps: [SourceOption] { withMissingSelection(apps, prefix: "app:") }
    var pickerInputs: [SourceOption] { withMissingSelection(inputs, prefix: "input:") }

    var selectedSource: SourceOption? {
        if selectedID == SourceOption.system.id { return .system }
        return (pickerApps + pickerInputs).first { $0.id == selectedID }
    }

    var selectedIsInput: Bool { selectedID.hasPrefix("input:") }

    func refreshSources() {
        let newApps = SourceCatalog.apps()
        let newInputs = SourceCatalog.inputs()
        if newApps != apps { apps = newApps }
        if newInputs != inputs { inputs = newInputs }
        let access = AudioCapturePermission.status
        if access != systemAudioAccess { systemAudioAccess = access }
    }

    /// Keeps a chosen app or device in the menu while it's closed or unplugged.
    private func withMissingSelection(_ list: [SourceOption], prefix: String) -> [SourceOption] {
        guard selectedID.hasPrefix(prefix), !list.contains(where: { $0.id == selectedID }) else { return list }
        let key = String(selectedID.dropFirst(prefix.count))
        let savedName = UserDefaults.standard.string(forKey: Keys.sourceName) ?? key
        let kind: SourceOption.Kind = prefix == "app:" ? .app(bundleID: key) : .input(uid: key)
        return list + [SourceOption(kind: kind, name: savedName, isAvailable: false)]
    }

    // MARK: Recording

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    /// Records the one app that's playing sound right now. If several apps (or none)
    /// are playing, records all system audio instead.
    func recordWhatsPlaying() {
        guard !isRecording, !isStarting else { return }
        refreshSources()
        let playing = apps.filter(\.isPlaying)
        selectedID = playing.count == 1 ? playing[0].id : SourceOption.system.id
        Log.write("Record what's playing: \(playing.map(\.name)) → \(selectedID)")
        startRecording()
    }

    /// earshot://toggle-playing  start recording what's playing, or stop if already recording
    /// earshot://record-playing  start recording what's playing
    /// earshot://record          start recording the selected source
    /// earshot://stop            stop recording
    func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "earshot" else { return }
        let command = (url.host ?? url.path).lowercased()
        Log.write("Received link: \(url.absoluteString)")
        switch command {
        case "toggle-playing", "toggle":
            if isRecording || isStarting { stopRecording() }
            else if command == "toggle" { startRecording() }
            else { recordWhatsPlaying() }
        case "record-playing": recordWhatsPlaying()
        case "record", "start": startRecording()
        case "stop": stopRecording()
        default: break
        }
    }

    func startRecording() {
        guard !isRecording, !isStarting else { return }
        errorMessage = nil
        refreshSources()
        guard let source = selectedSource else {
            errorMessage = RecorderError.noSource.localizedDescription
            return
        }
        guard source.isAvailable else {
            errorMessage = source.kind == .system ? nil
                : selectedIsInput ? RecorderError.deviceMissing(source.name).localizedDescription
                : RecorderError.appNotRunning(source.name).localizedDescription
            return
        }
        isStarting = true
        startCancelled = false
        ensurePermission(for: source) { [weak self] granted in
            guard let self else { return }
            self.isStarting = false
            if granted && !self.startCancelled { self.beginSession(source) }
            self.startCancelled = false
        }
    }

    func stopRecording(completion: (() -> Void)? = nil) {
        guard let session else {
            // Stop pressed while still waiting on a permission prompt: don't start afterwards.
            if isStarting { startCancelled = true }
            completion?()
            return
        }
        self.session = nil
        isRecording = false
        NSApp.dockTile.badgeLabel = nil
        updateMonitors()
        session.stop { [weak self] in
            if let error = session.writer.error {
                self?.errorMessage = "Some audio couldn't be saved: \(error.localizedDescription)"
            }
            self?.reloadRecordings()
            completion?()
        }
    }

    private func ensurePermission(for source: SourceOption, then proceed: @escaping (Bool) -> Void) {
        switch source.kind {
        case .input:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                proceed(true)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    DispatchQueue.main.async {
                        if !granted { self.errorMessage = Self.microphoneDeniedMessage }
                        proceed(granted)
                    }
                }
            default:
                errorMessage = Self.microphoneDeniedMessage
                proceed(false)
            }
        case .system, .app:
            switch AudioCapturePermission.status {
            case .authorized:
                proceed(true)
            case .unknown:
                AudioCapturePermission.request { _ in
                    DispatchQueue.main.async {
                        self.systemAudioAccess = AudioCapturePermission.status
                        if self.systemAudioAccess == .denied {
                            self.errorMessage = Self.systemAudioDeniedMessage
                            proceed(false)
                        } else {
                            proceed(true)
                        }
                    }
                }
            case .denied:
                systemAudioAccess = .denied
                errorMessage = Self.systemAudioDeniedMessage
                proceed(false)
            }
        }
    }

    private func beginSession(_ source: SourceOption) {
        var created: RecordingSession?
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let session = try RecordingSession(source: source, format: format, folder: folder)
            created = session
            try session.start()
            self.session = session
            activeSourceName = source.name.replacingOccurrences(of: " (default)", with: "")
            elapsed = 0
            fileSize = 0
            isRecording = true
            tickCount = 0
            NSApp.dockTile.badgeLabel = "REC"
            // The recorded source's meter now shows the recording; its monitor isn't needed.
            updateMonitors()
        } catch {
            created?.discard()
            Log.write("Start failed: \(error)")
            errorMessage = error.localizedDescription
        }
    }

    private static let microphoneDeniedMessage =
        "Earshot isn't allowed to use the microphone. Turn it on in System Settings › Privacy & Security › Microphone."
    private static let systemAudioDeniedMessage =
        "Earshot isn't allowed to record system audio. Turn it on in System Settings › Privacy & Security › Screen & System Audio Recording."

    // MARK: Monitoring

    /// The source the Computer audio meter shows: the last system/app source picked.
    var computerSource: SourceOption {
        if computerSourceID == SourceOption.system.id { return .system }
        if let app = apps.first(where: { $0.id == computerSourceID }) { return app }
        let bundleID = String(computerSourceID.dropFirst("app:".count))
        let name = UserDefaults.standard.string(forKey: Keys.computerSourceName) ?? bundleID
        return SourceOption(kind: .app(bundleID: bundleID), name: name, isAvailable: false)
    }

    var micSource: SourceOption? {
        micPickerOptions.first { $0.id == monitorMicID }
    }

    /// Inputs for the Microphone meter's picker, keeping an unplugged choice visible.
    var micPickerOptions: [SourceOption] {
        guard !monitorMicID.isEmpty, !inputs.contains(where: { $0.id == monitorMicID }) else { return inputs }
        let uid = String(monitorMicID.dropFirst("input:".count))
        let name = UserDefaults.standard.string(forKey: Keys.monitorMicName) ?? uid
        return inputs + [SourceOption(kind: .input(uid: uid), name: name, isAvailable: false)]
    }

    private var recordingComputerSource: Bool {
        guard let id = session?.sourceID else { return false }
        return !id.hasPrefix("input:")
    }

    private var recordingMicSource: Bool {
        session?.sourceID.hasPrefix("input:") ?? false
    }

    /// Starts or stops the two monitors to match the switches, the picked sources and
    /// what's being recorded. Safe to call any time.
    func updateMonitors() {
        updateComputerMonitor()
        updateMicMonitor()
        updateTicker()
    }

    private func updateComputerMonitor() {
        if recordingComputerSource {
            stopComputerMonitor()
            setComputerStatus(.recording)
            return
        }
        guard monitorComputer else {
            stopComputerMonitor()
            setComputerStatus(.off)
            return
        }
        let source = computerSource
        if let monitor = computerMonitor, monitor.sourceID == source.id { return }
        stopComputerMonitor()
        guard source.isAvailable else {
            setComputerStatus(.waiting("\(source.name) isn't running"))
            return
        }
        switch AudioCapturePermission.status {
        case .denied:
            setComputerStatus(.blocked("Not allowed to hear system audio"))
            return
        case .unknown where !askedComputerPermission:
            guard !askingComputerPermission else { return }
            askingComputerPermission = true
            setComputerStatus(.starting)
            AudioCapturePermission.request { _ in
                DispatchQueue.main.async {
                    self.askingComputerPermission = false
                    self.askedComputerPermission = true
                    self.systemAudioAccess = AudioCapturePermission.status
                    self.updateMonitors()
                }
            }
            return
        default:
            break
        }
        do {
            computerMonitor = try LevelMonitor(source: source)
            setComputerStatus(.live)
        } catch RecorderError.appHasNoAudio(_) {
            setComputerStatus(.waiting("Waiting for \(source.name) to play sound"))
        } catch {
            Log.write("Computer monitor failed: \(error)")
            setComputerStatus(.failed(error.localizedDescription))
        }
    }

    private func updateMicMonitor() {
        if recordingMicSource {
            stopMicMonitor()
            setMicStatus(.recording)
            return
        }
        guard monitorMic else {
            stopMicMonitor()
            setMicStatus(.off)
            return
        }
        guard let source = micSource else {
            stopMicMonitor()
            setMicStatus(.waiting("No microphone found"))
            return
        }
        if let monitor = micMonitor, monitor.sourceID == source.id { return }
        stopMicMonitor()
        guard source.isAvailable else {
            setMicStatus(.waiting("\(source.name) isn't connected"))
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            guard !askingMicPermission else { return }
            askingMicPermission = true
            setMicStatus(.starting)
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async {
                    self.askingMicPermission = false
                    self.updateMonitors()
                }
            }
            return
        default:
            setMicStatus(.blocked("Not allowed to use the microphone"))
            return
        }
        do {
            micMonitor = try LevelMonitor(source: source)
            setMicStatus(.live)
        } catch {
            Log.write("Mic monitor failed: \(error)")
            setMicStatus(.failed(error.localizedDescription))
        }
    }

    private func stopComputerMonitor() {
        computerMonitor?.stop()
        computerMonitor = nil
    }

    private func stopMicMonitor() {
        micMonitor?.stop()
        micMonitor = nil
    }

    private func setComputerStatus(_ status: MonitorStatus) {
        if computerStatus != status { computerStatus = status }
    }

    private func setMicStatus(_ status: MonitorStatus) {
        if micStatus != status { micStatus = status }
    }

    /// Every 2 s: restart monitors whose app quit or device vanished, and retry ones waiting
    /// for an app to start playing.
    private func monitorHousekeeping() {
        if let monitor = computerMonitor, let pid = monitor.appPID,
           NSRunningApplication(processIdentifier: pid) == nil {
            stopComputerMonitor()
            updateComputerMonitor()
        } else if computerMonitor == nil, case .waiting = computerStatus {
            updateComputerMonitor()
        }
        if let monitor = micMonitor, !inputs.contains(where: { $0.id == monitor.sourceID }) {
            stopMicMonitor()
            updateMicMonitor()
        } else if micMonitor == nil, case .waiting = micStatus {
            updateMicMonitor()
        }
        updateTicker()
    }

    // MARK: Meters

    private static let hearingThreshold: Float = 0.001 // −60 dBFS

    private func updateTicker() {
        let needed = isRecording || computerMonitor != nil || micMonitor != nil
        if needed, meterTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(timer, forMode: .common)
            meterTimer = timer
        } else if !needed, let timer = meterTimer {
            timer.invalidate()
            meterTimer = nil
            if computerLevels != [0, 0] { computerLevels = [0, 0] }
            if micLevels != [0, 0] { micLevels = [0, 0] }
            if computerHearing { computerHearing = false }
            if micHearing { micHearing = false }
        }
    }

    private func tick() {
        var recordingPeaks: [Float]?
        if let session {
            elapsed = session.writer.seconds
            recordingPeaks = session.writer.takePeaks()
            tickCount += 1
            if tickCount % 15 == 0,
               let size = (try? FileManager.default.attributesOfItem(atPath: session.url.path))?[.size] as? NSNumber {
                fileSize = size.int64Value
            }
        }
        let now = Date()

        let computerPeaks = recordingComputerSource ? recordingPeaks : computerMonitor?.takePeaks()
        let newComputerLevels = Self.meterLevels(from: computerPeaks, current: computerLevels)
        if newComputerLevels != computerLevels { computerLevels = newComputerLevels }
        if (computerPeaks?.max() ?? 0) > Self.hearingThreshold { lastComputerSound = now }
        let hearsComputer = computerPeaks != nil && now.timeIntervalSince(lastComputerSound) < 0.75
        if hearsComputer != computerHearing { computerHearing = hearsComputer }

        let micPeaks = recordingMicSource ? recordingPeaks : micMonitor?.takePeaks()
        let newMicLevels = Self.meterLevels(from: micPeaks, current: micLevels)
        if newMicLevels != micLevels { micLevels = newMicLevels }
        if (micPeaks?.max() ?? 0) > Self.hearingThreshold { lastMicSound = now }
        let hearsMic = micPeaks != nil && now.timeIntervalSince(lastMicSound) < 0.75
        if hearsMic != micHearing { micHearing = hearsMic }
    }

    /// Peak → 0…1 on a −60…0 dB scale, falling back slowly so the meter is readable.
    private static func meterLevels(from peaks: [Float]?, current: [Float]) -> [Float] {
        (0..<2).map { index in
            var target: Float = 0
            if let peaks, !peaks.isEmpty {
                let peak = peaks[min(index, peaks.count - 1)]
                target = max(0, min(1, (20 * log10(max(peak, 0.000_001)) + 60) / 60))
            }
            let previous = index < current.count ? current[index] : 0
            return max(target, previous - 0.035)
        }
    }

    // MARK: Files

    func reloadRecordings(then completion: (() -> Void)? = nil) {
        let folder = self.folder
        DispatchQueue.global(qos: .utility).async {
            let items = Self.scan(folder)
            DispatchQueue.main.async {
                guard folder == self.folder else { return }
                if items != self.recordings { self.recordings = items }
                if let playing = PreviewPlayer.shared.url, !items.contains(where: { $0.url == playing }) {
                    PreviewPlayer.shared.close()
                }
                completion?()
            }
        }
    }

    // MARK: Editing

    /// The file being written right now can't be edited yet.
    func canEdit(_ url: URL) -> Bool { session?.url != url }

    func edit(_ url: URL) {
        guard editor == nil, canEdit(url) else { return }
        PreviewPlayer.shared.close()
        do {
            let editor = try EditorModel(url: url)
            editor.onSaved = { [weak self] saved in
                self?.editor = nil
                // Show the result in the player, ready to be heard.
                self?.reloadRecordings { PreviewPlayer.shared.show(saved) }
            }
            self.editor = editor
        } catch {
            PreviewPlayer.shared.errorMessage = error.localizedDescription
        }
    }

    private static func scan(_ folder: URL) -> [RecordingItem] {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                       options: [.skipsHiddenFiles]) else { return [] }
        let audioExtensions: Set<String> = ["m4a", "wav", "caf", "aif", "aiff", "mp3"]
        return urls
            .filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                var duration: TimeInterval?
                if let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 {
                    duration = Double(file.length) / file.fileFormat.sampleRate
                }
                return RecordingItem(url: url,
                                     date: values?.creationDate ?? values?.contentModificationDate ?? .distantPast,
                                     size: Int64(values?.fileSize ?? 0),
                                     duration: duration)
            }
            .sorted { $0.date > $1.date }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "Use This Folder"
        panel.message = "Choose where Earshot saves recordings."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        UserDefaults.standard.set(url.path, forKey: Keys.folder)
        reloadRecordings()
    }

    func revealFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    func open(_ urls: [URL]) {
        urls.forEach { NSWorkspace.shared.open($0) }
    }

    func reveal(_ urls: [URL]) {
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func moveToTrash(_ urls: [URL]) {
        PreviewPlayer.shared.closeIfShowing(urls)
        for url in urls { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        reloadRecordings()
    }

    func openPrivacySettings(microphone: Bool? = nil) {
        let anchor = (microphone ?? selectedIsInput) ? "Privacy_Microphone" : "Privacy_ScreenCapture"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func appBecameActive() {
        if !isRecording { refreshSources() }
        reloadRecordings()
    }
}
