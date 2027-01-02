import Foundation
import UserNotifications

/// 一条走系统通知的提醒(ADR-0054)。标识相同的后来者替换先来的;`fireAt` 是 nil 就立刻弹
struct Reminder: Equatable, Sendable {
    let identifier: String
    let title: String
    let subtitle: String
    let body: String
    /// 通知上的按钮属于哪一类(类别标识,开工时登记);没有按钮给空串
    let category: String
    let fireAt: Date?
    /// 钉在这一刻:触发时刻带上排的时候的时区,之后换了时区也在同一瞬间弹;不钉的按当地钟点弹
    var pinned = false
}

/// 系统让不让发通知
enum ReminderAuthorization: Equatable, Sendable {
    /// 还没问过
    case notDetermined
    case denied
    case authorized
}

/// 系统通知这一路的出声口(ADR-0054):要权限、把一批到点才弹的整批换掉、立刻弹一条。
/// 只管「送到人眼前」,不经过主 Agent;测试换成假的
protocol ReminderCenter: Sendable {
    /// 向系统要发通知的权限(系统只问一次),返回要完之后的状态
    func requestAuthorization() async -> ReminderAuthorization
    func authorization() async -> ReminderAuthorization
    /// 标识以 `prefix` 开头的待弹通知整批换成 `reminders`,别的标识不碰
    func replace(prefix: String, with reminders: [Reminder]) async throws
    /// 撤掉标识以 `prefix` 开头的全部待弹通知
    func withdraw(prefix: String) async
    /// 立刻弹一条
    func post(_ reminder: Reminder) async
}

extension ReminderCenter {
    /// 现在能不能发;还没问过用户就先问
    func isAllowed() async -> Bool {
        let access = await authorization()
        return await (access == .notDetermined ? requestAuthorization() : access) == .authorized
    }
}

/// `UNUserNotificationCenter` 的实现。每次调用现取中心,自己不留状态
final class SystemReminderCenter: ReminderCenter {
    func requestAuthorization() async -> ReminderAuthorization {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await authorization()
    }

    func authorization() async -> ReminderAuthorization {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .authorized
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .denied
        }
    }

    func replace(prefix: String, with reminders: [Reminder]) async throws {
        let stale = await UNUserNotificationCenter.current().pendingNotificationRequests()
            .map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !stale.isEmpty { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: stale) }
        for reminder in reminders {
            try await UNUserNotificationCenter.current().add(Self.request(reminder))
        }
    }

    func withdraw(prefix: String) async {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
            .map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !pending.isEmpty { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: pending) }
    }

    func post(_ reminder: Reminder) async {
        try? await UNUserNotificationCenter.current().add(Self.request(reminder))
    }

    /// 一条提醒变成系统的通知请求:有时刻的按年月日时分秒排(睡眠、唤醒、改时钟都归系统管),没有的不带触发器
    private static func request(_ reminder: Reminder) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        if !reminder.subtitle.isEmpty { content.subtitle = reminder.subtitle }
        if !reminder.body.isEmpty { content.body = reminder.body }
        if !reminder.category.isEmpty { content.categoryIdentifier = reminder.category }
        content.sound = .default
        content.interruptionLevel = .active // 普通级别:专注模式里由用户决定让不让它出声
        let trigger = reminder.fireAt.map { fireAt in
            var when = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireAt)
            if reminder.pinned { when.timeZone = Calendar.current.timeZone }
            return UNCalendarNotificationTrigger(dateMatching: when, repeats: false)
        }
        return UNNotificationRequest(identifier: reminder.identifier, content: content, trigger: trigger)
    }
}

/// 系统把「用户点了通知上的什么」交到这里(ADR-0054)。协议没有标主线程,进来再跳到主线程
final class ReminderDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// 点通知本体:参数是那条提醒的标识
    var onOpen: (@MainActor @Sendable (String) -> Void)?
    /// 点按钮:(动作,那条提醒的标识)
    var onAction: (@MainActor @Sendable (String, String) async -> Void)?

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Vela 在前台也照弹:待办到点时人多半在别的应用里,而在前台的那几次也没有别的出口
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        let action = response.actionIdentifier
        let onOpen = onOpen, onAction = onAction
        completionHandler()
        Task { @MainActor in
            if action == UNNotificationDefaultActionIdentifier {
                onOpen?(identifier)
            } else {
                await onAction?(action, identifier)
            }
        }
    }
}

/// 开工时装上(ADR-0054):委托要在应用启动完成之前设好,人点了通知上的按钮、系统把 Vela 拉起来时才接得到
@MainActor
enum ReminderDelivery {
    private static var installed: ReminderDelegate?

    static func install() {
        let delegate = ReminderDelegate()
        delegate.onOpen = { identifier in
            // 只认待办的提醒、晨报、一轮收尾与套餐额度的通知:点开回到对话窗口,不替用户填话、不开一轮
            guard TodoReminderPlanner.itemID(from: identifier) != nil || identifier.hasPrefix(MorningBrief.prefix)
                || identifier.hasPrefix(RunNotice.prefix) || identifier.hasPrefix(PlanQuotaMonitor.prefix) else { return }
            AppEnvironment.shared.chatWindow.show()
        }
        delegate.onAction = { action, identifier in
            await AppEnvironment.shared.todoReminders.handle(action: action, reminderID: identifier)
        }
        UNUserNotificationCenter.current().delegate = delegate
        UNUserNotificationCenter.current().setNotificationCategories(TodoReminderPlanner.categories)
        installed = delegate
    }
}
