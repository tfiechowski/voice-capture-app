import SwiftUI
import Foundation
import CaptureKit

/// Composition root. Long-lived services are created exactly once, here, and outlive every view.
/// `shared` exists so App Intents and the app delegate (which can run before any SwiftUI scene) can reach them.
@MainActor
final class AppDependencies {
    static let shared = AppDependencies()

    let files: FileStore
    let store: CaptureStore
    let credentials: CredentialStoring
    let uploader: BackgroundUploader
    let deliveryCoordinator: DeliveryCoordinator
    let captureService: CaptureService
    let recorder: RecordingService
    let playback = PlaybackService()
    let library: LibraryModel
    let router: AppCoordinator
    /// Non-nil if the database could not be opened. The app keeps working (in memory) and says so.
    private(set) var startupError: String?

    /// Runs auto-cleanup if the user turned it on. Safe to call often.
    func runAutoCleanupIfEnabled() async {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoCleanup) else { return }
        let n = await captureService.deleteDeliveredCaptures(olderThanDays: SettingsKeys.autoCleanupDays)
        if n > 0 { await library.reload() }
    }

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "app.capture.Capture" }
    static var refreshTaskIdentifier: String { bundleID + ".refresh" }

    private init() {
        let files = FileStore(root: (try? FileStore.defaultRoot()) ?? FileManager.default.temporaryDirectory.appendingPathComponent("Capture"))
        var problem: String?
        do { try files.prepare() } catch { problem = "Storage could not be prepared." }
        let store: CaptureStore
        do { store = try CaptureStore(url: files.databaseURL) }
        catch {
            // Never crash-loop and never overwrite: audio files stay on disk and are re-imported by the next healthy launch.
            store = try! CaptureStore(url: nil)
            problem = "The capture database could not be opened. New captures are kept as files and will be imported on the next launch."
        }
        let credentials = KeychainCredentialStore()
        let uploader = BackgroundUploader(identifier: Self.bundleID + ".uploads")
        let coordinator = DeliveryCoordinator(store: store, files: files, credentials: credentials, transport: uploader)
        let service = CaptureService(store: store, files: files, coordinator: coordinator, credentials: credentials)
        let recorder = RecordingService(service: service)

        self.files = files; self.store = store; self.credentials = credentials; self.uploader = uploader
        self.deliveryCoordinator = coordinator; self.captureService = service; self.recorder = recorder
        self.library = LibraryModel(store: store, files: files)
        self.router = AppCoordinator(recorder: recorder)
        self.startupError = problem

        let automatic = UserDefaults.standard.object(forKey: SettingsKeys.automaticDelivery) as? Bool ?? true
        Task {
            await coordinator.setAutomaticProcessing(automatic)
            await coordinator.setNextAttemptObserver { date in
                Task { @MainActor in BackgroundTasks.scheduleRefresh(earliest: date) }
            }
            // Order matters: the coordinator consumes upload events, reconciles, then processes.
            await coordinator.start()
            await self.library.reload()
        }
    }
}

/// The user's choice of light or dark mode. `.system` follows the iPhone setting.
enum AppearancePreference: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var title: String {
        switch self { case .system: "System"; case .light: "Light"; case .dark: "Dark" }
    }
    var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

enum SettingsKeys {
    static let automaticDelivery = "automaticDelivery"
    static let recordingQuality = "recordingQuality"
    static let haptics = "hapticsEnabled"
    static let autoCleanup = "autoCleanupEnabled"
    static let appearance = "appearance"
    /// Age after which delivered captures are removed when auto-cleanup is on.
    static let autoCleanupDays = 30
}
