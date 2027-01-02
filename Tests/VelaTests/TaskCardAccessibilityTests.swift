import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 任务卡与轮组头:点得到的地方够大(苹果规范 accessibility.md › Mobility:macOS 最小 20×20),读屏念得全
@MainActor
@Suite("任务卡与组头的点击区", .serialized, .windowTurn, .timeLimit(.minutes(5)))
struct TaskCardAccessibilityTests {
    private final class Stopped { var ids: [String] = [] }

    /// 放进一扇全透明的窗口:没排进屏幕的窗口不把点击交给 SwiftUI 的按钮
    static func withWindow(_ view: some View, width: CGFloat = 360, _ body: @MainActor (NSWindow) async throws -> Void) async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width))
        host.layoutSubtreeIfNeeded()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        try await ChatWindowApprovalProbe.reading { try await body(window) }
    }

    /// 等读屏看得到这一件
    static func item(_ window: NSWindow, _ matches: @escaping (String) -> Bool) async throws -> ChatWindowApprovalProbe.Item {
        var found: ChatWindowApprovalProbe.Item?
        _ = await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(50)) {
            window.contentView?.layoutSubtreeIfNeeded()
            found = ChatWindowApprovalProbe.items(in: window).first { matches($0.text) }
            return found != nil
        }
        return try #require(found, "\(ChatWindowApprovalProbe.items(in: window).map(\.text))")
    }

    private func card(stop: (@MainActor (String) -> Void)?) -> TaskCardRow {
        TaskCardRow(taskID: "t", entry: .init(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: .running),
                    actions: ChatTaskActions(approvals: nil, stop: stop, stepDetail: { _, _ in nil }))
    }

    @Test("停止键点得到的范围不小于 20×20,四个角都点得动;卡片没有因此变高")
    func stopButton() async throws {
        let stopped = Stopped()
        try await Self.withWindow(card { stopped.ids.append($0) }) { window in
            let stop = try await Self.item(window) { $0 == "停止任务 t" }
            #expect(stop.frame.width >= 20 && stop.frame.height >= 20, "\(stop.frame)")
            let corners = [(-9.0, -9.0), (9.0, -9.0), (-9.0, 9.0), (9.0, 9.0)]
            for (x, y) in corners {
                let spot = CGRect(x: stop.frame.midX + x, y: stop.frame.midY + y, width: 0, height: 0)
                ChatWindowApprovalProbe.click(.init(text: "", frame: spot, isEnabled: true), in: window)
            }
            #expect(stopped.ids == ["t", "t", "t", "t"])
            let bare = NSHostingView(rootView: card(stop: nil).frame(width: 360))
            bare.layoutSubtreeIfNeeded()
            #expect(window.contentView?.fittingSize.height == bare.fittingSize.height)
        }
    }

    @Test("家谱那几行小字并在标题那一句里,读屏不念两遍;「停止这 N 件」单独读得到、按得动")
    func kinshipReadOnce() async throws {
        let stopped = Stopped()
        var parent = ChatFeed.TaskEntry(taskID: "p", kind: "desktop", instruction: "整理季度报告", stage: .running)
        parent.dispatchedAt = 1
        let mine = ChatFeed.TaskEntry(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: .completed, dispatchedBy: "p")
        let child = ChatFeed.TaskEntry(taskID: "c", kind: "desktop", instruction: "导出明细", stage: .running, dispatchedBy: "t")
        let lineage = TaskLineage(["p": parent, "t": mine, "c": child])
        let card = TaskCardRow(taskID: "t", entry: mine, actions: ChatTaskActions(approvals: nil, stop: { stopped.ids.append($0) },
                                                                                  stepDetail: { _, _ in nil }),
                               kinship: TaskKinship("t", in: lineage))
        try await Self.withWindow(card) { window in
            let button = try await Self.item(window) { $0 == "停止这 1 件" }
            let texts = ChatWindowApprovalProbe.items(in: window).map(\.text)
            #expect(texts.filter { $0.contains("由「整理季度报告」派出") }.count == 1, "\(texts)")
            #expect(texts.filter { $0.contains("它派出的还有 1 件没做完") }.count == 1, "\(texts)")
            ChatWindowApprovalProbe.click(button, in: window)
            #expect(stopped.ids == ["t"])
        }
    }

    @Test("「停止这 N 件」那几行只在卡上缩进一级,浮窗里与上面对齐")
    func leftoverIndent() async throws {
        var mine = ChatFeed.TaskEntry(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: .completed)
        mine.dispatchedAt = 1
        let child = ChatFeed.TaskEntry(taskID: "c", kind: "desktop", instruction: "导出明细", stage: .running, dispatchedBy: "t")
        let kinship = TaskKinship("t", in: TaskLineage(["t": mine, "c": child]))
        var left: [Bool: CGFloat] = [:]
        for onCard in [true, false] {
            try await Self.withWindow(TaskLeftoverLine(kinship: kinship, stop: {}, onCard: onCard)
                .frame(maxWidth: .infinity, alignment: .leading), width: 160) { window in
                    let button = try await Self.item(window) { $0 == "停止这 1 件" }
                    left[onCard] = button.frame.minX - window.frame.minX
                }
        }
        #expect(try #require(left[true]) - #require(left[false]) == ActivityMetrics.childInset, "\(left)")
    }

    @Test("「停止这 N 件」和那句话并排时,件数那半句写得全、后面还看得出有名字")
    func leftoverSentenceWhole() async throws {
        let mine = ChatFeed.TaskEntry(taskID: "t", kind: "desktop", instruction: "清理桌面", stage: .completed)
        let child = ChatFeed.TaskEntry(taskID: "c", kind: "desktop", instruction: "导出今年全部的报销明细表", stage: .running,
                                       dispatchedBy: "t")
        let kinship = TaskKinship("t", in: TaskLineage(["t": mine, "c": child]))
        let head = try #require(kinship.leftover).count + ":…"
        let need = NSHostingView(rootView: Text(head).font(DesignTokens.Typography.body).fixedSize()).fittingSize.width
        for width in stride(from: CGFloat(216), through: 248, by: 4) {
            let view = TaskLeftoverLine(kinship: kinship, stop: {}, onCard: false).frame(maxWidth: .infinity, alignment: .leading)
            try await Self.withWindow(view, width: width) { window in
                let button = try await Self.item(window) { $0 == "停止这 1 件" }
                let sentence = try await Self.item(window) { $0.hasPrefix("它派出的还有") }
                if abs(button.frame.midY - sentence.frame.midY) < button.frame.height / 2 {
                    // 量出来的宽取过整,留 2pt
                    #expect(sentence.frame.width >= need - 2, "宽 \(width):\(sentence.frame.width) < \(need)")
                }
            }
        }
    }

    @Test("轮的组头、工具组头、步骤行:点得到的高度不小于 20pt")
    func headers() async throws {
        let feed = ChatFeed()
        let kinds: [ChatFeed.Kind] = [
            .user("看看桌面", .text),
            .tool(callID: "a", name: "look", summary: "一", status: .ok("")), .tool(callID: "b", name: "look", summary: "二", status: .ok("")),
            .assistant("看完了"),
        ]
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        try await ChatWindowApprovalProbe.run(feed: feed) { probe in
            let turn = try await Self.item(probe.window) { $0.hasSuffix("展开这一轮的过程") }
            // 点字下面那条空档(离细线 3pt):光看读屏报的框分不出来,框里原本就算进了点不动的空档
            #expect(turn.frame.height >= 20, "轮的组头 \(turn.frame)")
            probe.click(.init(text: "", frame: CGRect(x: turn.frame.midX, y: turn.frame.maxY - 3, width: 0, height: 0), isEnabled: true))
            let group = try await Self.item(probe.window) { $0.hasSuffix("已结束,已收起") }
            #expect(group.frame.height >= 20, "工具组头 \(group.frame)")
        }
        let step = ChatFeed.TaskEntry.Step(tool: "look", note: "", callID: "c", detail: "标题", state: .ok)
        try await Self.withWindow(TaskStepLine(text: ActivityText(step: step), journalID: "j", callID: "c", actions: .inert, open: false) {}) { window in
            let line = try await Self.item(window) { $0 == "已看屏幕,标题,已收起" }
            #expect(line.frame.height >= 20, "步骤行 \(line.frame)")
        }
    }
}
