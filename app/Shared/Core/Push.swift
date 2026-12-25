import Foundation
#if os(iOS)
import UIKit
import UserNotifications
#endif

/// Notifications from Intelligram (intelligram/docs/APP_INTEGRATION.md, "Notifications"): when a model call
/// finishes while the app is away, the server sends "your reply is ready" to the devices registered
/// for the account. Tapping it opens the board and chat it belongs to, which carries on from the
/// stored reply.
///
/// iPhone and iPad only. The Mac app is signed ad hoc for development and with Developer ID for
/// release, and neither can carry the push entitlement without a provisioning profile; there the
/// work is picked up when the app is opened or comes to the front.
@MainActor
final class Push: NSObject {
    static let shared = Push()

    #if os(iOS)
    private let d = UserDefaults.standard
    private var asked = false

    /// This install's APNs device token (hex), once Apple has given one.
    var token: String? { d.string(forKey: "apnsDeviceToken") }

    /// At launch: take the notification callbacks, and register again (tokens change).
    func launch() {
        UNUserNotificationCenter.current().delegate = self
        register()
    }

    /// Asks Apple for the device token, which then goes to Intelligram. Shows nothing. Signed in only.
    func register() {
        guard AIProxy.shared.signedIn else { return }
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// The first message sent with Intelligram: ask whether notifications may be shown (the system asks once).
    func askOnce() {
        guard !asked else { return }
        asked = true
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            register()
        }
    }

    func registered(_ deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        d.set(hex, forKey: "apnsDeviceToken")
        Task { await AIProxy.shared.registerDevice(token: hex) }
    }

    /// `aiproxy.ref` of a notification: what the request belonged to.
    nonisolated static func reference(_ userInfo: [AnyHashable: Any]) -> String? {
        (userInfo["aiproxy"] as? [String: Any])?["ref"] as? String
    }
    #else
    var token: String? { nil }
    func register() {}
    func askOnce() {}
    #endif
}

#if os(iOS)
extension Push: UNUserNotificationCenterDelegate {
    /// In the foreground: not shown when the chat it is about is on screen and working.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let reference = Self.reference(notification.request.content.userInfo)
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            let attached = reference.map { AppRouter.shared.attached(reference: $0) } ?? false
            done(attached ? [] : [.banner, .list, .sound])
        }
    }

    /// Tapped: open the board and chat, and carry on.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let reference = Self.reference(response.notification.request.content.userInfo)
        nonisolated(unsafe) let done = completionHandler
        Task { @MainActor in
            if let reference { AppRouter.shared.open(reference: reference) }
            done()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        Push.shared.launch()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Push.shared.registered(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    /// Delivered in the background: nothing heavy here. The reply stays on the server and is read
    /// when the chat is opened (its tool calls need the board on screen anyway).
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        .noData
    }
}
#endif
