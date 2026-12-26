import Foundation
import UserNotifications

/// The macOS notifications Amid may show for its alerts. An identifier is always the alert's ID, so a notification can be
/// withdrawn when its alert is dismissed, cleared or excluded.
@MainActor
protocol AlertNotifier: AnyObject {
    func requestAuthorization() async throws -> Bool
    func isAuthorized() async -> Bool
    func add(id: String, title: String, body: String) async throws
    func withdraw(_ ids: [String])
    func delivered() async -> [String]
    func withdrawAll()
}

@MainActor
final class SystemAlertNotifier: AlertNotifier {
    private let center = UNUserNotificationCenter.current()
    /// The notification center needs an app bundle; `swift run` and test hosts have none.
    static func isSupported(_ bundle: Bundle = .main) -> Bool { bundle.bundleURL.pathExtension == "app" && bundle.bundleIdentifier != nil }
    func requestAuthorization() async throws -> Bool { try await center.requestAuthorization(options: [.alert, .sound]) }
    func isAuthorized() async -> Bool { ![.denied, .notDetermined].contains(await center.notificationSettings().authorizationStatus) }
    func add(id: String, title: String, body: String) async throws {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body
        try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
    func withdraw(_ ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids); center.removeDeliveredNotifications(withIdentifiers: ids)
    }
    func delivered() async -> [String] { await center.deliveredNotifications().map(\.request.identifier) }
    func withdrawAll() { center.removeAllPendingNotificationRequests(); center.removeAllDeliveredNotifications() }
}
