import StatusSurface
import SwiftUI

/// 「Webhook 与定时」页(ADR-0035):监听的端口与隧道放行的域名、Webhook 与定时两个清单都在这里增删改。
/// 填完点保存才写文件(整份校验,不过不写),保存后立刻生效;文件仍可手改,改了这一页跟着变
struct TriggersSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        TriggerSettingsForm(model: env.triggerSettings)
    }
}

/// 表单本体:单独一个视图,直接观察 TriggerSettingsModel(它的变化不经过 AppEnvironment)
private struct TriggerSettingsForm: View {
    @ObservedObject var model: TriggerSettingsModel

    /// 正在编辑的弹窗
    private enum Editor: Identifiable {
        case listener
        /// nil = 添加
        case webhook(WebhookTrigger?)
        case schedule(ScheduleTrigger?)

        var id: String {
            switch self {
            case .listener: "listener"
            case .webhook(let existing): "webhook-\(existing?.name ?? "new")"
            case .schedule(let existing): "schedule-\(existing?.name ?? "new")"
            }
        }
    }

    /// 等用户确认的删除:只记是哪一条。删掉之后的那份配置等确认时按当时的配置现算——弹窗开着的时候文件可能被手改
    private struct Removal: Identifiable {
        enum List {
            case webhooks, schedules
        }

        let list: List
        /// 配置里的名字
        let name: String
        /// 给人看的名字(标题,没配就是名字)
        let title: String

        /// 对话框里叫它什么
        var kind: String { list == .webhooks ? "Webhook" : "定时项" }

        var id: String { "\(list)-\(name)" }
    }

    @State private var editor: Editor?
    @State private var removal: Removal?

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Button("更改…") { editor = .listener }
                } label: {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        Text("127.0.0.1:\(model.config.port)")
                        Text(model.config.hosts.isEmpty ? "没有放行的隧道域名" : model.config.hosts.joined(separator: "、"))
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(SurfaceColors.secondaryText)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("监听")
            } footer: {
                SectionFooter("只监听本机;至少有一个 Webhook 才开始监听。外部服务要连,经隧道转到这个地址,"
                    + "隧道域名要加进来才认。端口被占用时消息列表里会提示。")
            }

            Section {
                ForEach(model.config.webhooks, id: \.name) { webhook in
                    WebhookRow(webhook: webhook, port: model.config.port,
                               copySecret: { copySecret(of: webhook) },
                               edit: { editor = .webhook(webhook) },
                               remove: { removal = Removal(list: .webhooks, name: webhook.name, title: webhook.title ?? webhook.name) })
                }
                if model.config.webhooks.isEmpty {
                    Text("还没有 Webhook。添加后,发送方就能把事件送到 Vela。")
                        .foregroundStyle(SurfaceColors.secondaryText)
                }
                Button("添加 Webhook…") { editor = .webhook(nil) }
                PlaintextSecretsRow(file: "triggers.json", count: model.plaintextSecretCount, isSaving: model.saving) {
                    Task { await model.storeSecrets() }
                }
            } header: {
                Text("Webhook")
            } footer: {
                SectionFooter("发送方用密钥对正文做 HMAC-SHA256,写在请求头 X-Vela-Signature: sha256=<十六进制>;"
                    + "每个 Webhook 一把密钥。")
            }

            Section {
                ForEach(model.config.schedules, id: \.name) { schedule in
                    ScheduleRow(schedule: schedule, history: model.history[schedule.name], canTogglePause: model.canTogglePause,
                                togglePause: { togglePause(of: schedule) },
                                edit: { editor = .schedule(schedule) },
                                remove: { removal = Removal(list: .schedules, name: schedule.name, title: schedule.title ?? schedule.name) })
                }
                ScheduleRow(schedule: model.config.dream, history: model.history[ScheduleTrigger.dreamName], canTogglePause: model.canTogglePause,
                            togglePause: { togglePause(of: model.config.dream) },
                            edit: { editor = .schedule(model.config.dream) }, remove: nil)
                Button("添加定时…") { editor = .schedule(nil) }
            } header: {
                Text("定时")
            } footer: {
                SectionFooter("时刻按本机时区;到点的事件默认先交给主 Agent。错过了 6 小时之内只补最近的一次,超过的不补。"
                    + "梦境是内置的:不经主 Agent,漏了几天就补几天,不能删。")
            }

            if !model.problems.isEmpty {
                Section {
                    ForEach(model.problems, id: \.self) { problem in
                        Warning(problem)
                    }
                } header: {
                    Text("triggers.json 没有采用")
                } footer: {
                    SectionFooter("上面显示的是上一份有效的配置;在这里保存会覆盖这个文件。")
                }
            }

            if !model.failures.isEmpty {
                Section {
                    ForEach(model.failures, id: \.self) { failure in
                        Warning(failure)
                    }
                } header: {
                    Text("没有做成")
                } footer: {
                    SectionFooter("文件没有动。")
                }
            }

            Section {
                Text("配置存在 ~/.vela/triggers.json,也可以手改,改了自动重载。")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
        }
        .formStyle(.grouped)
        .onAppear { model.refresh() }
        .sheet(item: $editor) { editor in
            switch editor {
            case .listener: ListenerEditor(model: model)
            case .webhook(let existing): WebhookEditor(model: model, existing: existing)
            case .schedule(let existing): ScheduleEditor(model: model, existing: existing)
            }
        }
        .confirmationDialog(removal.map { "删除\($0.kind)「\($0.title)」?" } ?? "",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                guard let removal else { return }
                self.removal = nil
                save { current in
                    // 按保存那一刻文件里的算,不按按下「删除」那一刻的
                    var config = current
                    switch removal.list {
                    case .webhooks: config.webhooks.removeAll { $0.name == removal.name }
                    case .schedules: config.schedules.removeAll { $0.name == removal.name }
                    }
                    return config
                }
            }
        }
    }
}

extension TriggerSettingsForm {
    /// 不经弹窗的改动:没做成把原因留在页面上
    private func save(_ change: @escaping @Sendable (TriggerConfig) -> TriggerConfig) {
        Task {
            if case .failure(let error) = await model.save(change) { model.report(failure: error) }
        }
    }

    private func togglePause(of schedule: ScheduleTrigger) {
        let (name, paused) = (schedule.name, !schedule.paused)
        save { current in
            var config = current
            if name == ScheduleTrigger.dreamName { config.dream.paused = paused }
            if let index = config.schedules.firstIndex(where: { $0.name == name }) { config.schedules[index].paused = paused }
            return config
        }
    }

    private func copySecret(of webhook: WebhookTrigger) {
        switch model.secret(of: webhook) {
        case .success(let secret): Clipboard.copy(secret)
        case .failure(let error): model.report(failure: error)
        }
    }
}

/// 清单里的一条:标题(没配就是名字)、一行等宽的细节、任务说明;右边是这一条自己的按钮,再是编辑与删除(`SettingsRow`)
private struct WebhookRow: View {
    let webhook: WebhookTrigger
    let port: UInt16
    let copySecret: () -> Void
    let edit: () -> Void
    let remove: () -> Void

    var body: some View {
        SettingsRow(title: webhook.title ?? webhook.name,
                    detail: "\(webhook.name) · \(webhook.url(port: port))",
                    note: webhook.instruction, edit: edit, remove: remove) {
            Button("拷贝地址") { Clipboard.copy(webhook.url(port: port)) }
                .controlSize(.small)
            Button("拷贝密钥") { copySecret() }
                .controlSize(.small)
                .help("密钥放进剪贴板,贴到发送方的签名设置里")
        }
    }
}

private struct ScheduleRow: View {
    let schedule: ScheduleTrigger
    let history: ScheduleHistory?
    /// triggers.json 没被采用时不给一键改
    let canTogglePause: Bool
    let togglePause: () -> Void
    let edit: () -> Void
    /// 内置的不能删
    let remove: (() -> Void)?

    var body: some View {
        // 「下次」「已结束」按此刻算:每个整分钟走一下。起点固定,页面重绘不会把它重置
        TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: 60)) { _ in
            row(now: Date())
        }
    }

    private func row(now: Date) -> some View {
        // 状态行:Vela 动过的标出来(看这页的就是用户,自己写的不标)、下次 / 已暂停 / 已结束、上次
        let status = ((schedule.byAgent || schedule.isBuiltin ? [ScheduleStatus.author(schedule)] : [])
            + ScheduleStatus.parts(schedule, history: history, now: now, calendar: .current)).joined(separator: " · ")
        // 一次性的完了,暂停与继续都没有意义
        let finished = ScheduleStatus.isFinished(schedule, history: history, now: now, calendar: .current)
        return SettingsRow(title: schedule.title ?? schedule.name,
                           detail: "\(schedule.name) · \(schedule.spec.summary)", status: status,
                           note: schedule.instruction, noteLineLimit: schedule.byAgent ? nil : 3, edit: edit, remove: remove) {
            if !finished {
                Button(schedule.paused ? "继续" : "暂停", action: togglePause)
                    .controlSize(.small)
                    .disabled(!canTogglePause)
            }
        }
    }
}
