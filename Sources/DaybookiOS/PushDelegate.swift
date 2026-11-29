import UIKit

/// Push from iCloud: a change from the Mac (a brief, coding work, done marks)
/// wakes Daybook to fetch it, even in the background, and a new brief is
/// announced right away (BriefNotifier). iOS doesn't wake an app the user swiped
/// away, so BriefNotifier's backup notification stays.
final class PushDelegate: NSObject, UIApplicationDelegate {
    /// Fetches what changed; set by the app once its store exists.
    @MainActor static var onChange: (() async -> Void)?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.registerForRemoteNotifications()
        return true
    }

    @MainActor
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        guard let onChange = Self.onChange else { return .noData }
        await onChange()
        return .newData
    }
}
