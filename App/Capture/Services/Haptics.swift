import UIKit

@MainActor
enum Haptics {
    private static var enabled: Bool { UserDefaults.standard.object(forKey: SettingsKeys.haptics) as? Bool ?? true }
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .medium) {
        guard enabled else { return }
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
    static func notify(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(type)
    }
}
