import UIKit
import BackgroundTasks
import CaptureKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // BGTaskScheduler handlers must be registered before launch finishes.
        BackgroundTasks.register()
        return true
    }

    /// The system relaunched (or woke) the app because background uploads finished.
    /// Touching `AppDependencies.shared` recreates the background URLSession with its stable identifier, which
    /// reattaches to the existing tasks and replays their completion callbacks into the delivery coordinator.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            AppDependencies.shared.uploader.setSystemCompletionHandler(completionHandler)
        }
    }
}

enum BackgroundTasks {
    /// Opportunistic only: iOS decides if and when this runs. Correctness never depends on it.
    @MainActor static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: AppDependencies.refreshTaskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            let work = Task { @MainActor in
                let deps = AppDependencies.shared
                await deps.deliveryCoordinator.processDue()
                refresh.setTaskCompleted(success: true)
            }
            refresh.expirationHandler = { work.cancel() }
        }
    }

    @MainActor static func scheduleRefresh(earliest: Date?) {
        let request = BGAppRefreshTaskRequest(identifier: AppDependencies.refreshTaskIdentifier)
        request.earliestBeginDate = max(earliest ?? Date(), Date().addingTimeInterval(60))
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: AppDependencies.refreshTaskIdentifier)
        try? BGTaskScheduler.shared.submit(request)   // fails harmlessly on the simulator / when disallowed
    }
}
