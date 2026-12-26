import AppKit
import AVFoundation
import SwiftUI

// MARK: - State of the editor

/// One open recording being edited. Nothing is written until `save`.
final class EditorModel: ObservableObject, Identifiable {
    let url: URL
    let sampleRate: Double
    let sourceLength: Int64

    @Published private(set) var edit: AudioEdit
    @Published private(set) var selection: Range<Int64>?
    @Published private(set) var playhead: Int64 = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var peaks: SourcePeaks?
    @Published private(set) var peaksFailed = false
    /// The part of the edited recording on screen, in frames.
    @Published private(set) var visibleStart: Double = 0
    @Published private(set) var visibleLength: Double
    @Published private(set) var isSaving = false
    @Published private(set) var saveProgress = 0.0
    @Published var errorMessage: String?

    /// Called with the new file after saving.
    var onSaved: ((URL) -> Void)?

    private struct Snapshot {
        let edit: AudioEdit
        let selection: Range<Int64>?
        let playhead: Int64
    }

    @Published private var undoStack: [Snapshot] = []
    @Published private var redoStack: [Snapshot] = []
    private let player = EditPlayer()
    private var timer: Timer?
    private var playedSelection: Range<Int64>?

    init(url: URL) throws {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0 else {
            throw EditError.cantRead(url.lastPathComponent)
        }
        self.url = url
        sampleRate = file.processingFormat.sampleRate
        sourceLength = file.length
        edit = AudioEdit(length: file.length)
        visibleLength = Double(file.length)

        player.onFinish = { [weak self] in
            guard let self else { return }
            let restart = self.playedSelection?.lowerBound ?? 0
            self.stopPlayback()
            self.playhead = restart
        }
        player.onInterruption = { [weak self] in self?.stopPlayback() }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let peaks = SourcePeaks(url: url)
            DispatchQueue.main.async {
                self?.peaks = peaks
                self?.peaksFailed = peaks == nil
            }
        }
    }

    deinit { timer?.invalidate() }

    var name: String { url.deletingPathExtension().lastPathComponent }
    var length: Int64 { edit.length }
    var hasChanges: Bool { edit != AudioEdit(length: sourceLength) }
    var canUndo: Bool { !undoStack.isEmpty && !isSaving }
    var canRedo: Bool { !redoStack.isEmpty && !isSaving }

    /// Something is selected, but not everything.
    var canCut: Bool {
        guard let selection, !isSaving else { return false }
        return Int64(selection.count) < length
    }

    func seconds(_ frames: Int64) -> TimeInterval { Double(frames) / sampleRate }

    // MARK: Editing

    func cutSelection() {
        guard canCut, let selection else { return }
        change {
            edit.remove(selection)
            self.selection = nil
            playhead = selection.lowerBound
        }
    }

    func keepSelection() {
        guard canCut, let selection else { return }
        change {
            edit.keep(selection)
            self.selection = nil
            playhead = 0
        }
        showAll()
    }

    func setFadeIn(_ seconds: Double) { change { edit.fadeIn = Int64(seconds * sampleRate) } }
    func setFadeOut(_ seconds: Double) { change { edit.fadeOut = Int64(seconds * sampleRate) } }

    func undo() { restore(from: \.undoStack, savingTo: \.redoStack) }
    func redo() { restore(from: \.redoStack, savingTo: \.undoStack) }

    private var snapshot: Snapshot { Snapshot(edit: edit, selection: selection, playhead: playhead) }

    private func change(_ body: () -> Void) {
        guard !isSaving else { return }
        stopPlayback()
        let before = snapshot
        let showedAll = showsAll
        body()
        guard edit != before.edit else { return }
        undoStack.append(before)
        redoStack = []
        errorMessage = nil
        fitView(showAll: showedAll)
    }

    private func restore(from source: ReferenceWritableKeyPath<EditorModel, [Snapshot]>,
                         savingTo target: ReferenceWritableKeyPath<EditorModel, [Snapshot]>) {
        guard !isSaving, let snapshot = self[keyPath: source].popLast() else { return }
        stopPlayback()
        self[keyPath: target].append(self.snapshot)
        let showedAll = showsAll
        edit = snapshot.edit
        selection = snapshot.selection
        playhead = snapshot.playhead
        fitView(showAll: showedAll)
    }

    // MARK: Selection

    func select(_ from: Int64, _ to: Int64) {
        let low = max(0, min(from, to)), high = min(length, max(from, to))
        // Anything under a millisecond is a slip of the mouse.
        selection = Double(high - low) >= sampleRate / 1000 ? low..<high : nil
        if let selection, !isPlaying { playhead = selection.lowerBound }
    }

    func clearSelection() { selection = nil }

    /// Marks the selection's start or end at the playhead, for choosing by ear while it plays.
    func markStart() {
        let end = selection.map { $0.upperBound > playhead ? $0.upperBound : length } ?? length
        mark(playhead, end)
    }

    func markEnd() {
        let start = selection.map { $0.lowerBound < playhead ? $0.lowerBound : 0 } ?? 0
        mark(start, playhead)
    }

    private func mark(_ from: Int64, _ to: Int64) {
        let position = playhead
        select(from, to)
        playhead = position
    }

    // MARK: Playback

    func togglePlayback() { isPlaying ? stopPlayback() : play() }

    /// Plays the selection if there is one, otherwise from the playhead to the end.
    private func play() {
        guard !isSaving else { return }
        var from = playhead
        var to = length
        if let selection {
            if !selection.contains(from) { from = selection.lowerBound }
            to = selection.upperBound
        } else if from >= length - Int64(sampleRate * 0.05) {
            from = 0
        }
        guard from < to else { return }
        do {
            try player.play(url: url, edit: edit, range: from..<to)
        } catch {
            Log.write("Edit playback failed: \(error)")
            errorMessage = "Couldn't play the edit: \(error.localizedDescription)"
            return
        }
        playedSelection = selection
        playhead = from
        isPlaying = true
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in self?.followPlayback() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stopPlayback() {
        guard isPlaying else { return }
        if let position = player.position { playhead = position }
        timer?.invalidate()
        timer = nil
        player.stop()
        isPlaying = false
    }

    func seek(to frame: Int64) {
        let wasPlaying = isPlaying
        stopPlayback()
        playhead = max(0, min(length, frame))
        if wasPlaying { play() }
    }

    private func followPlayback() {
        guard let position = player.position else { return }
        playhead = position
        // Turn the page when the playhead leaves the visible part.
        if !showsAll, Double(position) > visibleStart + visibleLength || Double(position) < visibleStart {
            visibleStart = Double(position)
            clampView()
        }
    }

    // MARK: Zoom

    var showsAll: Bool { visibleLength >= Double(length) - 1 }
    private var shortestView: Double { min(Double(length), sampleRate * 0.5) }
    var canZoomIn: Bool { visibleLength > shortestView + 1 }

    func showAll() {
        visibleStart = 0
        visibleLength = Double(length)
    }

    /// Zooms around `center`, or around the selection or playhead.
    func zoom(by factor: Double, around center: Double? = nil) {
        let middle = visibleStart + visibleLength / 2
        let visible = visibleStart...(visibleStart + visibleLength)
        var anchor = center ?? middle
        if center == nil {
            let target = selection.map { Double($0.lowerBound + $0.upperBound) / 2 } ?? Double(playhead)
            // Bring the point of interest to the middle; if it's off screen, stay where we are.
            if visible.contains(target) { visibleStart += target - middle; anchor = target }
        }
        let share = (anchor - visibleStart) / visibleLength
        visibleLength = max(shortestView, min(Double(length), visibleLength / factor))
        visibleStart = anchor - share * visibleLength
        clampView()
    }

    func scroll(to start: Double) {
        visibleStart = start
        clampView()
    }

    private func fitView(showAll all: Bool) {
        if all { showAll() } else { clampView() }
    }

    private func clampView() {
        visibleLength = max(min(Double(length), shortestView), min(visibleLength, Double(length)))
        visibleStart = max(0, min(visibleStart, Double(length) - visibleLength))
    }

    // MARK: Saving

    func save(_ destination: EditSaver.Destination) {
        guard !isSaving, hasChanges else { return }
        stopPlayback()
        isSaving = true
        saveProgress = 0
        errorMessage = nil
        let url = self.url, edit = self.edit
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result {
                try EditSaver.save(source: url, edit: edit, destination: destination, progress: { value in
                    DispatchQueue.main.async { self.saveProgress = value }
                })
            }
            DispatchQueue.main.async {
                self.isSaving = false
                switch result {
                case .success(let saved):
                    Log.write("Saved edit of \(url.lastPathComponent) as \(saved.lastPathComponent)")
                    self.onSaved?(saved)
                case .failure(let error):
                    Log.write("Saving edit failed: \(error)")
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Editor sheet

struct EditorSheet: View {
    @ObservedObject var editor: EditorModel
    let close: () -> Void
    @State private var confirmingDiscard = false

    private static let fadeChoices: [Double] = [0, 0.5, 1, 2, 3, 5, 10]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(editor.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 12)
                Text("\(Self.time(editor.seconds(editor.playhead))) / \(Self.time(editor.seconds(editor.length)))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 6) {
                WaveformEditor(editor: editor)
                    .frame(height: 180)
                ViewScroller(editor: editor)
                    .frame(height: 8)
                    .opacity(editor.showsAll ? 0 : 1)
            }

            HStack(spacing: 12) {
                Button {
                    editor.togglePlayback()
                } label: {
                    Image(systemName: editor.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 18))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(editor.selection == nil ? "Play or pause (Space)" : "Play the selection (Space)")
                .accessibilityLabel(editor.isPlaying ? "Pause" : "Play")

                Text(selectionText)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Group {
                    Button { editor.zoom(by: 0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                        .keyboardShortcut("-")
                        .disabled(editor.showsAll)
                        .help("Zoom out (⌘−)")
                        .accessibilityLabel("Zoom out")
                    Button { editor.zoom(by: 2) } label: { Image(systemName: "plus.magnifyingglass") }
                        .keyboardShortcut("=")
                        .disabled(!editor.canZoomIn)
                        .help("Zoom in for precise cuts (⌘+), or pinch on the waveform")
                        .accessibilityLabel("Zoom in")
                    Button("Show All") { editor.showAll() }
                        .keyboardShortcut("0")
                        .disabled(editor.showsAll)
                        .help("Show the whole recording (⌘0)")
                }
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Button { editor.cutSelection() } label: { Label("Cut Selection", systemImage: "scissors") }
                    .disabled(!editor.canCut)
                    .help("Remove the selected part (Delete)")
                Button { editor.keepSelection() } label: { Label("Keep Only Selection", systemImage: "crop") }
                    .keyboardShortcut("k")
                    .disabled(!editor.canCut)
                    .help("Remove everything except the selected part (⌘K)")

                Spacer(minLength: 8)

                Button("Mark Start") { editor.markStart() }
                    .help("Start the selection at the playhead, also while playing (I)")
                Button("Mark End") { editor.markEnd() }
                    .help("End the selection at the playhead, also while playing (O)")
            }

            HStack(spacing: 14) {
                fadePicker("Fade in", frames: editor.edit.fadeIn, set: editor.setFadeIn)
                fadePicker("Fade out", frames: editor.edit.fadeOut, set: editor.setFadeOut)

                Spacer(minLength: 8)

                Button { editor.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                    .keyboardShortcut("z")
                    .disabled(!editor.canUndo)
                    .help("Undo (⌘Z)")
                    .accessibilityLabel("Undo")
                Button { editor.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!editor.canRedo)
                    .help("Redo (⇧⌘Z)")
                    .accessibilityLabel("Redo")
            }

            if let message = editor.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack(spacing: 8) {
                if editor.isSaving {
                    ProgressView(value: editor.saveProgress).frame(width: 140)
                    Text("Saving…").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(lengthText)
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) {
                    if editor.hasChanges { confirmingDiscard = true } else { close() }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(editor.isSaving)
                Button("Replace Original") { editor.save(.replaceOriginal) }
                    .disabled(!editor.hasChanges || editor.isSaving)
                    .help("Save under the same name. The original goes to the Trash.")
                Button("Save as Copy") { editor.save(.copy) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!editor.hasChanges || editor.isSaving)
                    .help("Save a new recording and keep the original")
            }
        }
        .padding(20)
        .frame(width: 720)
        .confirmationDialog("Discard your edits?", isPresented: $confirmingDiscard) {
            Button("Discard Edits", role: .destructive, action: close)
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("The recording itself hasn't been changed.")
        }
        .onDisappear { editor.stopPlayback() }
    }

    private var selectionText: String {
        guard let selection = editor.selection else { return "Drag across the waveform to select a part" }
        let from = editor.seconds(selection.lowerBound), to = editor.seconds(selection.upperBound)
        return "Selected \(Self.time(from)) – \(Self.time(to))  (\(String(format: "%.2f", to - from)) s)"
    }

    private var lengthText: String {
        let now = Self.time(editor.seconds(editor.length))
        guard editor.length != editor.sourceLength else { return "Length \(now)" }
        return "Length \(now), was \(Self.time(editor.seconds(editor.sourceLength)))"
    }

    private func fadePicker(_ title: String, frames: Int64, set: @escaping (Double) -> Void) -> some View {
        Picker(title, selection: Binding(get: { Double(frames) / editor.sampleRate }, set: set)) {
            ForEach(Self.fadeChoices, id: \.self) { seconds in
                Text(seconds == 0 ? "Off" : "\(seconds.formatted()) s").tag(seconds)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
        .disabled(editor.isSaving)
    }

    /// 1:02.35
    static func time(_ seconds: TimeInterval) -> String {
        let hundredths = Int((max(0, seconds) * 100).rounded())
        let total = hundredths / 100
        let tail = String(format: "%02d.%02d", total % 60, hundredths % 100)
        return total >= 3600
            ? String(format: "%d:%02d:", total / 3600, (total / 60) % 60) + tail
            : "\(total / 60):" + tail
    }
}

/// Scroll bar under the waveform while zoomed in.
private struct ViewScroller: View {
    @ObservedObject var editor: EditorModel
    @State private var dragStart: Double?

    var body: some View {
        GeometryReader { geometry in
            let total = max(1, Double(editor.length))
            let width = geometry.size.width
            let thumb = max(24, width * editor.visibleLength / total)
            let room = max(1, total - editor.visibleLength)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(Color.primary.opacity(0.35))
                    .frame(width: thumb)
                    .offset(x: (width - thumb) * editor.visibleStart / room)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { value in
                        let start = dragStart ?? editor.visibleStart
                        dragStart = start
                        editor.scroll(to: start + value.translation.width / max(1, width - thumb) * room)
                    }.onEnded { _ in dragStart = nil })
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Waveform

private struct WaveformEditor: NSViewRepresentable {
    @ObservedObject var editor: EditorModel

    func makeNSView(context: Context) -> WaveformEditorView { WaveformEditorView(editor: editor) }

    func updateNSView(_ view: WaveformEditorView, context: Context) {
        view.needsDisplay = true
        view.updateCursors()
    }
}

/// Draws the edited recording and handles selecting, seeking, scrolling and zooming.
final class WaveformEditorView: NSView {
    private let editor: EditorModel
    private static let rulerHeight: CGFloat = 20
    private static let edgeReach: CGFloat = 6

    private enum Drag {
        case selecting(anchor: Int64)
        case pending(anchor: Int64, x: CGFloat)
    }

    private var drag: Drag?
    private var cursorSelection: Range<CGFloat>?
    private var keyMonitor: Any?

    init(editor: EditorModel) {
        self.editor = editor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Waveform. Drag to select a part, click to move the playhead.")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Let ⌘Q reach the app delegate, which asks about unsaved edits.
        window?.preventsApplicationTerminationWhenModal = false
        removeKeyMonitor()
        guard window != nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, self.window?.attachedSheet == nil,
                  self.handleKey(event) else { return event }
            return nil
        }
    }

    deinit { removeKeyMonitor() }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: Keys

    /// The editor's plain keys. (Combinations with ⌘ are on the buttons.) They're handled here
    /// because SwiftUI's shortcuts missed Delete and mixed up the arrows with and without Shift.
    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty || modifiers == .shift, event.keyCode == 123 || event.keyCode == 124 {
            // ← / →: 1 second, with Shift a tenth
            let seconds = (event.keyCode == 123 ? -1 : 1) * (modifiers == .shift ? 0.1 : 1)
            editor.seek(to: editor.playhead + Int64(seconds * editor.sampleRate))
            return true
        }
        guard modifiers.isEmpty else { return false }
        switch event.keyCode {
        case 51, 117: // Delete, Forward Delete
            if editor.canCut { editor.cutSelection() } else { NSSound.beep() }
            return true
        case 49: // Space
            if !event.isARepeat { editor.togglePlayback() }
            return true
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "i": editor.markStart()
            case "o": editor.markEnd()
            default: return false
            }
            return true
        }
    }

    // MARK: Positions

    private var framesPerPoint: Double { editor.visibleLength / Double(max(bounds.width, 1)) }

    private func frame(at x: CGFloat) -> Int64 {
        let value = editor.visibleStart + Double(x) * framesPerPoint
        return max(0, min(editor.length, Int64(value.rounded())))
    }

    private func x(of frame: Int64) -> CGFloat {
        CGFloat((Double(frame) - editor.visibleStart) / framesPerPoint)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        bounds.fill()

        let area = NSRect(x: 0, y: Self.rulerHeight, width: bounds.width, height: bounds.height - Self.rulerHeight)
        drawRuler()

        let selected = editor.selection.map { x(of: $0.lowerBound)..<x(of: $0.upperBound) }
        if let selected {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSRect(x: selected.lowerBound, y: 0, width: max(1, selected.upperBound - selected.lowerBound),
                   height: bounds.height).fill()
        }

        if let peaks = editor.peaks {
            drawWaveform(peaks, in: area.insetBy(dx: 0, dy: 8), selected: selected)
        } else {
            let text = editor.peaksFailed ? "Couldn't read the waveform" : "Reading the waveform…"
            let string = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.secondaryLabelColor])
            let size = string.size()
            string.draw(at: NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
        }

        // Where parts were cut out
        NSColor.systemOrange.withAlphaComponent(0.8).setFill()
        for join in editor.edit.joins {
            let position = x(of: join)
            guard position > -1, position < bounds.width + 1 else { continue }
            var y = area.minY
            while y < area.maxY {
                NSRect(x: position - 0.5, y: y, width: 1, height: 4).fill()
                y += 7
            }
        }

        if let selected {
            NSColor.controlAccentColor.setFill()
            for edge in [selected.lowerBound, selected.upperBound] {
                NSRect(x: edge - 1, y: 0, width: 2, height: bounds.height).fill()
            }
        }

        let playhead = max(1, min(bounds.width - 1, x(of: editor.playhead)))
        if Double(editor.playhead) >= editor.visibleStart - framesPerPoint,
           Double(editor.playhead) <= editor.visibleStart + editor.visibleLength + framesPerPoint {
            NSColor.systemRed.setFill()
            NSRect(x: playhead - 0.75, y: 0, width: 1.5, height: bounds.height).fill()
            let head = NSBezierPath()
            head.move(to: NSPoint(x: playhead - 5, y: 0))
            head.line(to: NSPoint(x: playhead + 5, y: 0))
            head.line(to: NSPoint(x: playhead, y: 7))
            head.close()
            head.fill()
        }
    }

    private func drawWaveform(_ peaks: SourcePeaks, in area: NSRect, selected: Range<CGFloat>?) {
        let normal = NSColor.labelColor.withAlphaComponent(0.55)
        let highlighted = NSColor.controlAccentColor
        let length = editor.length
        let edit = editor.edit
        let hasFades = edit.fadeIn > 0 || edit.fadeOut > 0
        for column in 0..<Int(bounds.width.rounded(.up)) {
            let from = frame(at: CGFloat(column))
            let to = max(from + 1, frame(at: CGFloat(column + 1)))
            guard from < length else { break }
            var level = edit.sourceRanges(in: from..<to).map(peaks.peak(in:)).max() ?? 0
            if hasFades { level *= edit.fadeGain(at: (from + to) / 2, length: length) }
            // Same scale as the player's waveform, so quiet parts stay visible.
            let height = max(1, CGFloat(sqrt(min(1, level / peaks.loudest))) * area.height)
            let middle = CGFloat(column) + 0.5
            (selected?.contains(middle) == true ? highlighted : normal).setFill()
            NSRect(x: CGFloat(column), y: area.midY - height / 2, width: 1, height: height).fill()
        }
    }

    private func drawRuler() {
        let visibleSeconds = editor.visibleLength / editor.sampleRate
        let steps: [Double] = [0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
        let pointsPerSecond = Double(bounds.width) / max(visibleSeconds, 0.001)
        let step = steps.first { $0 * pointsPerSecond >= 70 } ?? 7200
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        let start = editor.visibleStart / editor.sampleRate
        var tick = (start / step).rounded(.up)
        while tick * step <= start + visibleSeconds {
            let seconds = tick * step
            let position = CGFloat((seconds - start) * pointsPerSecond)
            NSColor.separatorColor.setFill()
            NSRect(x: position, y: 0, width: 1, height: Self.rulerHeight - 2).fill()
            let label = step < 1 ? EditorSheet.time(seconds) : PlayerBar.time(seconds.rounded())
            NSAttributedString(string: label, attributes: attributes).draw(at: NSPoint(x: position + 4, y: 3))
            tick += 1
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        guard !editor.isSaving else { return }
        let point = convert(event.locationInWindow, from: nil)
        let position = frame(at: point.x)
        if let selection = editor.selection {
            // Grab an edge to adjust it, or Shift-click to extend.
            let toStart = abs(point.x - x(of: selection.lowerBound)), toEnd = abs(point.x - x(of: selection.upperBound))
            if min(toStart, toEnd) <= Self.edgeReach {
                drag = .selecting(anchor: toStart < toEnd ? selection.upperBound : selection.lowerBound)
                return
            }
            if event.modifierFlags.contains(.shift) {
                let anchor = toStart < toEnd ? selection.upperBound : selection.lowerBound
                drag = .selecting(anchor: anchor)
                editor.select(anchor, position)
                return
            }
        } else if event.modifierFlags.contains(.shift) {
            let anchor = editor.playhead
            drag = .selecting(anchor: anchor)
            editor.select(anchor, position)
            return
        }
        drag = .pending(anchor: position, x: point.x)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if case .pending(let anchor, let start) = drag, abs(point.x - start) > 3 {
            drag = .selecting(anchor: anchor)
        }
        guard case .selecting(let anchor) = drag else { return }
        // Dragging past the edge scrolls when zoomed in.
        if point.x < 0 || point.x > bounds.width {
            let overshoot = point.x < 0 ? point.x : point.x - bounds.width
            editor.scroll(to: editor.visibleStart + Double(overshoot) * framesPerPoint)
        }
        editor.select(anchor, frame(at: max(0, min(bounds.width, point.x))))
    }

    override func mouseUp(with event: NSEvent) {
        if case .pending(let position, _) = drag {
            editor.clearSelection()
            editor.seek(to: position)
        }
        drag = nil
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            editor.zoom(by: exp(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)),
                        around: Double(frame(at: point.x)))
            return
        }
        // A plain mouse wheel only turns vertically, so let it scroll sideways too.
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX
            : (event.scrollingDeltaX != 0 ? event.scrollingDeltaX : event.scrollingDeltaY) * 20
        guard delta != 0 else { return }
        editor.scroll(to: editor.visibleStart - Double(delta) * framesPerPoint)
    }

    override func magnify(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        editor.zoom(by: max(0.2, 1 + Double(event.magnification)), around: Double(frame(at: point.x)))
    }

    // MARK: Cursor

    /// Resize arrows over the selection's edges.
    func updateCursors() {
        let selected = editor.selection.map { x(of: $0.lowerBound)..<x(of: $0.upperBound) }
        guard selected != cursorSelection else { return }
        cursorSelection = selected
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        guard let selected = cursorSelection else { return }
        for edge in [selected.lowerBound, selected.upperBound] {
            let rect = NSRect(x: edge - Self.edgeReach, y: 0, width: Self.edgeReach * 2, height: bounds.height)
            let visible = rect.intersection(bounds)
            if !visible.isEmpty { addCursorRect(visible, cursor: .resizeLeftRight) }
        }
    }
}
