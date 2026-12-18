import CloudKit
import SwiftUI
import UIKit
import UserNotifications

@main
struct BondTouchBeyondApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// The app's model is owned by the app delegate, not a view: iOS can launch the app in
    /// the background for a partner's push (or a bracelet event) without ever showing a
    /// screen, and the touch must still reach the bracelet.
    private var model: AppModel { appDelegate.model }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(model.store)
                .environmentObject(model.heart)
                .environmentObject(model.recovery)
                .environmentObject(model.together)
                .environmentObject(model.battery)
                .onOpenURL { url in
                    // A meaning tapped on the widget (iOS 16; iOS 17 sends without opening the app).
                    if let request = WidgetShared.sendRequest(from: url) { Task { await model.sendFromWidget(request) } }
                    else if CloudRelay.code(fromURL: url) != nil { model.handleOpenURL(url) }
                    else { model.recovery.handleOpened(url) }
                }
                .task {
                    if AppModel.isDemo { model.loadDemo() } else { await model.bootstrap() }
                }
                .onChange(of: scenePhase) { phase in
                    if AppModel.isDemo { return }
                    // Brief `.inactive` moments (Control Centre, alerts) don't count as leaving.
                    if phase == .active { Task { await model.setActive(true) } }
                    if phase == .background { Task { await model.setActive(false) } }
                }
        }
    }
}

/// Owns the app model and routes pushes into it — also when iOS launches the app in the
/// background with no UI. No analytics, no third-party SDKs.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let model = AppModel()

    /// Info.plist lists every orientation because App Store validation requires it once the
    /// app can fill iPhone Duo's big screen. Every iPhone has a compact width in portrait, so
    /// a regular width means the Duo's open screen: only that may turn. Everywhere else the
    /// app stays portrait, as it always was. RootView asks again when the width class changes.
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        window?.traitCollection.horizontalSizeClass == .regular ? .all : .portrait
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // A touch notification's buttons (also on the Apple Watch): answer without opening the app.
        // Every partner notification (a touch, a kiss, a heartbeat) offers a kiss or a touch back.
        let kissBack = UNNotificationAction(identifier: TouchNotification.kissBackAction, title: "💋 Kiss back", options: [])
        let touchBack = UNNotificationAction(identifier: TouchNotification.touchBackAction, title: "❤️ Send a touch", options: [])
        let heartbeat = UNNotificationAction(identifier: TouchNotification.heartbeatAction, title: "💓 Send my heartbeat", options: [])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: TouchNotification.category, actions: [kissBack, touchBack, heartbeat],
                                   intentIdentifiers: ["INSendMessageIntent"], options: []),
            UNNotificationCategory(identifier: TouchNotification.partnerCategory, actions: [kissBack, touchBack, heartbeat],
                                   intentIdentifiers: ["INSendMessageIntent"], options: []),
            // A partner on the original app: the same, without Kiss back (a kiss can't reach them).
            UNNotificationCategory(identifier: TouchNotification.originalCategory, actions: [touchBack, heartbeat],
                                   intentIdentifiers: ["INSendMessageIntent"], options: []),
            UNNotificationCategory(identifier: TouchNotification.originalPartnerCategory, actions: [touchBack, heartbeat],
                                   intentIdentifiers: ["INSendMessageIntent"], options: [])
        ])
        // Ask to show alert pushes (a partner's touch wakes the phone reliably as an alert);
        // register for a device token either way so pushes reach the app.
        // Demo mode (screenshots): no permission prompts, no iCloud or Bluetooth.
        if AppModel.isDemo { return true }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async { application.registerForRemoteNotifications() }
        }
        // Start up straight away, even with no screen (a background launch for a push or a
        // bracelet event), so iCloud, the bracelet and the original backend are ready.
        Task { await model.bootstrap() }
        return true
    }

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        model.updatePushToken(hex)
    }

    func application(_ application: UIApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NetLog.shared.log(.fail, "APNs: device token registration failed", error.localizedDescription)
    }

    /// A partner's push, in the foreground or background (or after a background launch):
    /// play the touch it carries on the bracelet, sync, and only report done once the
    /// bracelet has the whole touch — iOS may suspend the app as soon as this returns.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        let task = application.beginBackgroundTask(withName: "partner-push")
        defer { application.endBackgroundTask(task) }
        await model.handleRemoteNotification(userInfo)
        return .newData
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    /// With the app open, a partner's push is handled at once and nothing is shown — you're
    /// already here, playing a game or whatever else, and the touch plays on the bracelet (or
    /// the phone's own vibration). The exceptions: a chat message, unless that chat is the
    /// one on screen, and this phone's own reminders (bracelet battery, dates, R.A.D.A.R.,
    /// nudges, Where we stand), which pop up in the app like anywhere else.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let info = notification.request.content.userInfo
        let id = notification.request.identifier
        // A partner's push — or, if not, a notification this phone made itself.
        let isPush = notification.request.trigger is UNPushNotificationTrigger
        let category = notification.request.content.categoryIdentifier
        return await MainActor.run {
            // Only a push has something to play and sync; a local reminder doesn't start that.
            if isPush { Task { await self.model.handleRemoteNotification(info) } }
            // Chat: kind "m" in the push, or the "m-<bond locator prefix>" id (push and local).
            guard info["g"] as? String == "m" || id.hasPrefix("m-") else {
                // This phone's own touch notification isn't shown either: the touch itself plays.
                let localTouch = category == TouchNotification.category || category == TouchNotification.originalCategory
                if isPush || localTouch { return [] }
                return [.banner, .list, .sound]
            }
            if let open = self.model.viewingChatBondID {
                let locator = BondCrypto.locator(forCode: open)
                if info["bl"] as? String == locator || id == "m-\(locator.prefix(16))" { return [] }
            }
            return [.banner, .list, .sound]
        }
    }

    /// A notification tapped: open what it's about. Or a button on a touch notification
    /// (phone or watch): touch back, or send my heartbeat, to the partner the touch came from.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let action = response.actionIdentifier
        let id = response.notification.request.identifier
        await MainActor.run {
            // Tapped (not a button): open the part of the app it's about.
            if action == UNNotificationDefaultActionIdentifier {
                self.model.openNotification(id: id, userInfo: info)
            }
            Task { await self.model.answerNotification(action: action, userInfo: info) }
        }
    }
}
