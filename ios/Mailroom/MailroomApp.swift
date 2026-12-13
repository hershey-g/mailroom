import SwiftUI
import UserNotifications

@main
struct MailroomApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ShellView()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            // Coming back: refresh permission state, and the badge and account status from the server.
            Task {
                await PushClient.shared.refreshPermission()
                await PushClient.shared.sync()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Attachments.cleanUp()
        _ = AppModel.shared
        PushClient.shared.appLaunched()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushClient.shared.didRegister(token: deviceToken.map { String(format: "%02x", $0) }.joined())
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        PushClient.shared.didFailToRegister(error)
    }

    // Show alerts while the app is open too. The badge in the payload applies either way.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound, .badge]
    }

    /// Tapped an alert: open that account's Mail on that message (Gmail and Outlook) or its inbox (iCloud).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let account = info["account"] as? String
        let thread = info["threadId"] as? String
        let message = info["messageId"] as? String
        let kind = info["kind"] as? String
        await MainActor.run {
            AppModel.shared.handleNotification(account: account, threadId: thread, messageId: message, kind: kind)
        }
    }
}
