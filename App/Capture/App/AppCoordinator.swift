import SwiftUI
import Observation

/// Application-level router. Every entry point (buttons, App Intents, Action Button) goes through `submit(_:)`.
///
/// Routing is *state*, not events: a request is stored until the scene is active and then consumed exactly once.
/// This is what makes cold launch, warm launch and "already recording" behave the same, without delays or
/// NotificationCenter timing assumptions.
@MainActor
@Observable
final class AppCoordinator {
    enum Request: Equatable { case startRecording, writeThought }
    enum Screen: Equatable { case recording, editor }

    /// What the root view presents full screen. nil = home.
    var presented: Screen?

    private(set) var isSceneActive = false
    private var pending: Request?
    private unowned let recorder: RecordingService

    init(recorder: RecordingService) { self.recorder = recorder }

    /// Called by intents and UI. Safe to call before any scene exists.
    func submit(_ request: Request) {
        pending = request
        drain()
    }

    func sceneDidBecomeActive() { isSceneActive = true; drain() }
    func sceneDidResignActive() { isSceneActive = false }

    func dismiss() { presented = nil }

    private func drain() {
        // Audio sessions can only be activated from the foreground, so wait for the scene.
        guard isSceneActive, let request = pending else { return }
        pending = nil
        switch request {
        case .startRecording:
            presented = .recording
            // `start()` is idempotent: if a recording is already active this only shows its screen.
            Task { await recorder.start() }
        case .writeThought:
            // Never pull the user out of a live recording.
            presented = recorder.isActive ? .recording : .editor
        }
    }
}
