import Speaker
import SwiftUI

/// 通用页:声音反馈开关、待办到期提醒(ADR-0054)。
struct GeneralSettingsPage: View {
    @AppStorage(NSSoundFeedback.enabledKey) private var soundEnabled = true
    @State private var dueReminder = UserDefaults.standard.bool(forKey: TodoReminderCoordinator.enabledKey)
    @State private var reminderProblem: String?
    @AppStorage(TodoReminderCoordinator.allDayTimeKey) private var allDayTime = TodoReminderCoordinator.defaultAllDayTime

    var body: some View {
        Form {
            Section {
                Toggle("声音反馈", isOn: $soundEnabled)
            } footer: {
                SectionFooter("开始收音、完成、出错时播放提示音。")
            }
            Section {
                Toggle("待办到期提醒", isOn: $dueReminder)
                    .onChange(of: dueReminder) { _, wanted in
                        Task { await setDueReminder(wanted) }
                    }
                if dueReminder {
                    Picker("只有日期的待办几点提醒", selection: $allDayTime) {
                        ForEach(TodoReminderCoordinator.allDayChoices, id: \.self) { Text($0).tag($0) }
                    }
                    .onChange(of: allDayTime) { _, _ in
                        Task { await AppEnvironment.shared.todoReminders.reschedule() }
                    }
                }
                if reminderProblem != nil {
                    Button("打开系统设置的通知页") { Reveal.open(TodoReminderCoordinator.notificationsSettingsURL) }
                }
            } footer: {
                SectionFooter(reminderProblem ?? "到点弹一条系统通知,通知上有「完成」和「推迟」。免打扰跟随系统的专注模式。")
            }
        }
        .formStyle(.grouped)
        .task { reminderProblem = await AppEnvironment.shared.todoReminders.authorizationProblem() }
    }

    /// 开的时候先向系统要权限;系统不给,开关退回去并说明去哪里开(退回去再触发的那一次是关,不碰权限)
    private func setDueReminder(_ wanted: Bool) async {
        guard await AppEnvironment.shared.todoReminders.setEnabled(wanted) else {
            reminderProblem = TodoReminderCoordinator.deniedText
            dueReminder = false
            return
        }
        reminderProblem = nil
    }
}
