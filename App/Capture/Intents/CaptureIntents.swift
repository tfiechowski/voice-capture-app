import AppIntents
import CaptureKit

/// Errors shown by Shortcuts when an intent fails.
enum CaptureIntentError: Error, CustomLocalizedStringResourceConvertible {
    case emptyText, saveFailed
    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .emptyText: "There was no text to save."
        case .saveFailed: "Capture could not save the note."
        }
    }
}

struct RecordVoiceNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Record Voice Note"
    static let description = IntentDescription("Opens Capture and starts recording immediately.")
    /// Foreground execution: the microphone can only be started while the app is active.
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        // Routing is state in AppCoordinator, consumed once the scene is active. Works for cold launch,
        // warm launch and an already-active recording (start is idempotent).
        AppDependencies.shared.router.submit(.startRecording)
        return .result()
    }
}

struct WriteThoughtIntent: AppIntent {
    static let title: LocalizedStringResource = "Write Thought"
    static let description = IntentDescription("Opens Capture with the keyboard ready.")
    static let openAppWhenRun = true

    @MainActor func perform() async throws -> some IntentResult {
        AppDependencies.shared.router.submit(.writeThought)
        return .result()
    }
}

struct SaveTextNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Text Note"
    static let description = IntentDescription("Saves text to Capture and queues it for delivery, without opening the app.")
    static let openAppWhenRun = false

    @Parameter(title: "Text", requestValueDialog: "What would you like to capture?")
    var text: String

    static var parameterSummary: some ParameterSummary { Summary("Save \(\.$text) to Capture") }

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            try await AppDependencies.shared.captureService.saveText(text)
            return .result(dialog: "Saved. It will be delivered to your destinations.")
        } catch CaptureError.emptyText {
            throw CaptureIntentError.emptyText
        } catch {
            throw CaptureIntentError.saveFailed
        }
    }
}

struct SyncPendingNotesIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Pending Notes"
    static let description = IntentDescription("Asks Capture to deliver anything that is waiting.")
    static let openAppWhenRun = false

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<Int> {
        let result = await AppDependencies.shared.captureService.syncPending()
        // "Started" is not "delivered": uploads continue in the background and may still fail or retry.
        let message: LocalizedStringResource = result.pendingBefore == 0
            ? "Nothing is waiting to be delivered."
            : "Started \(result.started) of \(result.pendingBefore) waiting deliveries. They finish in the background."
        return .result(value: result.started, dialog: IntentDialog(message))
    }
}

struct CaptureShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RecordVoiceNoteIntent(),
                    phrases: ["Record a voice note in \(.applicationName)", "Start recording with \(.applicationName)"],
                    shortTitle: "Record Voice Note", systemImageName: "mic.fill")
        AppShortcut(intent: WriteThoughtIntent(),
                    phrases: ["Write a thought in \(.applicationName)", "New note in \(.applicationName)"],
                    shortTitle: "Write Thought", systemImageName: "square.and.pencil")
        AppShortcut(intent: SaveTextNoteIntent(),
                    phrases: ["Save a note to \(.applicationName)"],
                    shortTitle: "Save Text Note", systemImageName: "text.badge.plus")
        AppShortcut(intent: SyncPendingNotesIntent(),
                    phrases: ["Sync \(.applicationName)"],
                    shortTitle: "Sync Pending Notes", systemImageName: "arrow.triangle.2.circlepath")
    }
}
