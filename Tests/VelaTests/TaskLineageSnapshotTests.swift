import AgentCore
import AppKit
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 家谱那几行的离屏留影:卡、分列(240 宽)、小窗、对话窗口,深浅各一套。给了 VELA_LINEAGE_SHOTS(存图的目录)才跑。
/// 离屏画不出玻璃,底色是垫的一层纯色;只用来看排版
@MainActor
@Suite("家谱离屏留影", .enabled(if: ProcessInfo.processInfo.environment["VELA_LINEAGE_SHOTS"] != nil), .serialized,
       .timeLimit(.minutes(5)))
struct TaskLineageSnapshotTests {
    private typealias Entry = ChatFeed.TaskEntry

    private static func entry(_ id: String, _ instruction: String, _ stage: Entry.Stage, by: String? = nil, at: TimeInterval,
                              waiting: Bool = false) -> Entry {
        let step = waiting ? Entry.Step(tool: ToolActivity.waitStep, note: "在等 2 件", detail: "2 件")
            : Entry.Step(tool: "run_script", note: "退出码 0", callID: "c\(id)", detail: "翻一翻下载目录里的报表")
        return Entry(taskID: id, kind: "desktop", instruction: instruction, stage: stage, worker: "desktop", steps: [step],
                     conclusion: stage == .completed ? "整理好了。" : nil, journalID: "j", dispatchedAt: at, endedAt: stage.isFinished ? at : nil,
                     dispatchedBy: by)
    }

    private static let tasks: [Entry] = [
        entry("p", "整理季度报告。下周一要用", .running, at: 100, waiting: true),
        entry("c1", "查三家竞品的定价和套餐,连历史价格一起列出来\n第二行", .running, by: "p", at: 101),
        entry("c2", "整理销售表", .awaitingApproval, by: "p", at: 102),
        entry("c3", "画趋势图", .completed, by: "p", at: 103),
        entry("q", "核对发票", .completed, at: 90),
        entry("d1", "查三家竞品的定价和套餐,连历史价格一起列出来", .running, by: "q", at: 91),
        entry("d2", "导出明细", .running, by: "q", at: 92),
        entry("r", "清理旧归档", .completed, at: 10),
    ] + (1...23).map { entry("m\($0)", "归档第 \($0) 批", $0 < 22 ? .completed : .running, by: "r", at: 10 + Double($0)) }

    private static func feed() -> ChatFeed {
        let feed = ChatFeed()
        tasks.forEach(feed.updateTask)
        return feed
    }

    private static let actions = ChatTaskActions(approvals: nil, stop: { _ in }, stepDetail: { _, _ in nil })

    @Test("列表(含展开)、分列、小窗", arguments: [true, false])
    func panels(dark: Bool) async throws {
        _ = NSApplication.shared
        let feed = Self.feed()
        try await shoot(TaskListPanel(feed: feed, actions: Self.actions), width: 360, height: 720, dark: dark, name: "list")
        for (name, title) in [("expanded-parent", "任务,整理季度报告"), ("expanded-leftover", "任务,核对发票")] {
            try await shoot(TaskListPanel(feed: feed, actions: Self.actions), width: 360, height: 1_500, dark: dark, name: name, click: title)
        }
        try await shoot(TaskColumnsPanel(feed: feed, actions: Self.actions), width: 1_540, height: 620, dark: dark, name: "columns")
        for taskID in ["p", "q", "c1"] {
            try await shoot(TaskFloatingPanel(feed: feed, taskID: taskID, actions: Self.actions), width: 280, height: 360, dark: dark,
                            name: "floating-\(taskID)")
        }
    }

    @Test("对话窗口宽度下的卡", arguments: [true, false])
    func chatCards(dark: Bool) async throws {
        _ = NSApplication.shared
        let lineage = TaskLineage(Self.feed().tasks)
        // 对话里只有主 Agent 派的卡,等放行不出按钮
        let cards = VStack(alignment: .leading, spacing: 8) {
            ForEach(["p", "q", "r"], id: \.self) { id in
                TaskCardRow(taskID: id, entry: lineage.entry(id), actions: Self.actions, offersApproval: false,
                            kinship: TaskKinship(id, in: lineage))
            }
        }
        .padding(12)
        try await shoot(cards, width: 440, height: 320, dark: dark, name: "chat-cards")
    }

    private func shoot(_ view: some View, width: CGFloat, height: CGFloat, dark: Bool, name: String, click: String? = nil) async throws {
        let directory = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["VELA_LINEAGE_SHOTS"]))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let back = Color(nsColor: dark ? NSColor(white: 0.14, alpha: 1) : NSColor(white: 0.96, alpha: 1))
        let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .top).background(back))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4_000, y: -4_000))
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        if let click {
            try await ChatWindowApprovalProbe.reading {
                var found: ChatWindowApprovalProbe.Item?
                _ = await TestWaits.untilOnMain {
                    host.layoutSubtreeIfNeeded()
                    found = ChatWindowApprovalProbe.items(in: window).first { $0.text.hasPrefix(click) }
                    return found != nil
                }
                ChatWindowApprovalProbe.click(try #require(found, "没找到「\(click)」"), in: window)
            }
        }
        try await Task.sleep(for: .milliseconds(600)) // 开合与排版走完
        host.layoutSubtreeIfNeeded()
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        let data = try #require(picture.representation(using: .png, properties: [:]))
        try data.write(to: directory.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
    }
}
