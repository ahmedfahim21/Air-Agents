import UIKit
import UserNotifications
import ActivityKit
import Observation

@MainActor @Observable final class Push: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var token: String?
    var selected: String?
    var denied: String?
    var failure: String?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let review = UNNotificationAction(identifier: "review", title: "Review to approve", options: [.foreground, .authenticationRequired])
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.foreground, .authenticationRequired])
        center.setNotificationCategories([UNNotificationCategory(identifier: "APPROVAL", actions: [review, deny], intentIdentifiers: [])])
        Task {
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .authorized { application.registerForRemoteNotifications() }
        }
        return true
    }

    func enable() async throws {
        guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert,.badge,.sound]) else { throw Issue("Allow notifications in Settings.") }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        self.token = token.map { String(format: "%02x", $0) }.joined()
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        failure = error.localizedDescription
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.categoryIdentifier == "MAC_RELAY" {
            await MainActor.run { selected = "MAC_RELAY" }
            return
        }
        if let id = response.notification.request.content.userInfo["actionId"] as? String {
            let decline = response.actionIdentifier == "deny"
            await MainActor.run {
                if decline { denied = id }
                else { selected = id }
            }
        }
    }

    func sync(_ pending: [Approval]) async throws {
        for live in Activity<ReviewAttributes>.activities where live.attributes.id != pending.first?.id {
            await live.end(nil, dismissalPolicy: .immediate)
        }
        guard let first = pending.first, ActivityAuthorizationInfo().areActivitiesEnabled,
              !Activity<ReviewAttributes>.activities.contains(where: { $0.attributes.id == first.id }) else { return }
        let expiry = ISO8601DateFormatter()
        expiry.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        let content = ReviewAttributes.ContentState(summary: first.summary)
        _ = try Activity.request(attributes: ReviewAttributes(id: first.id, name: first.agentName),
                                 content: .init(state: content, staleDate: expiry.date(from: first.expiresAt)))
    }
}
