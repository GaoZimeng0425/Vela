import Foundation
import Testing
@testable import Vela

/// 入口配置 ~/.vela/triggers.json(ADR-0024 4.10 第 3 条):解析、校验、文件权限、沿用上一份有效的。
@Suite("TriggerConfig")
struct TriggerConfigTests {
    private func parse(_ text: String) -> Result<TriggerConfig, TriggerConfigErrors> {
        TriggerConfig.parse(Data(text.utf8))
    }

    private func problems(_ text: String) -> [String] {
        guard case .failure(let errors) = parse(text) else { return [] }
        return errors.problems
    }

    @Test("完整写法:端口、webhook、两种定时;入口清单按项列出事件类型")
    func parsesFullConfig() throws {
        let config = try parse(#"""
        {"port": 48000,
         "webhooks": [{"name": "github", "title": "GitHub", "instruction": "看看推送", "secret": "0123456789abcdef"}],
         "schedules": [{"name": "brief", "title": "早报", "instruction": "整理日程", "at": "9:05", "weekdays": [1, 5, 5]},
                       {"name": "inbox_2", "instruction": "看收件箱", "every": "2h"}]}
        """#).get()
        #expect(config.port == 48000)
        #expect(config.webhooks == [WebhookTrigger(name: "github", title: "GitHub", instruction: "看看推送", secret: "0123456789abcdef")])
        #expect(config.schedules.map(\.spec) == [.daily(hour: 9, minute: 5, weekdays: [1, 5]), .every(minutes: 120)])
        #expect(config.entryTypes == ["webhook": ["webhook.github"], "schedule": ["schedule.brief", "schedule.inbox_2"]])
    }

    @Test("都可省:空对象 = 默认端口、没有入口项;at 不带 weekdays = 每天")
    func defaults() throws {
        #expect(try parse("{}").get() == TriggerConfig.empty)
        #expect(TriggerConfig.empty.port == TriggerConfig.defaultPort)
        let daily = try parse(#"{"schedules": [{"name": "a", "instruction": "x", "at": "23:59"}]}"#).get()
        #expect(daily.schedules.first?.spec == .daily(hour: 23, minute: 59, weekdays: []))
    }

    @Test("错处一次报全;整份不采用")
    func reportsAllProblems() {
        let found = problems(#"""
        {"port": 80, "extra": 1,
         "webhooks": [{"name": "Git Hub", "instruction": "x", "secret": "short"},
                      {"name": "ok", "instruction": " ", "secret": "0123456789abcdef"}],
         "schedules": [{"name": "a", "instruction": "x", "at": "25:00"},
                       {"name": "a", "instruction": "x", "every": "4m"},
                       {"name": "b", "instruction": "x", "at": "09:00", "every": "1h"},
                       {"name": "c", "instruction": "x", "at": "09:00", "weekday": [1]},
                       {"name": "d", "instruction": "x", "at": "09:00", "weekdays": [0, 8]},
                       {"name": "e", "instruction": "x", "every": "1h", "weekdays": [1]}]}
        """#)
        let expected = [
            "最外层 有认不得的字段「extra」",
            "port 要是 1024–65535",
            "webhooks[0](Git Hub) 的 name",
            "webhooks[1](ok) 要有 instruction",
            "schedules[0](a) 的 at 要写成",
            "schedules 里名字「a」重复了",
            "schedules[1](a) 的 every",
            "schedules[2](b) 要有 at",
            "schedules[3](c) 有认不得的字段「weekday」",
            "schedules[4](d) 的 weekdays",
            "schedules[5](e) 的 weekdays 只能和 at 一起用",
        ]
        for prefix in expected {
            #expect(found.contains { $0.hasPrefix(prefix) }, "缺:\(prefix)\n实际:\(found)")
        }
        #expect(problems(#"{"webhooks": [{"name": "x", "instruction": "y", "secret": "0123456789abcde"}]}"#)
            == ["webhooks[0](x) 的 secret 要是至少 16 个字符的字符串"])
        #expect(problems("[1]") == ["最外层要是一个对象 {…}"])
        #expect(problems("{ nope") == ["不是合法的 JSON"])
    }

    @Test("时间与间隔的写法")
    func specWriting() {
        #expect(ScheduleSpec.time("09:00")! == (9, 0))
        #expect(ScheduleSpec.time("0:30")! == (0, 30))
        for bad in ["24:00", "9:5", "09:60", "a:00", "0900", "09:00:00", "-1:00", "٠٩:٠٠"] {
            #expect(ScheduleSpec.time(bad) == nil, "\(bad)")
        }
        #expect(ScheduleSpec.interval("5m") == 5)
        #expect(ScheduleSpec.interval("24h") == 1440)
        for bad in ["m", "5", "5s", "1.5h", "-5m", "５m"] {
            #expect(ScheduleSpec.interval(bad) == nil, "\(bad)")
        }
    }

    // MARK: - 读文件

    private func tempFile(_ text: String?, mode: Int = 0o600) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vela-triggers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("triggers.json")
        if let text {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        return url
    }

    private let valid = #"{"schedules": [{"name": "brief", "instruction": "整理日程", "at": "09:00"}]}"#

    @Test("没有文件 = 空配置;合格的整份采用")
    func loadsFile() throws {
        let url = try tempFile(nil)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        #expect(loader.reload() == TriggerConfigLoad(config: .empty, origin: .none, problems: []))
        try Data(valid.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let load = loader.reload()
        #expect(load.origin == .file && load.config.schedules.map(\.name) == ["brief"] && loader.current == load.config)
    }

    @Test("权限不是 600:不采用并提示 chmod;改好后采用")
    func rejectsLoosePermissions() throws {
        let url = try tempFile(valid, mode: 0o644)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        let load = loader.reload()
        #expect(load.origin == .previous && load.config == .empty)
        #expect(load.problems.count == 1 && load.problems[0].contains("644") && load.problems[0].contains("chmod 600"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(loader.reload().origin == .file)
    }

    @Test("改坏了:沿用上一份有效的配置,问题带文件名;删掉文件回到空配置")
    func keepsLastValid() throws {
        let url = try tempFile(valid)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        let good = loader.reload().config
        try Data(#"{"schedules": [{"name": "brief"}]}"#.utf8).write(to: url)
        let broken = loader.reload()
        #expect(broken.origin == .previous && broken.config == good && loader.current == good)
        #expect(broken.problems.allSatisfy { $0.hasPrefix("triggers.json:") } && !broken.problems.isEmpty)
        try FileManager.default.removeItem(at: url)
        #expect(loader.reload().origin == .none && loader.current == .empty)
    }
}
