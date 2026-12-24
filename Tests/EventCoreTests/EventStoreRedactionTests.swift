import Foundation
import GRDB
import Testing
@testable import EventCore

/// 落库前抹密钥(ADR-0023 第 11 节):`EventStore` 构造时可注入 `textRedactor`(nil = 不抹,既有构造不变)。
/// 抹只发生在写进库里的那一份:盖过章的返回值(内存里)仍是原值。这里用本地闭包验机制;
/// 接 `SecretRedactor` 的装配与端到端在 VelaTests(EventCore 不认识 Memory,ADR-0015)。
@Suite("EventStoreRedaction", .timeLimit(.minutes(1)))
struct EventStoreRedactionTests {
    /// 占位符写成与 SecretRedactor 同形的样式,只为断言可读;机制不认识具体字样
    private static let marker = "〔已抹掉的密钥〕"

    /// 测试用抹除器:只认这一个写死的样例密钥,其余逐字不动(断言因此不依赖任何抹除规则的内部行为)
    private static func redact(_ text: String) -> String {
        text.replacingOccurrences(of: "Hunter22abc", with: marker)
    }

    private func store(redacted: Bool = true) throws -> EventStore {
        try EventStore(url: tempURL(), textRedactor: redacted ? Self.redact : nil)
    }

    /// 同一条事件固定发生时刻与盖章时刻:读回的逐字对比不含墙钟(事件只建一次,两个库各落一次)
    private func append(_ store: EventStore, _ event: SourceEvent) throws -> SubscriberEvent {
        try #require(try store.append(event, source: "timer", hops: 0, rootSeq: nil, recordedAt: 10, targets: []))
    }

    @Test("带密钥的事件:库里 summary 与 body 是占位符,盖章返回值(内存里)是原值")
    func redactsOnDiskKeepsStampedOriginal() throws {
        let store = try store()
        let secret = "password=Hunter22abc 请登录"
        let event = SourceEvent(id: "s1", type: "test.tick", summary: secret,
                                body: .object(["instruction": .string(secret), "nested": .array([.string("Hunter22abc")])]))
        let stamped = try append(store, event)
        // 盖过章的返回值(内存里)逐字是原值
        #expect(stamped.summary == secret)
        #expect(stamped.body == event.body)
        // 读回接口(库里那份)是占位符
        let read = try #require(try store.events(in: 1...1).events.first)
        #expect(read.summary == "password=\(Self.marker) 请登录")
        guard case .object(let fields) = read.body,
              case .string(let instruction)? = fields["instruction"],
              case .array(let nested)? = fields["nested"],
              case .string(let inner)? = nested.first else {
            Issue.record("body 形状变了:\(read.body)")
            return
        }
        #expect(instruction == "password=\(Self.marker) 请登录")
        #expect(inner == Self.marker)
    }

    @Test("body 逐字符串叶子抹:键名不动(键名像密钥也不动),嵌套数组里的串也抹,数字 / 布尔 / null 不动")
    func redactsStringLeavesOnly() throws {
        let store = try store()
        let event = SourceEvent(id: "l1", type: "test.tick", body: .object([
            "token": .string("Hunter22abc"),
            "Hunter22abc": .string("plain"), // 键名本身是样例密钥:照样不动
            "count": .number(3),
            "fraction": .number(1.5),
            "on": .bool(true),
            "nothing": .null,
            "list": .array([.string("a Hunter22abc b"), .number(2), .bool(false)]),
        ]))
        _ = try append(store, event)
        let read = try #require(try store.events(in: 1...1).events.first) // 库里那份,不是盖章返回值
        guard case .object(let fields) = read.body else {
            Issue.record("body 不是对象:\(read.body)")
            return
        }
        #expect(fields["token"] == .string(Self.marker))
        #expect(fields["Hunter22abc"] == .string("plain"))
        #expect(fields["count"] == .number(3))
        #expect(fields["fraction"] == .number(1.5))
        #expect(fields["on"] == .bool(true))
        #expect(fields["nothing"] == .null)
        #expect(fields["list"] == .array([.string("a \(Self.marker) b"), .number(2), .bool(false)]))
    }

    @Test("没有密钥:接与不接抹除器读回逐字相同;多字节中文与 emoji 不被切坏")
    func passthroughIdentical() throws {
        let with = try store()
        let without = try store(redacted: false)
        let event = SourceEvent(id: "p1", type: "test.tick",
                                summary: "汉语句子 🎙️ 与 emoji,数字 12345,普通 token 一词",
                                body: .object(["note": .string("中文 🎵 文本"), "token": .string("abc"),
                                               "deep": .array([.string("层 🌙")])]))
        _ = try append(with, event)
        _ = try append(without, event)
        let fromRedacting = try with.events(in: 1...1).events
        let fromPlain = try without.events(in: 1...1).events
        #expect(fromRedacting == fromPlain)
    }

    @Test("程序写的编号按名单不抹:缺省名单为空;只认名单里那类事件的那个正文字段")
    func programFieldsKept() throws {
        let body = JSON.object(["by": .string("Hunter22abc"), "text": .string("Hunter22abc")])
        func stored(_ type: String, _ programFields: [ProgramField]) throws -> JSON {
            let store = try EventStore(url: tempURL(), textRedactor: Self.redact, programFields: programFields)
            _ = try append(store, SourceEvent(id: "k", type: type, body: body))
            return try #require(try store.events(in: 1...1).events.first).body
        }
        let list = [ProgramField(type: "job.*", field: "by")]
        let masked = JSON.object(["by": .string(Self.marker), "text": .string(Self.marker)])
        #expect(try stored("job.a.notice", []) == masked)
        #expect(try stored("test.tick", list) == masked)
        #expect(try stored("job.a.notice", list) == .object(["by": .string("Hunter22abc"), "text": .string(Self.marker)]))
    }

    @Test("经 hub 收下的事件:返回原值;读回接口是占位符(节点取件读的正是库里这一份)")
    func hubReceiveKeepsOriginal() async throws {
        let store = try store()
        let hub = EventHub(store: store, routes: RouteTable(nodes: [:], routes: [Route(from: "test.tick", to: "n")]))
        let summary = "密钥 Hunter22abc 在配置里"
        let stamped = try #require(await hub.receive(
            SourceEvent(id: "h1", type: "test.tick", summary: summary,
                        body: .object(["said": .string("密码是 Hunter22abc")])), from: "timer"))
        #expect(stamped.summary == summary)
        #expect(stamped.body == .object(["said": .string("密码是 Hunter22abc")]))
        let read = try #require(try store.events(in: stamped.seq...stamped.seq).events.first)
        #expect(read.summary == "密钥 \(Self.marker) 在配置里")
        #expect(read.body == .object(["said": .string("密码是 \(Self.marker)")]))
    }
}
