import Foundation
import Testing
@testable import Vela

/// 入口配置 ~/.vela/triggers.json(ADR-0024 4.10 第 3 条):解析、校验、文件权限、沿用上一份有效的。
@Suite("TriggerConfig", .timeLimit(.minutes(1)))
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

    @Test("hosts:可省;主机名可带端口、转小写;写法错的一次报全(只报位置)")
    func hosts() throws {
        #expect(try parse("{}").get().hosts.isEmpty)
        let config = try parse(#"{"hosts": ["Abc.NGROK.app", "tunnel.example.com:8443", "localhost"]}"#).get()
        #expect(config.hosts == ["abc.ngrok.app", "tunnel.example.com:8443", "localhost"])
        let found = problems(#"{"hosts": ["ok.example", "a/b", "has space", "x.example:", "x.example:99999", ".lead", "a..b", 3, ""]}"#)
        #expect(found == [1, 2, 3, 4, 5, 6, 7, 8].map { "hosts[\($0)] 要是主机名(ASCII 字母、数字、- 和 .,最长 253),可带 :端口,不含 /、空白" })
        #expect(problems(#"{"hosts": "abc.ngrok.app"}"#) == ["hosts 要是字符串数组 […]"])
        let long = String(repeating: "a", count: 254)
        #expect(problems("{\"hosts\": [\"\(long)\"]}").count == 1)
        // LDH:每段 1–63、不以 - 开头结尾;最后一段不能全是数字;端口不写前导零;不收非 ASCII
        for good in ["a-b.example", "xn--abc.example", "host1", "x.example:8443", "a.b2"] {
            #expect(TriggerConfig.isValidHost(good), "\(good)")
        }
        for bad in ["-a.example", "a-.example", "1.2.3.4", "12345", "x.example:080", "x.example:0", "例子.example",
                    String(repeating: "a", count: 64) + ".example", "a_b.example"] {
            #expect(!TriggerConfig.isValidHost(bad), "\(bad)")
        }
        #expect(TriggerConfig.isValidHost(String(repeating: "a", count: 63) + "." + String(repeating: "b", count: 63)))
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
            "webhooks[0] 的 name",  // 不合法的名字不带进提示
            "webhooks[0] 的 secret",  // 名字错了照样查密钥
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
            == ["webhooks[0](x) 的 secret 要是字符串,去掉首尾空白后至少 16 个字符"])
        // 首尾空白不算长度;全是空白也不行
        #expect(problems(#"{"webhooks": [{"name": "x", "instruction": "y", "secret": "  0123456789abcde  "}]}"#).count == 1)
        #expect(problems(#"{"webhooks": [{"name": "x", "instruction": "y", "secret": "                    "}]}"#).count == 1)
        #expect(problems(#"{"webhooks": {"name": "x"}, "schedules": [1]}"#) == ["webhooks 要是数组 […]", "schedules[0] 要是对象 {…}"])
        #expect(problems(#"{"port": 47800.5}"#) == ["port 要是 1024–65535 之间的整数"])
        #expect(problems("[1]") == ["最外层要是一个对象 {…}"])
        #expect(problems("{ nope") == ["不是合法的 JSON"])
    }

    @Test("名字错了照样查其余字段;不合法的名字不带进提示,认不得的字段名去控制字符、截断")
    func keepsCheckingAndSanitizes() {
        let found = problems(#"""
        {"schedules": [{"name": "Bad\nName", "title": "", "at": "9", "weekdays": [9]}],
         "webhooks": [{"name": "ok", "instruction": "x", "secret": "0123456789abcdef", "evil\u0007\u202e\u2028\u2029key_that_is_far_too_long_to_show_in_full": 1}]}
        """#)
        #expect(found.contains("schedules[0] 的 name 要是 1–32 个小写字母、数字、- 或 _,以字母或数字开头"))
        #expect(found.contains("schedules[0] 的 title 要是非空字符串"))
        #expect(found.contains("schedules[0] 要有 instruction(固定的任务说明,非空字符串)"))
        #expect(found.contains { $0.hasPrefix("schedules[0] 的 at 要写成") })
        #expect(found.contains { $0.hasPrefix("schedules[0] 的 weekdays") })
        #expect(!found.contains { $0.contains("Bad") })
        let key = found.first { $0.hasPrefix("webhooks[0](ok) 有认不得的字段") }
        #expect(key == "webhooks[0](ok) 有认不得的字段「evilkey_that_is_far_too_long_to_…」(只认 instruction、name、secret、title)")
    }

    @Test("打印 webhook 项时密钥遮住")
    func secretNotPrinted() throws {
        let config = try parse(#"{"webhooks": [{"name": "gh", "instruction": "x", "secret": "TOPSECRET-0123456789"}]}"#).get()
        #expect(config.webhooks[0].description == "WebhookTrigger(name: gh, title: nil, instruction: x, secret: 已遮住)")
        var dumped = ""
        dump(config, to: &dumped)
        let mirrored = Mirror(reflecting: config.webhooks[0]).children.map { "\($0.label ?? ""):\($0.value)" }.joined()
        for text in [String(describing: config), String(reflecting: config), "\(config.webhooks)",
                     String(reflecting: config.webhooks[0]), dumped, mirrored] {
            #expect(!text.contains("TOPSECRET") && !text.contains("个字符"), "\(text)")
            #expect(text.contains("已遮住"), "\(text)")
        }
    }

    @Test("端口与间隔的边界(经 parse)")
    func boundaries() {
        for port in [1024, 65535] {
            #expect((try? parse("{\"port\": \(port)}").get())?.port == UInt16(port))
        }
        for port in ["1023", "65536", "47800.5"] {
            #expect(problems("{\"port\": \(port)}") == ["port 要是 1024–65535 之间的整数"], "\(port)")
        }
        let schedule = { (every: String) in #"{"schedules": [{"name": "a", "instruction": "x", "every": "\#(every)"}]}"# }
        #expect((try? parse(schedule("5m")).get())?.schedules.first?.spec == .every(minutes: 5))
        #expect((try? parse(schedule("24h")).get())?.schedules.first?.spec == .every(minutes: 1440))
        #expect((try? parse(schedule("1440m")).get())?.schedules.first?.spec == .every(minutes: 1440))
        for bad in ["4m", "1441m", "25h", "0m"] {
            #expect(problems(schedule(bad)).count == 1, "\(bad)")
        }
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

    private let admitAll: (TriggerConfig) -> [String] = { _ in [] }

    private let valid = #"{"schedules": [{"name": "brief", "instruction": "整理日程", "at": "09:00"}]}"#

    @Test("没有文件 = 空配置;合格的整份采用")
    func loadsFile() throws {
        let url = try tempFile(nil)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        #expect(loader.reload(admitting: admitAll) == TriggerConfigLoad(config: .empty, origin: .none, problems: []))
        try Data(valid.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let load = loader.reload(admitting: admitAll)
        #expect(load.origin == .file && load.config.schedules.map(\.name) == ["brief"] && loader.current == load.config)
    }

    @Test("权限不是 600:不采用并提示 chmod;改好后采用")
    func rejectsLoosePermissions() throws {
        let url = try tempFile(valid, mode: 0o644)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        let load = loader.reload(admitting: admitAll)
        #expect(load.origin == .previous && load.config == .empty)
        #expect(load.problems.count == 1 && load.problems[0].contains("644") && load.problems[0].contains("chmod 600"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(loader.reload(admitting: admitAll).origin == .file)
    }

    @Test("改坏了:沿用上一份有效的配置,问题带文件名;删掉文件回到空配置")
    func keepsLastValid() throws {
        let url = try tempFile(valid)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        let good = loader.reload(admitting: admitAll).config
        try Data(#"{"schedules": [{"name": "brief"}]}"#.utf8).write(to: url)
        let broken = loader.reload(admitting: admitAll)
        #expect(broken.origin == .previous && broken.config == good && loader.current == good)
        #expect(broken.problems.allSatisfy { $0.hasPrefix("triggers.json:") } && !broken.problems.isEmpty)
        try FileManager.default.removeItem(at: url)
        #expect(loader.reload(admitting: admitAll).origin == .none && loader.current == .empty)
    }

    @Test("符号链接按目标判:链到 600 的可用;链接本身 600、目标 644 拒")
    func symlinkJudgedByTarget() throws {
        let target = try tempFile(valid)
        defer { try? FileManager.default.removeItem(at: target.deletingLastPathComponent()) }
        let link = target.deletingLastPathComponent().appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(TriggerConfigLoader(url: link).reload(admitting: admitAll).origin == .file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        let load = TriggerConfigLoader(url: link).reload(admitting: admitAll)
        #expect(load.origin == .previous && load.problems.first?.contains("644") == true)
    }

    @Test("断开的符号链接:不当成没有配置,算读不出、沿用上一份")
    func danglingSymlink() throws {
        let target = try tempFile(valid)
        let dir = target.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let loader = TriggerConfigLoader(url: link)
        let good = loader.reload(admitting: admitAll).config
        try FileManager.default.removeItem(at: target)
        let load = loader.reload(admitting: admitAll)
        #expect(load.origin == .previous && load.config == good && load.problems.first?.contains("符号链接") == true)
    }

    @Test("不是普通文件(目录、FIFO)、属主不是自己、超大小上限:都不采用")
    func rejectsOddFiles() throws {
        let url = try tempFile(nil)
        let dir = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        #expect(TriggerConfigLoader(url: url).reload(admitting: admitAll).problems.first?.contains("不是普通文件") == true)
        try FileManager.default.removeItem(at: url)
        #expect(mkfifo(url.path, 0o600) == 0)
        #expect(TriggerConfigLoader(url: url).reload(admitting: admitAll).problems.first?.contains("不是普通文件") == true)  // 不挂住
        try FileManager.default.removeItem(at: url)
        try Data(valid.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #expect(TriggerConfigLoader(url: url, userID: getuid() &+ 1).reload(admitting: admitAll).problems.first?.contains("属主") == true)
        try Data(repeating: 0x20, count: TriggerConfigLoader.maxBytes + 1).write(to: url)
        #expect(TriggerConfigLoader(url: url).reload(admitting: admitAll).problems.first?.contains("KiB") == true)
    }

    @Test("打不开但不是不存在(没权限):算读不出,沿用上一份并提示,不当成没有配置")
    func unreadableKeepsPrevious() throws {
        let url = try tempFile(valid)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        let good = loader.reload(admitting: admitAll).config
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        let load = loader.reload(admitting: admitAll)
        #expect(load.origin == .previous && load.config == good && load.problems.first?.contains("读不出") == true)
    }

    @Test("路由表接不住新配置:整份不采用,沿用上一份,提示带过来")
    func admissionRefuses() throws {
        let url = try tempFile(valid)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let loader = TriggerConfigLoader(url: url)
        #expect(loader.reload(admitting: admitAll).origin == .file)
        try Data(#"{"schedules": [{"name": "other", "instruction": "x", "every": "1h"}]}"#.utf8).write(to: url)
        let load = loader.reload { config in config.schedules.map { "新入口 \($0.eventType) 没有去处" } }
        #expect(load.origin == .previous && load.problems == ["新入口 schedule.other 没有去处"])
        #expect(loader.current.schedules.map(\.name) == ["brief"])
        // 回调在锁外:里面读 current 不会自锁
        #expect(loader.reload { _ in loader.current.schedules.isEmpty ? ["空"] : [] }.origin == .file)
    }
}
