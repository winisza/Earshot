import AppIntents
import AppKit
import SwiftUI
import WidgetKit

// Control Center / menu bar controls for Earshot (macOS 26+).
//
// Control Center only runs actions described in the extension's Metadata.appintents.
// Xcode generates that file; this project has no Xcode, so Controls/Metadata.appintents
// is written by hand and must match the intent below (type name, module, title).

@main
struct EarshotControlsBundle: WidgetBundle {
    var body: some Widget {
        RecordPlayingControl()
    }
}

struct RecordPlayingControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "local.earshot.recorder.controls.record-playing") {
            ControlWidgetButton(action: RecordWhatsPlayingIntent()) {
                Label("Record Playing", systemImage: "record.circle")
            }
        }
        .displayName("Record What's Playing")
        .description("Records the app that's playing sound (or all system audio). Press again to stop.")
    }
}

/// Hands the press to the Earshot app, which starts or stops the recording.
struct RecordWhatsPlayingIntent: AppIntent {
    static var title: LocalizedStringResource = "Record What's Playing"

    @MainActor
    func perform() async throws -> some IntentResult {
        NSWorkspace.shared.open(URL(string: "earshot://toggle-playing")!)
        return .result()
    }
}
