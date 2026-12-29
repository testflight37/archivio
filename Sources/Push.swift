import UIKit
import UserNotifications

/// Push silenziosa (APNs): serve a svegliare Archivio in background
/// cosi' il microfono si riaccende da solo dopo un "Microfono OFF".
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        Core.shared.registraPush(hex)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Core.shared.pushStato = "errore " + error.localizedDescription
    }

    /// Arriva la push silenziosa (content-available): svegliamo l'app e riaccendiamo il microfono.
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Core.shared.svegliaDaPush()
        completionHandler(.newData)
    }

    /// Nessuna notifica da mostrare a schermo (le push sono silenziose).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([])
    }
}
