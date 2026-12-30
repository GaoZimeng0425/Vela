import Foundation
import Testing
@testable import Vela

/// 设置页的表单(ADR-0035):字段怎么拼成一份配置、不对的怎么报、时间表的人话
@Suite("TriggerEditing", .timeLimit(.minutes(5)))
struct TriggerEditingTests {
    private let secret = WebhookRequestTests.secret

    private var base: TriggerConfig {
        TriggerConfig(webhooks: [WebhookTrigger(name: "ci", title: nil, instruction: "看构建", secret: secret),
                                 WebhookTrigger(name: "deploy", title: "部署", instruction: "看部署", secret: secret)])
    }

    private var briefItem: ScheduleTrigger {
        ScheduleTrigger(name: "brief", title: nil, instruction: "整理", spec: .daily(hour: 9, minute: 0, weekdays: []))
    }

    @Test("新 Webhook:密钥先给一个生成好的;名字与说明空着就报;与已有的重名报重复,不顶掉别人的位置")
    func newWebhook() {
        let fresh = WebhookDraft()
        #expect(fresh.original == nil && fresh.name.isEmpty && fresh.instruction.isEmpty)
        #expect(fresh.secret.count == 64 && fresh.secret.allSatisfy(\.isHexDigit))
        #expect(fresh.secret != WebhookDraft().secret)
        let blank = TriggerConfig.fileProblems(fresh.applying(to: base))
        #expect(blank.count == 2)
        #expect(blank.contains { $0.hasPrefix("webhooks[2] 的 name ") })
        #expect(blank.contains { $0.hasPrefix("webhooks[2] 要有 instruction") })

        var draft = fresh
        draft.name = "ci"
        draft.instruction = "看"
        let duplicate = draft.applying(to: base)
        #expect(duplicate.webhooks.map(\.name) == ["ci", "deploy", "ci"])
        #expect(TriggerConfig.fileProblems(duplicate) == ["webhooks 里名字「ci」重复了"])
        #expect(base.webhooks.map(\.name) == ["ci", "deploy"])
    }

    @Test("改已有的 Webhook:原位换掉,顺序不变;名字去首尾空白,标题空了算没配,密钥去首尾空白")
    func editWebhook() {
        var draft = WebhookDraft(existing: base.webhooks[1])
        #expect(draft.original == "deploy" && draft.name == "deploy" && draft.title == "部署")
        draft.instruction = " 新说明 "
        draft.title = "   "
        draft.secret = "  \(secret)\n"
        let config = draft.applying(to: base)
        #expect(config.webhooks.map(\.name) == ["ci", "deploy"])
        #expect(config.webhooks[0] == base.webhooks[0])
        #expect(config.webhooks[1].instruction == " 新说明 ")
        #expect(config.webhooks[1].title == nil)
        #expect(config.webhooks[1].key == .plain(secret))
        #expect(TriggerConfig.fileProblems(config).isEmpty)
        // 密钥太短:由解析报出来
        draft.secret = "short"
        #expect(TriggerConfig.fileProblems(draft.applying(to: base)).contains { $0.hasPrefix("webhooks[1](deploy) 的 secret ") })
    }

    @Test("定时表单:每天与每隔两种写法;还没填好的由解析拦下;从已有的装得回去")
    func scheduleDraft() {
        var draft = ScheduleDraft()
        #expect(draft.original == nil && draft.kind == .daily)
        #expect(draft.spec == .daily(hour: 9, minute: 0, weekdays: []))
        draft.name = "brief"
        draft.instruction = "整理"
        draft.weekdays = [1, 2, 3, 4, 5]
        #expect(draft.applying(to: .empty).schedules.map(\.spec) == [.daily(hour: 9, minute: 0, weekdays: [1, 2, 3, 4, 5])])
        #expect(TriggerConfig.fileProblems(draft.applying(to: .empty)).isEmpty)

        draft.kind = .interval
        #expect(draft.spec == .every(minutes: 30))
        draft.countText = "abc"
        #expect(draft.spec == nil)
        let unfinished = "schedules[0](brief) 的 every 要写成「30m」或「2h」,最少 5 分钟、最多 24 小时"
        #expect(TriggerConfig.fileProblems(draft.applying(to: .empty)) == [unfinished])
        draft.countText = "3"
        draft.unit = .hours
        #expect(draft.spec == .every(minutes: 180))
        for absurd in ["1441", "-5", "99999999999999999999"] {
            draft.countText = absurd
            #expect(draft.spec == nil, "\(absurd)")
        }
        // 240 小时乘出来不会溢出,时间表成形、超出上限:照样由解析拦下
        draft.countText = "240"
        #expect(draft.spec == .every(minutes: 14_400))
        #expect(TriggerConfig.fileProblems(draft.applying(to: .empty)) == [unfinished])

        let existing = ScheduleTrigger(name: "nightly", title: nil, instruction: "巡检", spec: .every(minutes: 120))
        let round = ScheduleDraft(existing: existing)
        #expect(round.original == "nightly" && round.kind == .interval && round.countText == "2" && round.unit == .hours)
        #expect(round.applying(to: TriggerConfig(schedules: [briefItem, existing])).schedules == [briefItem, existing])
    }

    @Test("监听表单:端口不成形先在这里报,也不存回去;域名按行与逗号拆开,写法交给解析")
    func listenerDraft() {
        var draft = ListenerDraft(config: .empty)
        #expect(draft.portText == "47800" && draft.hostsText.isEmpty && draft.problems.isEmpty)
        draft.portText = "80"
        #expect(draft.problems == [TriggerConfig.portProblem])
        #expect(draft.applying(to: .empty).port == TriggerConfig.defaultPort)
        draft.portText = " 5000 "
        #expect(draft.applying(to: .empty).port == 5000)
        draft.hostsText = "hook.example.com, tunnel.example.org\nbad host"
        let config = draft.applying(to: .empty)
        #expect(config.hosts == ["hook.example.com", "tunnel.example.org", "bad host"])
        #expect(TriggerConfig.fileProblems(config).isEmpty == false)
        #expect(TriggerConfig.fileProblems(config).first?.hasPrefix("hosts[2] 要是主机名") == true)
        draft.hostsText = "a.example.com\u{FF0C}b.example.com"
        #expect(draft.applying(to: .empty).hosts == ["a.example.com", "b.example.com"])
    }

    @Test("时间表的人话")
    func summaries() {
        #expect(ScheduleSpec.daily(hour: 9, minute: 5, weekdays: []).summary == "每天 09:05")
        #expect(ScheduleSpec.daily(hour: 18, minute: 30, weekdays: [1, 2, 3, 4, 5]).summary == "周一到周五 18:30")
        #expect(ScheduleSpec.daily(hour: 7, minute: 0, weekdays: [1, 3, 5]).summary == "周一、周三、周五 07:00")
        #expect(ScheduleSpec.daily(hour: 7, minute: 0, weekdays: [6, 7, 1]).summary == "周一、周六到周日 07:00")
        #expect(ScheduleSpec.every(minutes: 30).summary == "每 30 分钟")
        #expect(ScheduleSpec.every(minutes: 60).summary == "每 1 小时")
        #expect(ScheduleSpec.every(minutes: 120).summary == "每 2 小时")
    }

    @Test("地址与密钥")
    func addressAndSecret() {
        let hook = WebhookTrigger(name: "ci", title: nil, instruction: "", secret: "")
        #expect(hook.url(port: 47800) == "http://127.0.0.1:47800/webhook/ci")
        #expect(hook.url(port: 5000) == "http://127.0.0.1:5000/webhook/ci")
        let first = WebhookSecret.generate()
        #expect(first.count == 64 && first.allSatisfy(\.isHexDigit))
        #expect(first != WebhookSecret.generate())
        #expect(TriggerConfigSaveError.refused(["a", "b"]).texts == ["a", "b"])
        #expect(TriggerConfigSaveError.unwritable("原因").texts == ["原因"])
    }

    @Test("设置页:叫「Webhook 与定时」,排在模型之后、界面预览之前")
    func page() {
        let pages = SettingsPage.allCases
        #expect(SettingsPage.triggers.title == "Webhook 与定时")
        #expect(!SettingsPage.triggers.symbol.isEmpty)
        // 模型与它之间 2026-12-20 插了「Agent 配置」(ADR-0038)
        #expect(pages.firstIndex(of: .triggers) == pages.firstIndex(of: .agentConfig).map { $0 + 2 }) // 中间是「插件」页
        #expect(pages.firstIndex(of: .agentConfig) == pages.firstIndex(of: .models).map { $0 + 2 }) // 紧挨模型的是「联网」(ADR-0048)
        #expect(Array(pages.suffix(2)) == [.preview, .general])
    }
}
