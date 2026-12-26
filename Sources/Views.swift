import AppKit
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        VStack(spacing: 0) {
            RecorderPanel()
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 16)
            Divider()
            RecordingsList()
        }
        .frame(minWidth: 480, idealWidth: 520, minHeight: 700, idealHeight: 780)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.appBecameActive()
        }
        .sheet(item: openEditor) { editor in
            EditorSheet(editor: editor) { model.editor = nil }
                .interactiveDismissDisabled()
        }
    }

    /// SwiftUI closes sheets when the app is asked to quit, before the app delegate can ask about
    /// unsaved edits. So it may only close an editor without changes; Cancel and Save close it
    /// through the model.
    private var openEditor: Binding<EditorModel?> {
        Binding(get: { model.editor }, set: { new in
            if let editor = model.editor, new == nil, editor.hasChanges || editor.isSaving { return }
            model.editor = new
        })
    }
}

// MARK: - Recorder

private struct RecorderPanel: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SourcePicker()

            if model.systemAudioAccess == .denied && !model.selectedIsInput {
                Notice(text: "Earshot needs permission to record system audio.",
                       button: "Open Settings") { model.openPrivacySettings() }
            }

            HStack(spacing: 18) {
                RecordButton(isRecording: model.isRecording, isBusy: model.isStarting) {
                    model.toggleRecording()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(Self.clock(model.elapsed))
                        .font(.system(size: 38, weight: .light, design: .rounded).monospacedDigit())
                        .foregroundStyle(model.isRecording ? Color.primary : Color.secondary)
                    Text(statusLine)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }

            MonitorPanel()

            HStack(spacing: 12) {
                Picker("Format", selection: $model.format) {
                    ForEach(RecordingFormat.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(model.isRecording)

                Spacer()

                Button {
                    model.chooseFolder()
                } label: {
                    Label(model.folder.lastPathComponent, systemImage: "folder")
                        .lineLimit(1)
                }
                .help("Recordings are saved to \(model.folder.path). Click to change.")
                .disabled(model.isRecording)
            }

            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var statusLine: String {
        if model.isStarting { return "Starting…" }
        if model.isRecording {
            let size = ByteCountFormatter.string(fromByteCount: model.fileSize, countStyle: .file)
            return "Recording \(model.activeSourceName) · \(size)"
        }
        return "Ready · \(model.format.shortTitle) · ⌘R to record"
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
    }
}

// MARK: - Monitoring

/// Two live meters: the computer source (follows the Source menu) and a microphone (own picker).
/// The one matching what's being recorded shows the recording's level.
private struct MonitorPanel: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MonitorSection(icon: "speaker.wave.2.fill", title: "Computer audio",
                           isOn: $model.monitorComputer, levels: model.computerLevels,
                           status: model.computerStatus, hearing: model.computerHearing,
                           openSettings: { model.openPrivacySettings(microphone: false) }) {
                Text(model.computerSource.name)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Divider()

            MonitorSection(icon: "mic.fill", title: "Microphone",
                           isOn: $model.monitorMic, levels: model.micLevels,
                           status: model.micStatus, hearing: model.micHearing,
                           openSettings: { model.openPrivacySettings(microphone: true) }) {
                Picker("Microphone", selection: $model.monitorMicID) {
                    ForEach(model.micPickerOptions) { option in
                        Text(option.isAvailable ? option.name : option.name + " (disconnected)").tag(option.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
                .disabled((model.isRecording || model.isStarting) && model.selectedIsInput)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
    }
}

private struct MonitorSection<Accessory: View>: View {
    let icon: String
    let title: String
    @Binding var isOn: Bool
    let levels: [Float]
    let status: MonitorStatus
    let hearing: Bool
    let openSettings: () -> Void
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .frame(width: 16)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                accessory()
                Spacer(minLength: 8)
                Toggle(title, isOn: $isOn)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .disabled(status == .recording)
                    .help(isOn ? "Stop monitoring \(title.lowercased())" : "Show the live level before recording")
            }
            LevelMeter(levels: levels)
                .opacity(status == .off ? 0.35 : 1)
            MonitorStatusLine(status: status, hearing: hearing, openSettings: openSettings)
        }
    }
}

private struct MonitorStatusLine: View {
    let status: MonitorStatus
    let hearing: Bool
    let openSettings: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .off:
                Text("Monitoring off").foregroundStyle(.secondary)
            case .starting:
                Text("Starting…").foregroundStyle(.secondary)
            case .live:
                if hearing {
                    Label("Earshot hears it", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Label("Silent", systemImage: "speaker.slash").foregroundStyle(.secondary)
                }
            case .recording:
                Label(hearing ? "Recording · hearing sound" : "Recording · silent", systemImage: "record.circle")
                    .foregroundStyle(.red)
            case .waiting(let message):
                Label(message, systemImage: "hourglass").foregroundStyle(.orange)
            case .blocked(let message):
                Label(message, systemImage: "lock.fill").foregroundStyle(.orange)
                Button("Open Settings", action: openSettings)
                    .controlSize(.mini)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .help(message)
            }
        }
        .font(.caption)
        .lineLimit(1)
        .frame(height: 16, alignment: .leading)
    }
}

private struct SourcePicker: View {
    @EnvironmentObject private var model: RecorderModel

    var body: some View {
        HStack(spacing: 8) {
            Picker("Source", selection: $model.selectedID) {
                SourceRow(option: .system).tag(SourceOption.system.id)
                Section("Apps") {
                    ForEach(model.pickerApps) { SourceRow(option: $0).tag($0.id) }
                }
                Section("Microphones & inputs") {
                    ForEach(model.pickerInputs) { SourceRow(option: $0).tag($0.id) }
                }
            }
            .pickerStyle(.menu)
            .disabled(model.isRecording || model.isStarting)

            Button {
                model.refreshSources()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Refresh apps and devices")
            .disabled(model.isRecording)
        }
    }
}

private struct SourceRow: View {
    let option: SourceOption

    var body: some View {
        Label {
            Text(title)
        } icon: {
            if let icon = option.icon {
                Image(nsImage: icon)
            } else {
                Image(systemName: symbol)
            }
        }
    }

    private var title: String {
        if !option.isAvailable {
            if case .input = option.kind { return option.name + " (disconnected)" }
            return option.name + " (not running)"
        }
        return option.isPlaying ? option.name + "  ·  playing" : option.name
    }

    private var symbol: String {
        switch option.kind {
        case .system: return "speaker.wave.2.fill"
        case .app: return "app.dashed"
        case .input: return "mic.fill"
        }
    }
}

private struct RecordButton: View {
    let isRecording: Bool
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color(nsColor: .controlBackgroundColor))
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                Circle()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                if isRecording {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.red)
                        .frame(width: 24, height: 24)
                } else {
                    Circle()
                        .fill(Color.red.gradient)
                        .frame(width: 36, height: 36)
                }
            }
            .frame(width: 66, height: 66)
            .contentShape(Circle())
            .opacity(isBusy ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help(isRecording ? "Stop recording (⌘R)" : "Start recording (⌘R)")
        .accessibilityLabel(isRecording ? "Stop recording" : "Start recording")
    }
}

private struct LevelMeter: View {
    let levels: [Float]

    private static let gradient = Gradient(stops: [
        .init(color: .green, location: 0),
        .init(color: .green, location: 0.7),
        .init(color: .yellow, location: 0.88),
        .init(color: .red, location: 1),
    ])

    var body: some View {
        VStack(spacing: 6) {
            ForEach(0..<2, id: \.self) { index in
                HStack(spacing: 8) {
                    Text(index == 0 ? "L" : "R")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.08))
                            LinearGradient(gradient: Self.gradient, startPoint: .leading, endPoint: .trailing)
                                .mask(alignment: .leading) {
                                    Capsule().frame(width: geometry.size.width * CGFloat(level(index)))
                                }
                        }
                    }
                    .frame(height: 8)
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func level(_ index: Int) -> Float {
        index < levels.count ? levels[index] : 0
    }
}

private struct Notice: View {
    let text: String
    let button: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.fill").foregroundStyle(.orange)
            Text(text).font(.callout)
            Spacer()
            Button(button, action: action)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }
}

// MARK: - Recordings

private struct RecordingsList: View {
    @EnvironmentObject private var model: RecorderModel
    @State private var selection = Set<URL>()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Recordings").font(.headline)
                Spacer()
                Button {
                    model.revealFolder()
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            if model.recordings.isEmpty {
                ContentUnavailableView("No recordings yet", systemImage: "waveform",
                                       description: Text("Pick a source, then press the red button or ⌘R."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.recordings, selection: $selection) { item in
                    RecordingRow(item: item)
                        .onDrag { NSItemProvider(contentsOf: item.url) ?? NSItemProvider() }
                }
                .contextMenu(forSelectionType: URL.self) { urls in
                    if !urls.isEmpty {
                        if urls.count == 1, let url = urls.first {
                            Button(player.isCurrent(url) && player.isPlaying ? "Pause" : "Play") { player.play(url) }
                            Button("Edit…") { model.edit(url) }
                                .disabled(!model.canEdit(url))
                            Divider()
                        }
                        Button("Open in Default App") { model.open(Array(urls)) }
                        Button("Show in Finder") { model.reveal(Array(urls)) }
                        Divider()
                        Button("Move to Trash") { model.moveToTrash(Array(urls)) }
                    }
                } primaryAction: { urls in
                    // Double-click previews in Earshot.
                    if let url = urls.first { player.play(url) }
                }
                .onDeleteCommand { model.moveToTrash(Array(selection)) }
            }

            if let message = player.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }

            if player.url != nil {
                Divider()
                PlayerBar()
            }
        }
    }

    @EnvironmentObject private var player: PreviewPlayer
}

private struct RecordingRow: View {
    let item: RecordingItem
    @EnvironmentObject private var model: RecorderModel
    @EnvironmentObject private var player: PreviewPlayer

    private var isCurrent: Bool { player.isCurrent(item.url) }
    private var isPlaying: Bool { isCurrent && player.isPlaying }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                player.play(item.url)
            } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                    .contentShape(Circle())
            }
            .buttonStyle(.borderless)
            .help(isPlaying ? "Pause" : "Preview")
            .accessibilityLabel(isPlaying ? "Pause \(item.name)" : "Play \(item.name)")

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let duration = item.duration {
                Text(Self.duration(duration))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button {
                model.edit(item.url)
            } label: {
                Image(systemName: "scissors")
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!model.canEdit(item.url))
            .help("Edit: cut parts out, trim, fade")
            .accessibilityLabel("Edit \(item.name)")
        }
        .padding(.vertical, 2)
        .help(item.url.path)
    }

    private var detail: String {
        let size = ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file)
        return "\(item.date.formatted(date: .abbreviated, time: .shortened)) · \(size) · \(item.url.pathExtension.uppercased())"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
