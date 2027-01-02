import AgentCore
import Foundation
import SessionCore

/// 梦境整理一天要看的材料(ADR-0068 第 7 条):用户说的话、主 Agent 每轮最后的回复、当天收尾的任务、读过的网页。
/// 屏幕观察、工具结果全文、Webhook 与插件的正文都不进来——外来的话不能被当成用户说的
public struct DayMaterial: Sendable, Equatable {
    /// 用户的一句话。`number` 从 1 起,改动清单拿它指出处
    public struct Said: Sendable, Equatable {
        public let number: Int
        public let at: Date
        public let text: String

        public init(number: Int, at: Date, text: String) {
            self.number = number
            self.at = at
            self.text = text
        }
    }

    public enum Line: Sendable, Equatable {
        case said(Said)
        case reply(String)
    }

    public struct Task: Sendable, Equatable {
        public let instruction: String
        public let outcome: String
    }

    public struct Page: Sendable, Equatable {
        public let title: String
        public let url: String
    }

    public internal(set) var lines: [Line] = []
    public internal(set) var tasks: [Task] = []
    public internal(set) var pages: [Page] = []
    /// 读不出来、没算进来的会话有几场
    public internal(set) var unread = 0

    public init() {}

    public var said: [Said] {
        lines.compactMap { if case .said(let said) = $0 { said } else { nil } }
    }

    mutating func say(_ text: String, at: Date) {
        lines.append(.said(Said(number: said.count + 1, at: at, text: text)))
    }

    /// 去掉读过的网页
    public mutating func dropPages() { pages = [] }

    /// 接上不在当天对话里的用户原话(旧笔记),排在后面
    public func adding(said more: [(at: Date, text: String)]) -> DayMaterial {
        more.reduce(into: self) { $0.say($1.text, at: $1.at) }
    }
}

extension AgentSessions {
    /// 一段时间里的材料。读不出的会话跳过并记日志
    public func dayMaterial(from start: Date, to end: Date) async -> DayMaterial {
        let inDay = { (event: SessionEvent) in
            let at = Date(timeIntervalSince1970: Double(event.time) / 1000)
            return at >= start && at < end
        }
        var material = DayMaterial()
        for snapshot in await listed().sorted(by: { $0.header.createdAt < $1.header.createdAt }) {
            let kind = snapshot.header.vela?.kind
            guard kind == Self.dialogueKind || kind == Self.taskKind, snapshot.header.createdAt < Int64(end.timeIntervalSince1970 * 1000),
                  store.get(snapshot.header.id) != nil || Self.lastActivity(snapshot) >= start else { continue }
            // 分出来的对话不算带过来的旧事件,否则同一句话算两遍
            guard let events = try? await events(of: snapshot.header.id, ownOnly: true) else {
                DebugLog.write("整理记忆时会话 \(snapshot.header.id) 读不出来,跳过")
                material.unread += 1
                continue
            }
            let today = events.filter(inDay)
            if kind == Self.dialogueKind { Self.collectDialogue(today, into: &material) }
            Self.collectPages(today, into: &material)
            if kind == Self.taskKind, let run = Self.taskRun(of: snapshot, events: events), let end = run.end,
               today.contains(where: { Self.isTaskEnd($0) }) {
                let outcome = end.conclusion ?? "没做成:" + (end.detail ?? end.failureReason ?? "原因不明")
                material.tasks.append(.init(instruction: run.instruction ?? "", outcome: outcome))
            }
        }
        return material.cleaned(by: redacted)
    }

    private static func isTaskEnd(_ event: SessionEvent) -> Bool {
        if case .plugin(let record) = event.data { record.type == VelaRecordType.taskRunEnd.rawValue } else { false }
    }

    /// 用户的话逐句编号;回复只留人说话那一轮的最后一段(定时、Webhook、任务结果开的轮不要:里面多半是转述外来的内容)
    static func collectDialogue(_ events: [SessionEvent], into material: inout DayMaterial) {
        var reply: String?
        var answering = false
        func flush(_ material: inout DayMaterial) {
            if answering, let reply, !reply.isEmpty { material.lines.append(.reply(reply)) }
            reply = nil
        }
        for event in events where event.surfaceOp == .append {
            switch event.data {
            case .userMessage(let message):
                guard case .user = message.source, PluginRosterNote.text(of: message) == nil else { continue }
                flush(&material)
                // 与列表上画哪种行同一个判法:只有人说的那种算
                if case .user(let text, _) = ChatProjection.kind(for: SessionRequestAssembly.text(of: message.content)) {
                    answering = true
                    material.say(text, at: Date(timeIntervalSince1970: Double(event.time) / 1000))
                } else {
                    answering = false
                }
            case .assistantMessage(let data):
                let text = SessionRequestAssembly.reply(from: data.message.content).text
                if !text.isEmpty { reply = text }
            default:
                break
            }
        }
        flush(&material)
    }

    /// 读成了的网页:标题(结果的头一行)与网址,同一页只记一次
    static func collectPages(_ events: [SessionEvent], into material: inout DayMaterial) {
        var asked: [String: String] = [:]
        for event in events where event.surfaceOp == .append {
            switch event.data {
            case .assistantMessage(let data):
                for call in SessionRequestAssembly.reply(from: data.message.content).calls where call.name == "web_fetch" {
                    asked[call.id] = call.string("url")
                }
            case .toolResult(let data):
                guard let url = asked[data.message.toolCallId], data.message.isError != true,
                      !material.pages.contains(where: { $0.url == url }) else { continue }
                let title = SessionRequestAssembly.text(of: data.message.content).prefix { !$0.isNewline }
                material.pages.append(.init(title: String(title.prefix(120)), url: url))
            default:
                break
            }
        }
    }
}

extension DayMaterial {
    fileprivate func cleaned(by redact: (String) -> String) -> DayMaterial {
        var copy = self
        copy.lines = lines.map { line in
            switch line {
            case .said(let said): .said(Said(number: said.number, at: said.at, text: redact(said.text)))
            case .reply(let text): .reply(redact(text))
            }
        }
        copy.tasks = tasks.map { Task(instruction: redact($0.instruction), outcome: redact($0.outcome)) }
        copy.pages = pages.map { Page(title: redact($0.title), url: redact($0.url)) }
        return copy
    }
}
