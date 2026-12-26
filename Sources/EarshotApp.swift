import AppKit
import SwiftUI

@main
struct EarshotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = RecorderModel.shared
    @StateObject private var player = PreviewPlayer.shared

    var body: some Scene {
        Window("Earshot", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(player)
        }
        .defaultSize(width: 520, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Recording") {
                Button(model.isRecording ? "Stop Recording" : "Start Recording") {
                    model.toggleRecording()
                }
                .keyboardShortcut("r")
                .disabled(model.isStarting)

                Button("Record What's Playing") { model.recordWhatsPlaying() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.isRecording || model.isStarting)

                Divider()

                Button("Choose Save Folder…") { model.chooseFolder() }
                    .disabled(model.isRecording)
                Button("Show Recordings in Finder") { model.revealFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: RecorderModel { .shared }

    /// earshot:// links (used by the Control Center button) arrive as Apple events.
    /// Handling them here, before SwiftUI sees them, keeps SwiftUI from opening extra windows.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleURLEvent(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass),
                                                     andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: text) else { return }
        model.handle(url)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Finish writing the file before quitting mid-recording.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let editor = model.editor {
            // A save takes a few seconds at most; don't cut it off.
            if editor.isSaving { return .terminateCancel }
            if editor.hasChanges && !confirmDiscardingEdits(of: editor.name) { return .terminateCancel }
        }
        guard model.isRecording else { return .terminateNow }
        model.stopRecording { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    private func confirmDiscardingEdits(of name: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Quit without saving your edits?"
        alert.informativeText = "The changes to “\(name)” will be lost. The recording itself hasn't been changed."
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
