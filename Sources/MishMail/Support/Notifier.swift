import Foundation
import AppKit
import UserNotifications

/// Native notifications for new mail and due reminders, plus the dock badge.
enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
    }

    /// `thread`: the conversation a click opens (see `NotificationClicks`).
    static func notify(title: String, body: String, id: String, thread: MailThread? = nil) {
        let content = UNMutableNotificationContent()
        if let thread {
            content.userInfo = NotificationClicks.userInfo(
                accountId: thread.accountId, gmailThreadId: thread.gmailThreadId)
        }
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    static func setBadge(_ count: Int) {
        DispatchQueue.main.async {
            // Classic Dock badge: always works, no permission needed.
            // Capped so a neglected inbox doesn't swallow the whole icon.
            let label = count > 999 ? "999+" : String(count)
            NSApplication.shared.dockTile.badgeLabel = count > 0 ? label : ""
        }
        // Notification-center badge: the channel newer system UI (e.g. the
        // Cmd-Tab switcher) reads. Needs the .badge grant requested at
        // launch; harmless no-op if the user declined notifications.
        // (Numeric API, so the cap is 999 rather than "999+".)
        UNUserNotificationCenter.current().setBadgeCount(min(count, 999)) { _ in }
    }
}

/// Opens the conversation when the user clicks its notification.
///
/// The click goes back through the app's own `mishmail://thread/…` link. That
/// path already covers a cold launch, a closed window, and a conversation that
/// is not in the current list.
final class NotificationClicks: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationClicks()
    private static let linkKey = "threadLink"

    static func userInfo(accountId: String, gmailThreadId: String) -> [String: String] {
        guard let url = MishMailDeepLinks.threadURL(
            accountEmail: accountId, token: gmailThreadId) else { return [:] }
        return [linkKey: url.absoluteString]
    }

    /// The link to open for a click; nil when the notification names no
    /// conversation or the user only dismissed it.
    static func link(userInfo: [AnyHashable: Any], actionIdentifier: String) -> URL? {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier,
              let raw = userInfo[linkKey] as? String, let url = URL(string: raw),
              MishMailDeepLinks.parseThreadURL(url) != nil else { return nil }
        return url
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        defer { done() }
        guard let url = Self.link(
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier) else { return }
        // To this copy of the app: a debug build registers the same scheme.
        NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL,
                                configuration: NSWorkspace.OpenConfiguration())
    }
}
