import StatusSurface
import SwiftUI

/// 「日程」页(ADR-0055):读不读系统日历、读哪几个、晨报。只读 `CalendarSettingsModel`,操作都经它
struct CalendarSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        CalendarSettingsForm(model: env.calendar)
    }
}

private struct CalendarSettingsForm: View {
    @ObservedObject var model: CalendarSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("读取系统日历", isOn: Binding(get: { model.reading }, set: { wanted in Task { await model.setReading(wanted) } }))
                if model.reading {
                    ForEach(model.calendars) { list in
                        Toggle(list.title, isOn: Binding(get: { model.isSelected(list.id) }, set: { model.select(list.id, $0) }))
                            .toggleStyle(.checkbox)
                    }
                    if !model.writableCalendars.isEmpty {
                        Picker("新建的日程放进", selection: $model.newEventCalendarID) {
                            Text("系统默认的日历").tag(String?.none)
                            ForEach(model.writableCalendars) { list in Text(list.title).tag(String?.some(list.id)) }
                        }
                    }
                }
                if let problem = model.problem {
                    Text(problem).foregroundStyle(SurfaceColors.secondaryText)
                    Button("打开系统设置的「隐私与安全性」") { Reveal.open(CalendarSettingsModel.privacyURL) }
                }
            } footer: {
                SectionFooter("打开后 Vela 读系统「日历」里的日程:问它「明天有什么安排」、让它找空档、每天一条晨报;"
                    + "对它说的日程(「周四下午三点牙医,一小时」)建在「新建的日程放进」选的那个日历里,写之前会请你点头。"
                    + "读到的日程只作资料,不进记忆;可以只勾几个日历。默认不读。有参会人的、重复的日程 Vela 不改不取消。")
            }

            Section {
                Toggle("每天的晨报", isOn: Binding(get: { model.briefEnabled }, set: { wanted in Task { await model.setBriefEnabled(wanted) } }))
                if model.briefEnabled {
                    Picker("几点", selection: $model.briefTime) {
                        ForEach(CalendarSettingsModel.briefTimeChoices, id: \.self) { Text($0).tag($0) }
                    }
                }
            } footer: {
                SectionFooter("到点弹一条系统通知:今天几件日程、几件待办到期;没事就不发。Mac 睡着错过的,醒来补最近一次。")
            }
        }
        .formStyle(.grouped)
    }
}
