import Foundation
import Security
import UserNotifications
import LineDrawCore

/// Keychain 儲存（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`：僅此裝置、不同步到 iCloud、不進備份還原到別台）。
final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    private let service: String
    init(service: String = "com.beybladehunter.linedraw.ios.id-token") { self.service = service }

    private func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
    }
    func read(_ key: String) -> String? {
        var q = base(key); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    func write(_ value: String, for key: String) throws {
        let data = Data(value.utf8)
        var add = base(key)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrSynchronizable as String] = false
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(base(key) as CFDictionary, [kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Keychain 錯誤 \(status)"]) }
    }
    func delete(_ key: String) { SecItemDelete(base(key) as CFDictionary) }
    func deleteAll() { SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary) }

    /// 驗證用：回傳這筆項目的 accessible 屬性（確認是 ThisDeviceOnly）。
    func accessibility(of key: String) -> String? {
        var q = base(key); q[kSecReturnAttributes as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let attrs = out as? [String: Any] else { return nil }
        return attrs[kSecAttrAccessible as String] as? String
    }
}

/// 本機通知（iOS 無法在背景準時執行程式，只能事先排好通知提醒使用者回到 App）。
@MainActor
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationService()
    private let center = UNUserNotificationCenter.current()
    private(set) var authorized: UNAuthorizationStatus = .notDetermined
    var onStatusChange: ((UNAuthorizationStatus) -> Void)?

    func setup() {
        center.delegate = self
        Task { await refreshStatus() }
    }
    func refreshStatus() async {
        authorized = await center.notificationSettings().authorizationStatus
        onStatusChange?(authorized)
    }
    func requestAuthorization() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        await refreshStatus()
    }

    /// 以計畫整批取代 LineDraw 先前排的通知（用 `UNCalendarNotificationTrigger`）。
    func apply(_ plan: [PlannedNotification]) async {
        let pending = await center.pendingNotificationRequests()
        let old = pending.map(\.identifier).filter { $0.hasPrefix(NotificationPlanner.idPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: old)
        guard authorized == .authorized || authorized == .provisional else { return }
        for item in plan {
            let content = UNMutableNotificationContent()
            content.title = item.title; content.body = item.body; content.sound = .default
            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: item.fireAt)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            try? await center.add(UNNotificationRequest(identifier: item.id, content: content, trigger: trigger))
        }
    }

    /// 立即性通知（抽選結果、授權過期等）。
    func post(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent(); c.title = title; c.body = body; c.sound = .default
        center.add(UNNotificationRequest(identifier: "ld.now.\(UUID().uuidString)", content: c, trigger: nil))
    }
    func pendingIdentifiers() async -> [String] { await center.pendingNotificationRequests().map(\.identifier).sorted() }

    // 前景也顯示橫幅
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .sound] }
}

/// 引擎的立即性通知 → 畫面橫幅＋系統通知（通知開關關閉時只顯示橫幅）。
final class AppNotifier: Notifier, @unchecked Sendable {
    var handler: (@Sendable (Notice) -> Void)?
    func notify(_ notice: Notice) { handler?(notice) }
}
