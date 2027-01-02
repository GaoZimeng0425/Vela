import Session
import StatusSurface
import SwiftUI

/// 把一段文字放进剪贴板(设置页拷贝地址、密钥)
enum Clipboard {
    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// 监听设置:端口与隧道放行的域名
struct ListenerEditor: View {
    @ObservedObject var model: TriggerSettingsModel
    @State private var draft: ListenerDraft
    /// 保存被拦下时的问题(路由表接不住之类);格子一改就清掉
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss

    init(model: TriggerSettingsModel) {
        self.model = model
        _draft = State(initialValue: ListenerDraft(config: model.config))
    }

    private var candidate: TriggerConfig { draft.applying(to: model.config) }
    private var problems: [String] { draft.problems + TriggerConfig.fileProblems(candidate) + failure }

    var body: some View {
        EditorFrame(title: "监听", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "只监听 127.0.0.1;1024–65535,被占用不自动换。") {
                TextField("端口", text: $draft.portText)
                    .frame(maxWidth: 120)
            }
            Hinted(hint: "一行一个,也可用逗号分开。外部服务经隧道转来时,请求的 Host 是这些域名才认;可带 :端口。") {
                TextField("hook.example.com", text: $draft.hostsText, axis: .vertical)
                    .lineLimit(2...6)
            }
            LabeledContent("现在的地址") {
                Text("127.0.0.1:\(candidate.port)")
                    .font(DesignTokens.Typography.mono)
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
    }

    private func save() async {
        let draft = draft
        switch await model.save({ draft.applying(to: $0) }) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}

/// 添加或编辑一个 Webhook
struct WebhookEditor: View {
    @ObservedObject var model: TriggerSettingsModel
    @State private var draft: WebhookDraft
    @State private var showsSecret = false
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss
    /// 改已有的那一条时名字不能改
    private let isExisting: Bool

    init(model: TriggerSettingsModel, existing: WebhookTrigger?) {
        self.model = model
        let stored = existing.map(model.secret(of:))
        _draft = State(initialValue: WebhookDraft(existing: existing, stored: try? stored?.get()))
        if case .failure(let error) = stored { _failure = State(initialValue: error.texts) } // 钥匙串读不出来:说原因,不只说「太短」
        isExisting = existing != nil
    }

    private var candidate: TriggerConfig { draft.applying(to: model.config) }
    private var problems: [String] { TriggerConfig.fileProblems(candidate) + failure }
    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        EditorFrame(title: isExisting ? "编辑 Webhook" : "添加 Webhook", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "小写字母、数字、- 或 _,以字母或数字开头。添加后不能改:它在地址里,发送方和路由表都认它。") {
                TextField("名字", text: $draft.name)
                    .disabled(isExisting)
            }
            TextField("标题(可选,消息列表里显示的名字)", text: $draft.title)
            Hinted(hint: "每次触发要做的事。") {
                TextField("任务说明", text: $draft.instruction, axis: .vertical)
                    .lineLimit(3...8)
            }
            Hinted(hint: "至少 16 个字符,保存时存进钥匙串。发送方用它给请求签名;换了密钥,发送方那边也要跟着换。") {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if showsSecret {
                        TextField("密钥", text: $draft.secret)
                    } else {
                        SecureField("密钥", text: $draft.secret)
                    }
                    Toggle("显示", isOn: $showsSecret)
                        .toggleStyle(.button)
                    Button("拷贝") { Clipboard.copy(draft.secret) }
                        .controlSize(.small)
                    Button("重新生成") { draft.secret = WebhookSecret.generate() }
                        .controlSize(.small)
                }
            }
            if TriggerConfig.isValidName(trimmedName) {
                LabeledContent("地址") {
                    Text(WebhookTrigger(name: trimmedName, title: nil, instruction: "", secret: "").url(port: candidate.port))
                        .font(DesignTokens.Typography.mono)
                        .foregroundStyle(SurfaceColors.secondaryText)
                        .textSelection(.enabled)
                }
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
    }

    private func save() async {
        let draft = draft
        switch await model.save(storing: [trimmedName], { draft.applying(to: $0) }) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}

/// 添加或编辑一个定时项
struct ScheduleEditor: View {
    @ObservedObject var model: TriggerSettingsModel
    @State private var draft: ScheduleDraft
    /// 时刻选择器要一个 Date;时分从它取
    @State private var time: Date
    /// 「一次」的日期选择器同样
    @State private var date: Date
    @State private var failure: [String] = []
    /// 「由谁跑」:它不在定时项里,是 routes.json 的一条路由(ADR-0064 决定 12)
    @State private var runners = ScheduleRunners()
    /// 下拉里动过才有值;没动过的保存不碰 routes.json
    @State private var picked: String?
    @Environment(\.dismiss) private var dismiss
    /// 改已有的那一条时名字不能改
    private let isExisting: Bool

    init(model: TriggerSettingsModel, existing: ScheduleTrigger?) {
        self.model = model
        let draft = ScheduleDraft(existing: existing)
        _draft = State(initialValue: draft)
        _time = State(initialValue: Self.carrier(hour: draft.hour, minute: draft.minute))
        let day = draft.day
        _date = State(initialValue: ScheduleDay.gregorian(.current)
            .date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)) ?? Date())
        isExisting = existing != nil
    }

    /// 时刻选择器要一个 Date:挑一个没有夏令时跳变的日子当载体(只显示时分,日期看不见)。
    /// 用「今天」不行——夏令时跳变的凌晨,那一刻在本机时区里不存在,选择器显示的时分就和草稿里的对不上
    private static func carrier(hour: Int, minute: Int) -> Date {
        for (year, month, day) in [(2000, 1, 1), (2000, 7, 1), (2001, 1, 1)] {
            if let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: 0)) {
                return date
            }
        }
        return Date()
    }

    private var candidate: TriggerConfig { draft.applying(to: model.config) }
    private var problems: [String] {
        let late = draft.timeProblems(now: Date(), calendar: .current)
        return TriggerConfig.fileProblems(candidate) + late + failure.filter { !late.contains($0) }
    }

    private static func weekday(_ day: Int) -> String {
        ["一", "二", "三", "四", "五", "六", "日"][day - 1]
    }

    /// 选中的那几天;都不选就是每天
    private func weekday(_ day: Int) -> Binding<Bool> {
        Binding(
            get: { draft.weekdays.contains(day) },
            set: { if $0 { draft.weekdays.insert(day) } else { draft.weekdays.remove(day) } })
    }

    var body: some View {
        EditorFrame(title: isExisting ? "编辑定时项" : "添加定时项", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            if draft.original == ScheduleTrigger.dreamName {
                timePicker
            } else {
                fields
            }
            LabeledContent("时间表") {
                Text(draft.spec?.summary ?? "还没填好").foregroundStyle(SurfaceColors.secondaryText)
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
        .onChange(of: picked) { _, _ in failure = [] }
        .task { runners = await model.scheduleRunners() }
    }

    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 表里现在指给了谁(新加的按填的名字查:手写过的路由要认)
    private var currentRunner: String { runners.current[trimmedName] ?? AgentProfile.mainID }

    /// 手写指给别处的(比如外部 agent)也列出来,看得见、不动就不丢
    @ViewBuilder private var runnerPicker: some View {
        let listed = runners.choices.contains(currentRunner) || currentRunner == AgentProfile.mainID
        let options = runners.choices + (listed ? [] : [currentRunner])
        if !options.isEmpty {
            Hinted(hint: "选别的 agent:到点直接交给它做,做完把结果告诉主 Agent。") {
                Picker("由谁跑", selection: Binding(get: { picked ?? currentRunner }, set: { picked = $0 })) {
                    Text("主 Agent").tag(AgentProfile.mainID)
                    ForEach(options, id: \.self) { Text($0).tag($0) }
                }
            }
        }
    }

    /// 内置的只有时刻可改,这些都不出
    @ViewBuilder private var fields: some View {
        Hinted(hint: "小写字母、数字、- 或 _,以字母或数字开头。添加后不能改:定时的进度按它记。") {
            TextField("名字", text: $draft.name)
                .disabled(isExisting)
        }
        TextField("标题(可选,消息列表里显示的名字)", text: $draft.title)
        Hinted(hint: "到点要做的事。") {
            TextField("任务说明", text: $draft.instruction, axis: .vertical)
                .lineLimit(3...8)
        }
        runnerPicker
        Picker("时间表", selection: $draft.kind) {
            ForEach(ScheduleDraft.Kind.allCases) { kind in
                Text(kind.rawValue).tag(kind)
            }
        }
        .pickerStyle(.segmented)
        if draft.kind == .once {
            DatePicker("日期", selection: $date, displayedComponents: .date)
                .onChange(of: date) { _, new in draft.day = ScheduleDay(new, calendar: .current) }
            timePicker
        } else if draft.kind == .daily {
            timePicker
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text("周几")
                ForEach(1...7, id: \.self) { day in
                    Toggle(Self.weekday(day), isOn: weekday(day))
                        .toggleStyle(.button)
                }
                Text("都不选 = 每天")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
        } else {
            LabeledContent("每隔") {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    TextField("30", text: $draft.countText)
                        .frame(maxWidth: 80)
                    Picker("单位", selection: $draft.unit) {
                        ForEach(ScheduleDraft.Unit.allCases) { unit in
                            Text(unit.rawValue).tag(unit)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)
                }
            }
            Hinted(hint: "最少 5 分钟,最多 24 小时。") { EmptyView() }
        }
    }

    private var timePicker: some View {
        DatePicker("时刻", selection: $time, displayedComponents: .hourAndMinute)
            .onChange(of: time) { _, new in
                draft.hour = Calendar.current.component(.hour, from: new)
                draft.minute = Calendar.current.component(.minute, from: new)
            }
    }

    private func save() async {
        let draft = draft
        // 表单开着的工夫时刻可能过去了,按下保存这一刻再查
        let late = draft.timeProblems(now: Date(), calendar: .current)
        guard late.isEmpty else { return failure = late }
        let changed = picked.flatMap { $0 == currentRunner ? nil : ScheduleAssignment(name: trimmedName, runner: $0) }
        switch await model.save(assigning: changed, { draft.applying(to: $0) }) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}
