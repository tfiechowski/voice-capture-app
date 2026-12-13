import SwiftUI
import CaptureKit

@main
struct CaptureApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(SettingsKeys.appearance) private var appearance = AppearancePreference.system.rawValue
    private let deps = AppDependencies.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .tint(Theme.accent)
                .preferredColorScheme(AppearancePreference(rawValue: appearance)?.colorScheme)
                .environment(deps.router)
                .environment(deps.recorder)
                .environment(deps.playback)
                .environment(deps.library)
                .environment(\.dependencies, deps)
        }
        // `initial: true` matters: on a cold launch from a Shortcut the first value is already .active.
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                deps.router.sceneDidBecomeActive()
                deps.deliveryCoordinator.kick()      // retry eligible deliveries on foreground
                Task { await deps.library.reload(); await deps.runAutoCleanupIfEnabled() }
            case .inactive, .background:
                deps.router.sceneDidResignActive()
                if phase == .background { BackgroundTasks.scheduleRefresh(earliest: nil) }
            @unknown default: break
            }
        }
    }
}

private struct DependenciesKey: EnvironmentKey {
    // SwiftUI reads environment defaults on the main thread.
    static var defaultValue: AppDependencies { MainActor.assumeIsolated { AppDependencies.shared } }
}
extension EnvironmentValues {
    var dependencies: AppDependencies {
        get { self[DependenciesKey.self] }
        set { self[DependenciesKey.self] = newValue }
    }
}
