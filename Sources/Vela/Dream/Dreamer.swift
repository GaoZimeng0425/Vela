import AgentCore
import Foundation
import Memory
import Session

/// 梦境(ADR-0068):把昨天为止还没整理的日子一天一天整理——筛材料、请模型写当天一篇与改动清单,有主题页要动再请求一次,
/// 程序把关后改长期记忆与主题页、最后写那一篇。那一篇在就算做完;中途断了,下次从那一天重来
@MainActor
final class Dreamer {
    struct Parts {
        let store: MemoryStore
        let longTerm: LongTermMemory
        let material: @Sendable (Date, Date) async -> DayMaterial
        let model: any LanguageModel
        /// 一次请求最多放几个字
        let limit: @MainActor () -> Int
        /// 主 Agent 在跑,或有没结束的任务
        let isBusy: @MainActor () -> Bool
        /// 对话窗口里说一声;给了地址的点开是那一篇
        let say: @MainActor (String, URL?) -> Void
    }

    /// 头一次往前补几天
    static let firstDays = 7
    /// 最多补多少天:再早的会话记录已经清掉了
    static let maximumDays = AgentSessions.retentionDays
    /// 认主题时看最近几天的小结
    static let recentDays = 6
    /// 当天那一篇末尾由程序写的那一节
    nonisolated static let changesTitle = "记忆的改动"
    /// 等空闲最多等多久,等不到就下一晚再补
    static let longestWait: TimeInterval = 6 * 3600
    static let waitStep: Duration = .seconds(30)
    /// 一次请求最多多久
    static let requestTimeout: Duration = .seconds(600)

    fileprivate let parts: Parts
    private let now: () -> Date
    /// 请求没成,隔多久再试:凌晨被唤醒、刚开盖时网络还没连上
    private let retryAfter: Duration
    private var isRunning = false
    /// 做完一次(成没成都叫):开着的「记忆」那一格跟着刷新
    var onFinished: @MainActor () -> Void = {}

    init(_ parts: Parts, retryAfter: Duration = .seconds(60), now: @escaping () -> Date = Date.init) {
        self.parts = parts
        self.retryAfter = retryAfter
        self.now = now
    }

    /// 做一次。`asked`:用户自己叫的(`/dream`),没事可做、没有改动也回一句
    func run(asked: Bool = false) async {
        guard !isRunning else {
            if asked { parts.say("梦境正在做,做完会在这里说", nil) }
            return
        }
        isRunning = true
        defer {
            isRunning = false
            onFinished()
        }
        let days = pendingDays()
        // 记下从哪天开始:一篇都还没写成时失败了,窗口往后移也不丢那一天
        if parts.store.dreamtDays().isEmpty, let first = days.first { parts.store.rememberFirstDay(first) }
        guard !days.isEmpty else {
            if asked { parts.say("到昨天为止都整理过了,今天的今晚做", nil) }
            return
        }
        if asked { parts.say("开始整理昨天为止的聊天记录,做完会在这里说", nil) }
        var total = DreamCounts()
        var written: [(day: String, changed: Bool)] = []
        var problem: String?
        for day in days {
            guard await waitForIdle() else {
                problem = "一直有事在做,还有几天没整理,今晚再补"
                break
            }
            do {
                guard let counts = try await dream(day) else { continue } // 那天没说过话
                total = total + counts
                written.append((day, !counts.isEmpty))
            } catch {
                DebugLog.write("梦境 \(day) 没做成:\(error)")
                problem = "\(Self.spoken(day)) 那天没整理成(\(Self.reason(error))),下一次再补"
                break // 一天一天来:跳过它,以后就不会再回头补
            }
        }
        report(total, written: written, problem: problem, asked: asked)
    }

    // MARK: - 哪几天

    /// 还没整理的日子,从早到晚,到昨天为止;今天还没过完,不做
    func pendingDays() -> [String] {
        let calendar = ScheduleDay.gregorian(.current)
        let today = calendar.startOfDay(for: now())
        let last = parts.store.dreamtDays().last
        let first = last == nil ? parts.store.firstDay() : nil
        let back = last == nil && first == nil ? Self.firstDays : Self.maximumDays
        return (1...back).reversed().compactMap { calendar.date(byAdding: .day, value: -$0, to: today) }
            .map { ScheduleDay($0, calendar: calendar).text }.filter { $0 > (last ?? "") && $0 >= (first ?? "") }
    }

    // MARK: - 做一天

    /// 整理一天;那天用户没说过话返回 nil,不请求模型
    private func dream(_ day: String) async throws -> DreamCounts? {
        let calendar = ScheduleDay.gregorian(.current)
        guard let noon = Self.noon(of: day), let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: noon)) else { return nil }
        var material = await parts.material(calendar.startOfDay(for: noon), end)
        guard !material.said.isEmpty else { return nil }
        if parts.store.dreamtDays().isEmpty { material = material.adding(said: oldNotes()) } // 头一次把旧笔记也读了
        let memory = try parts.longTerm.draft()
        let weekday = ["日", "一", "二", "三", "四", "五", "六"][calendar.component(.weekday, from: noon) - 1]
        let named = "\(day)(周\(weekday))"
        let entries = parts.store.entries()
        let topics = entries.filter { $0.kind == .page }
        let recent = entries.filter { $0.kind == .day && $0.id < day }.suffix(Self.recentDays)
        let request = DreamPrompt.request(day: named, memory: memory, topics: topics, recent: Array(recent), material: material, limit: parts.limit())
        let reply = try await ask(DreamPrompt.system, request, DreamReply.init(parsing:))
        let (pages, missed, merging) = await write(reply.topics, day: named, existing: topics, recent: Array(recent), material: material)
        let outcome = try parts.longTerm.dream(reply.changes, pages: pages, merging: merging, said: Set(material.said.map(\.number)), day: day)
        // 长期记忆与主题页先改好再写这一篇:断在中间,下次重做这一天,已经加过的那几行会被认出来
        try parts.store.saveDay(.init(day: day, writtenAt: now(), counts: outcome.counts,
                                      body: Self.body(reply.article, outcome: outcome, missed: missed, unread: material.unread,
                                                      said: material.said)))
        return outcome.counts
    }

    /// 要动的那几页请模型写好。没写成就先不动,标题记进 `missed`:当天那一篇照写,后面几晚看得到它,会再补
    private func write(_ topics: [DreamTopic], day: String, existing: [MemoryEntry], recent: [MemoryEntry],
                       material: DayMaterial) async -> (pages: [TopicPage], missed: [String], merging: [String: [String]]) {
        // 大小写不同的算同一页;用原来的标题
        let named = topics.map { DreamTopic(title: TopicPage.fileSafe(title: $0.title), why: $0.why, merge: $0.merge) }
        var pages = named.reduce(into: [(topic: DreamTopic, text: String)]()) { pages, topic in
            guard !pages.contains(where: { $0.topic.title.caseInsensitiveCompare(topic.title) == .orderedSame }) else { return }
            let found = existing.first { $0.id.caseInsensitiveCompare(topic.title) == .orderedSame }
            pages.append((DreamTopic(title: found?.id ?? topic.title, why: topic.why, merge: topic.merge),
                          found.map { TopicPage($0).body } ?? ""))
        }
        guard !pages.isEmpty else { return ([], [], [:]) }
        let merging = Self.merging(pages.map(\.topic), existing: existing)
        // 要并进来的旧页一起给它看
        pages = pages.map { page in
            let old = (merging[page.topic.title] ?? []).compactMap { title in existing.first { $0.id == title } }
                .map { "\n\n(下面是要并进这一页的旧页「\($0.id)」)\n" + TopicPage($0).body }
            return (page.topic, page.text + old.joined())
        }
        let request = DreamPrompt.topicRequest(day: day, pages: pages, recent: recent, material: material, limit: parts.limit())
        do {
            let written = try await ask(DreamPrompt.topicSystem, request) { text in
                TopicPage.parse(text).filter { page in pages.contains { $0.topic.title == page.title } }
            }
            return (await shortened(written), [], merging)
        } catch {
            DebugLog.write("梦境 \(day) 的主题页没写成:\(error)")
            return ([], pages.map(\.topic.title), [:])
        }
    }

    /// 写长了的拿着写好的那份再请它收短一次:整页丢掉的话,那一天的进展就进不了主题页。
    /// 没收成的照旧交出去,由写盘那一步挡下并记进当天那一篇
    private func shortened(_ pages: [TopicPage]) async -> [TopicPage] {
        let long = pages.filter { $0.body.count > TopicPage.limit }
        guard !long.isEmpty else { return pages }
        do {
            let shorter = try await ask(DreamPrompt.topicSystem, DreamPrompt.shortenRequest(long), TopicPage.parse)
            return pages.map { page in
                guard page.body.count > TopicPage.limit else { return page }
                return shorter.first { $0.title == page.title && !$0.body.isEmpty } ?? page
            }
        } catch {
            DebugLog.write("主题页没收短:\(error)")
            return pages
        }
    }

    /// 并页只认这几条:页多到目录列不下了;并掉的是已有的页、今晚没在单独改、也没并给别处
    static func merging(_ topics: [DreamTopic], existing: [MemoryEntry]) -> [String: [String]] {
        guard existing.count > MemoryCatalog.pageLimit else { return [:] }
        var taken = Set(topics.map { $0.title.lowercased() })
        return topics.reduce(into: [:]) { result, topic in
            let sources = (topic.merge ?? []).compactMap { name -> String? in
                guard let found = existing.first(where: { $0.id == name }), taken.insert(name.lowercased()).inserted else { return nil }
                return found.id
            }
            if !sources.isEmpty { result[topic.title] = Array(sources.prefix(TopicPage.mergedAtOnce)) }
        }
    }

    private func oldNotes() -> [(at: Date, text: String)] {
        parts.store.entries().filter { $0.kind == .note }.map { entry in
            // 正文在头部字段后面的空行之后
            let text = entry.body.components(separatedBy: "\n\n").dropFirst().joined(separator: "\n")
            return (entry.date, "(\(ScheduleDay(entry.date, calendar: .current).text) 让 Vela 记下的)" + text)
        }
    }

    /// 请求模型;写得不合样子、连不上的再试一次
    private func ask<T: Sendable>(_ system: String, _ text: String, _ parse: (String) throws -> T) async throws -> T {
        do {
            return try parse(await request(system, text))
        } catch {
            try Task.checkCancellation()
            DebugLog.write("梦境的请求没成,再试一次:\(error)")
            try await Task.sleep(for: retryAfter)
            return try parse(await request(system, text))
        }
    }

    private func request(_ system: String, _ text: String) async throws -> String {
        let model = parts.model
        let request = ModelRequest(system: system, items: [.user(text)])
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await model.complete(request).text }
            group.addTask {
                try await Task.sleep(for: Self.requestTimeout)
                throw LongTermRejected(description: "模型超过 10 分钟没答完")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    private func waitForIdle() async -> Bool {
        let deadline = now().addingTimeInterval(Self.longestWait)
        while parts.isBusy() {
            guard now() < deadline, (try? await Task.sleep(for: Self.waitStep)) != nil else { return false }
        }
        return true
    }

    // MARK: - 写给人看的

    /// 当天那一篇的正文:模型写的,后面由程序列出长期记忆的每处改动、理由与出处
    static func body(_ article: String, outcome: DreamOutcome, missed: [String] = [], unread: Int = 0,
                     said: [DayMaterial.Said]) -> String {
        let article = unread > 0 ? article + "\n\n(有 \(unread) 场会话读不出来,这一篇没算上)" : article
        let quotes = Dictionary(said.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        func source(_ change: DreamChange) -> String {
            let why = change.why.map { "。" + $0 } ?? ""
            guard let quote = change.said.flatMap({ quotes[$0] }) else { return why }
            let text = quote.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return why + "(你在 \(MessageTime.stamp(quote.at)) 说:「\(text.prefix(60))\(text.count > 60 ? "…" : "")」)"
        }
        let done = outcome.done.map { "- \($0.text)\(source($0.change))" } + outcome.pages.map { "- 主题页「\($0)」更新了" }
            + outcome.absorbed.sorted { $0.key < $1.key }.map { "- 主题页「\($0.key)」并进了「\($0.value)」" }
        let skipped = outcome.skipped.map { "- 没做(\($0.reason)):\($0.change.line ?? $0.change.old ?? "")" }
            + (outcome.skippedPages + missed.map { "\($0)(请求没成)" }).map { "- 主题页没写:\($0)" }
        guard !(done + skipped).isEmpty else { return article }
        return article + "\n\n## \(changesTitle)\n" + (done + skipped).joined(separator: "\n")
    }

    private func report(_ total: DreamCounts, written: [(day: String, changed: Bool)], problem: String?, asked: Bool) {
        let days = written.count > 1 ? "(整理了 \(written.count) 天)" : ""
        if let shown = written.last(where: \.changed) {
            parts.say("昨晚的梦境:\(total.text)\(days)", parts.store.url(ofDay: shown.day))
        } else if asked, problem == nil {
            parts.say("梦境做完了,\(total.text)\(days)", written.last.map { parts.store.url(ofDay: $0.day) })
        }
        if let problem { parts.say("梦境:\(problem)", nil) }
    }

    private static func reason(_ error: any Error) -> String {
        (error as? LongTermRejected)?.description ?? error.localizedDescription
    }

    /// 「12 月 31 日」
    private static func spoken(_ day: String) -> String {
        ScheduleDay(text: day).map { "\($0.month) 月 \($0.day) 日" } ?? day
    }

    private static func noon(of day: String) -> Date? {
        ScheduleDay(text: day).flatMap {
            ScheduleDay.gregorian(.current).date(from: DateComponents(year: $0.year, month: $0.month, day: $0.day, hour: 12))
        }
    }
}

extension Dreamer {
    /// 组装根用:接上真的会话记录、决策模型与对话窗口
    static func live(store: MemoryStore, longTerm: LongTermMemory, sessions: AgentSessions, models: ModelRuntime, usageDays: UsageDays,
                     feed: ChatFeed, isBusy: @escaping @MainActor () -> Bool) -> Dreamer {
        // 这次请求不进会话记录,用量在这里记一笔(ADR-0071)
        let model = MeteredModel(inner: Self.model(in: models)) { usage in
            let name = models.modelName(for: models.mainChoice) ?? ""
            Task { await usageDays.add(usage, model: name, use: .dream) }
        }
        return Dreamer(Parts(store: store, longTerm: longTerm, material: { await sessions.dayMaterial(from: $0, to: $1) }, model: model,
                             limit: { models.contextWindow(for: models.mainChoice) / 2 }, isBusy: isBusy,
                             say: { [weak feed] in feed?.addNotice($0, opens: $1) }))
    }

    /// 梦境请求跟主 Agent 实际指定的模型(ADR-0047):指了用不了就报错,不退回全局
    static func model(in models: ModelRuntime) -> any LanguageModel { models.model { models.mainChoice } }

    /// 最近整理的那一篇(设置「记忆」页)
    var last: (summary: String, url: URL)? {
        parts.store.lastDream().map { ($0.summary, parts.store.url(ofDay: $0.day)) }
    }
}
