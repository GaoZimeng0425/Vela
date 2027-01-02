import AgentCore
import EventCore
import Foundation
import Memory
import Session
import Testing
import TestTempRoot
@testable import Vela

/// 梦境(ADR-0068):漏一天、断一次之后还补得回来;内置的定时改得动、删不掉
@MainActor
@Suite("梦境", .timeLimit(.minutes(5)))
struct DreamerTests {
    /// 第几次请求失败由测试定;其余交一份写得对的回复
    private final class Model: LanguageModel, @unchecked Sendable {
        private let lock = NSLock()
        private var failing: Set<Int>
        private(set) var asked: [String] = []
        /// 第一步报要动哪几页,与第二步交的页;第二步以 nil 当没交
        var topics = "", page: String?
        /// 说写长了之后再交的页
        var shorter: String?
        init(failing: Set<Int>) { self.failing = failing }

        func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
            let (number, text) = lock.withLock { () -> (Int, String) in
                asked.append("\(request.items)")
                if request.system == DreamPrompt.topicSystem {
                    return (asked.count, (asked.last?.contains("写长了") == true ? shorter : nil) ?? page ?? "")
                }
                return (asked.count, """
                <day>
                第 \(asked.count) 篇
                </day>
                <changes>[{"action":"add","file":"user","line":"偏好第 \(asked.count) 种","said":1}]</changes>
                \(topics)
                """)
            }
            return AsyncThrowingStream {
                if failing.contains(number) { return $0.finish(throwing: URLError(.notConnectedToInternet)) }
                $0.yield(.done(AssistantMessage(text: text)))
                $0.finish()
            }
        }
    }

    @Test("断在第二天:第一天留着,下次从第二天接着做,不重做、不漏;没说过话的日子不请求;提示点开是那一篇")
    func resumesFromTheFailedDay() async throws {
        let root = TestTempRoot.url.appendingPathComponent("dreamer-\(UUID().uuidString)")
        let store = MemoryStore(directory: root)
        let longTerm = LongTermMemory(directory: root)
        let calendar = ScheduleDay.gregorian(.current)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 3)))
        let talked = ["2026-12-15", "2026-12-17", "2026-12-19"]
        let model = Model(failing: [2, 3]) // 第二天的两次都没成
        var said: [(String, URL?)] = []
        let dreamer = Dreamer(.init(store: store, longTerm: longTerm, material: { start, _ in
            talked.contains(ScheduleDay(start, calendar: calendar).text) ? DayMaterial().adding(said: [(start, "我喜欢这样")]) : DayMaterial()
        }, model: model, limit: { 10_000 }, isBusy: { false }, say: { said.append(($0, $1)) }), retryAfter: .zero, now: { now })

        await dreamer.run()
        #expect(store.dreamtDays() == ["2026-12-15"])
        #expect(said.count == 2 && said[1].0.contains("12 月 17 日"))
        await dreamer.run()
        #expect(store.dreamtDays() == talked)
        #expect(model.asked.count == 5)
        #expect(longTerm.render().contains("偏好第 1 种") && longTerm.render().contains("偏好第 5 种"))
        #expect(said.last?.1 == store.url(ofDay: "2026-12-19"))
        await dreamer.run()
        #expect(model.asked.count == 5 && said.count == 3)
    }

    @Test("主题页:第二步拿得到那一页现在的正文,写回原来的标题;第二步没成,当天那一篇照写")
    func topicPages() async throws {
        let root = TestTempRoot.url.appendingPathComponent("dreamer-\(UUID().uuidString)")
        let store = MemoryStore(directory: root)
        let longTerm = LongTermMemory(directory: root)
        try longTerm.dream([], pages: [TopicPage(title: "Vela 记忆", body: "还在想分几层。")], said: [], day: "2026-12-10")
        let calendar = ScheduleDay.gregorian(.current)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 3)))
        let model = Model(failing: [4, 5]) // 第二天的第二步两次都没成
        model.topics = #"<topics>[{"title":"vela 记忆"},{"why":"写坏的"},{"title":"VELA 记忆"}]</topics>"#
        model.page = #"<page title="Vela 记忆">定了分三层。</page><page title="没报的">x</page>"#
        let dreamer = Dreamer(.init(store: store, longTerm: longTerm, material: { start, _ in
            start >= now.addingTimeInterval(-2 * 86400 - 3 * 3600) ? DayMaterial().adding(said: [(start, "分三层")]) : DayMaterial()
        }, model: model, limit: { 10_000 }, isBusy: { false }, say: { _, _ in }), retryAfter: .zero, now: { now })
        await dreamer.run()
        #expect(model.asked[1].contains("还在想分几层") && !model.asked[1].contains("更新:2026-12-10"))
        #expect(model.asked[2].contains("第 1 篇"))
        #expect(store.entry(id: "Vela 记忆")?.line == "定了分三层。" && store.entry(id: "没报的") == nil)
        #expect(store.dreamtDays() == ["2026-12-18", "2026-12-19"])
        #expect(store.entry(id: "2026-12-19")?.body.contains("主题页没写:Vela 记忆(请求没成)") == true)
    }

    @Test("主题页写长了:拿着写好的那份请它收短再写进去,不整页丢掉")
    func longTopicPageIsShortened() async throws {
        let root = TestTempRoot.url.appendingPathComponent("dreamer-\(UUID().uuidString)")
        let store = MemoryStore(directory: root)
        let calendar = ScheduleDay.gregorian(.current)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 3)))
        let model = Model(failing: [])
        model.topics = #"<topics>[{"title":"Vela 插件"}]</topics>"#
        model.page = "<page title=\"Vela 插件\">Slack 接好了。" + String(repeating: "细", count: TopicPage.limit) + "</page>"
        model.shorter = #"<page title="Vela 插件">Slack 接好了,收短过。</page>"#
        let dreamer = Dreamer(.init(store: store, longTerm: LongTermMemory(directory: root), material: { start, _ in
            start >= now.addingTimeInterval(-86400 - 3 * 3600) ? DayMaterial().adding(said: [(start, "接 Slack")]) : DayMaterial()
        }, model: model, limit: { 10_000 }, isBusy: { false }, say: { _, _ in }), retryAfter: .zero, now: { now })
        await dreamer.run()
        #expect(model.asked.count == 3 && model.asked.last?.contains("Slack 接好了。细细") == true)
        #expect(store.entry(id: "Vela 插件")?.line == "Slack 接好了,收短过。")
    }

    @Test("主题页的标题带着文件名里不能用的字:换掉再建,不整页丢掉")
    func slashInTopicTitle() async throws {
        let root = TestTempRoot.url.appendingPathComponent("dreamer-\(UUID().uuidString)")
        let store = MemoryStore(directory: root)
        let calendar = ScheduleDay.gregorian(.current)
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 3)))
        let model = Model(failing: [])
        model.topics = #"<topics>[{"title":"Slack/Gmail 插件"}]</topics>"#
        model.page = #"<page title="Slack-Gmail 插件">接好了。</page>"#
        let dreamer = Dreamer(.init(store: store, longTerm: LongTermMemory(directory: root), material: { start, _ in
            start >= now.addingTimeInterval(-86400 - 3 * 3600) ? DayMaterial().adding(said: [(start, "接 Slack")]) : DayMaterial()
        }, model: model, limit: { 10_000 }, isBusy: { false }, say: { _, _ in }), retryAfter: .zero, now: { now })
        await dreamer.run()
        #expect(model.asked.last?.contains("主题页「Slack-Gmail 插件」") == true)
        #expect(store.entry(id: "Slack-Gmail 插件")?.line == "接好了。")
    }

    @Test("请求发给主 Agent 指定的模型;指了用不了就报错,一条也不发给别家")
    func followsMainModel() async throws {
        let wire = Wire()
        let models = ModelRuntime(config: Fixtures.config(), keys: try Fixtures.resolver(otherKey: nil), transport: wire.transport,
                                  watch: { _ in }, wrapping: { $0 })
        let model = Dreamer.model(in: models)
        let request = ModelRequest(system: "s", items: [.user("今天说的话")])
        models.mainChoice = AgentModelChoice(model: "智谱/text")
        _ = try await model.complete(request)
        #expect(wire.drain().map(\.model) == ["text"])
        models.mainChoice = AgentModelChoice(model: "别家/eyes")
        await #expect(throws: ModelChoiceUnusable.self) { try await model.complete(request) }
        #expect(wire.drain().isEmpty)
    }

    @Test("内置的定时:没写就是每天 03:00;能改时刻、暂停,存了读得回;不能删、不能改成别的")
    func builtinSchedule() throws {
        let config = try TriggerConfig.parse(Data("{}".utf8)).get()
        #expect(config.allSchedules.map(\.eventType) == ["dream.due"])
        func apply(_ request: ScheduleRequest) -> Result<TriggerConfig?, ScheduleRefusal> {
            ScheduleChange.apply(request, to: config, now: Date(), calendar: .current, redelivered: false)
        }
        let moved = try #require(try apply(.update(name: "dream", title: nil, instruction: nil, spec: .daily(hour: 1, minute: 30, weekdays: []))).get())
        #expect(try TriggerConfig.parse(TriggerConfig.fileData(moved)).get() == moved && moved.dream.spec == .daily(hour: 1, minute: 30, weekdays: []))
        let paused = try #require(try apply(.setPaused(name: "dream", paused: true)).get())
        #expect(try TriggerConfig.parse(TriggerConfig.fileData(paused)).get().dream.paused)
        #expect(throws: ScheduleRefusal.self) { try apply(.delete(name: "dream")).get() }
        #expect(throws: ScheduleRefusal.self) { try apply(.update(name: "dream", title: nil, instruction: "别的", spec: nil)).get() }
    }

    @Test("到点的那件只送梦境,不送主 Agent;用户自己的表没提也补上")
    func routes() {
        for table in [BuiltinRoutes.table, DreamRoutes.completing(RouteTable(nodes: [:], routes: []))] {
            #expect(table.targets(forType: "dream.due", source: "schedule") == ["dream"])
        }
    }
}
