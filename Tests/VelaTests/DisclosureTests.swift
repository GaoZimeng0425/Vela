import AppKit
import StatusSurface
import SwiftUI
import Testing
import TestWaits
@testable import Session
@testable import Vela

/// 开合:箭头原地转、子行淡入淡出、下面的东西跟着让位;同排的标题、徽标、统计那一行一点不动
@MainActor
@Suite("开合", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(3)))
struct DisclosureTests {
    typealias Step = ChatFeed.TaskEntry.Step

    /// 途中的一拍:标题那一行(箭头那一格除外)与统计那一行画成什么样、下一张卡在哪
    private struct Beat {
        let title: [UInt8]
        /// 标题写着点开之后的那句话时,它在哪;还没变过来是空的
        let toggled: CGRect?
        let summary: CGRect
        let next: CGFloat
        /// 消息列表滚到哪儿、内容多高
        let offset: CGFloat
        let content: CGFloat
    }

    private static let title = "任务,整理截图,完成", next = "任务,查网站,完成,已收起", stats = "已执行 3 命令"

    /// `filler`:前面垫几句话。垫得多,列表要滚,停在最末
    private func feed(filler: Int = 0) -> ChatFeed {
        let steps = (1...3).map { Step(tool: "run_script", note: "退出码 0", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }
        let feed = ChatFeed()
        feed.updateTask(.init(taskID: "t1", kind: "desktop", instruction: "整理截图", stage: .completed, steps: steps, journalID: "j1"))
        feed.updateTask(.init(taskID: "t2", kind: "desktop", instruction: "查网站", stage: .completed, steps: [steps[0]], journalID: "j2"))
        let kinds = (0..<filler).map { ChatFeed.Kind.notice("前文第 \($0) 行") } + [.user("整理一下", .text), .task(taskID: "t1"), .task(taskID: "t2")]
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        return feed
    }

    /// 每一拍都占着主线程,读屏的树只走一遍
    private func beat(_ probe: ChatWindowApprovalProbe, title: CGRect, to: String) throws -> Beat {
        probe.refresh()
        let items = probe.items
        func frame(_ text: String) -> CGRect? { items.first { $0.text == text }?.frame }
        let view = try #require(probe.window.contentView)
        // 箭头那一格在转,从它右边起比;宽到卡的右边(徽标在里面)。只画这一行
        let row = CGRect(x: title.minX + Disclosure.slot, y: view.isFlipped ? title.minY : view.bounds.height - title.maxY,
                         width: title.width - Disclosure.slot, height: title.height)
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: row))
        view.cacheDisplay(in: row, to: picture)
        let data = try #require(picture.bitmapData)
        let pixels = (0..<picture.pixelsHigh).flatMap { y in
            UnsafeBufferPointer(start: data + y * picture.bytesPerRow, count: picture.pixelsWide * picture.bitsPerPixel / 8)
        }
        let list = try #require(probe.list)
        return Beat(title: pixels, toggled: frame(to), summary: try #require(frame(Self.stats)), next: try #require(frame(Self.next)?.minY),
                    offset: list.contentView.bounds.minY, content: list.documentView?.frame.height ?? 0)
    }

    /// 点一下标题,一拍一拍量到不再动为止
    private func toggle(_ probe: ChatWindowApprovalProbe, from: String, to: String) async throws -> [Beat] {
        let title = try #require(probe.item(from)?.frame)
        var beats = [try beat(probe, title: title, to: to)]
        probe.click(try #require(probe.item(from)))
        var still = 0
        await probe.settles {
            guard let now = try? beat(probe, title: title, to: to), now.toggled == title else { return false }
            still = now.next == beats.last?.next && now.content == beats.last?.content && now.next != beats[0].next ? still + 1 : 0
            beats.append(now)
            return still >= 5
        }
        return beats
    }

    @Test("点开、收起任务卡的全程:标题与徽标每一拍画得一模一样,统计那一行位置不变,列表不滚;下面那张卡一路让过去,不是跳过去的",
          arguments: [0, 40])
    func nothingInTheTitleRowMoves(filler: Int) async throws {
        try await ChatWindowApprovalProbe.run(feed: feed(filler: filler)) { probe in
            await probe.settles { probe.item(Self.next) != nil && probe.item(Self.title + ",已收起")?.isEnabled == true }
            var midway = 0
            // 机器忙的时候一拍要很久,一趟可能一拍都没赶上:最多走六个来回,赶上了就停;不动的那几样,每一拍都得成立
            for _ in 1...6 where midway == 0 {
                for (from, to) in [(",已收起", ",已展开"), (",已展开", ",已收起")] {
                    let beats = try await toggle(probe, from: Self.title + from, to: Self.title + to)
                    let first = beats[0], last = try #require(beats.last)
                    #expect(Set(first.title).count > 10) // 真画出了字,不是一片空的在比
                    #expect(beats.allSatisfy { $0.title == first.title }, "标题那一行变了 \(beats.filter { $0.title != first.title }.count) 拍")
                    #expect(beats.allSatisfy { $0.summary == first.summary }, "\(beats.map(\.summary))")
                    #expect(beats.allSatisfy { $0.offset == first.offset }, "列表滚了 \(beats.map(\.offset))")
                    #expect(abs(first.next - last.next) > 40 && first.content != last.content)
                    let between = beats.filter { $0.content != first.content && $0.content != last.content }
                    midway += between.count
                    print("DISCLOSURE|\(from)→\(to)|拍数 \(beats.count)|途中 \(between.count)|下一张卡 \(first.next)→\(last.next)|内容高 \(beats.map(\.content))")
                }
            }
            #expect(midway > 0, "没有动画,一步就到了")
        }
    }

    @Test("在任务卡里点开一步:列表停在最末也不挪,点的那一行留在原处,输出从它下面长出来", arguments: [false, true])
    func openedStepStaysPut(reduced: Bool) async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { reduced }
        let steps = (1...14).map { Step(tool: "run_script", note: "退出码 0", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }
        let feed = ChatFeed()
        feed.updateTask(.init(taskID: "t1", kind: "desktop", instruction: "整理截图", stage: .completed, steps: steps, journalID: "j1"))
        let kinds = (0..<40).map { ChatFeed.Kind.notice("前文第 \($0) 行") } + [.user("整理一下", .text), .task(taskID: "t1")]
        feed.messages = kinds.enumerated().map { .init(id: $0.offset + 1, kind: $0.element, mark: nil) }
        let output = (1...40).map { "输出第 \($0) 行" }.joined(separator: "\n")
        try await ChatWindowApprovalProbe.run(feed: feed, stepDetail: { _, _ in .init(input: "$ ls", output: output) }) { probe in
            try await probe.clickWhenReady(Self.title + ",已收起")
            let closed = "已执行,第 12 步,已收起", opened = "已执行,第 12 步,已展开"
            let list = try #require(probe.list)
            var before: [CGFloat] = []
            await probe.settles { // 展开走完了再滚
                before.append(list.documentView?.frame.height ?? 0)
                return probe.item(closed) != nil && before.count > 6 && Set(before.suffix(6)).count == 1
            }
            probe.scroll(list, to: .maxY) // 翻到最末看最新几步:列表这时又跟着底了
            let end = list.contentView.bounds.minY
            let rested = ContinuousClock.now + ChatScrollFollow.idleAfter + .milliseconds(100) // 手离开列表了:刚滚完那一会儿它本来就不补位
            await probe.settles { .now > rested }
            var rows: [CGFloat] = [], offsets: [CGFloat] = [], contents: [CGFloat] = []
            @MainActor func look() -> Bool {
                guard let row = probe.item(opened) ?? probe.item(closed) else { return false }
                rows.append(row.frame.minY)
                offsets.append(list.contentView.bounds.minY)
                contents.append(list.documentView?.frame.height ?? 0)
                return true
            }
            #expect(look() && offsets == [end]) // 点之前先量一眼:列表要是会挪,第一拍就挪了
            probe.click(try #require(probe.item(closed)))
            await probe.settles {
                look() && probe.item(opened) != nil && contents.count > 12 && Set(contents.suffix(8)).count == 1 && contents.last != contents.first
            }
            print("DISCLOSURE|卡里一步|减弱 \(reduced)|行 \(rows)|偏移 \(offsets)|内容高 \(contents)")
            let moved = (rows.max() ?? 0) - (rows.min() ?? 0), scrolled = (offsets.max() ?? 0) - (offsets.min() ?? 0)
            #expect(moved == 0 && scrolled == 0, "行挪了 \(moved),列表滚了 \(scrolled)")
        }
    }

    @Test("系统开了「减弱动态效果」:没有动画,点一下当场到位;没开就用 state-change 那一条")
    func reduceMotionJumps() async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { false }
        #expect(Disclosure.animation == DesignTokens.Motion.stateChange)
        ReducedMotion.isOn = { true }
        #expect(Disclosure.animation == nil)
        try await ChatWindowApprovalProbe.run(feed: feed()) { probe in
            await probe.settles { probe.item(Self.next) != nil && probe.item(Self.title + ",已收起")?.isEnabled == true }
            let beats = try await toggle(probe, from: Self.title + ",已收起", to: Self.title + ",已展开")
            let ends = Set([beats[0].next, try #require(beats.last).next])
            #expect(ends.count == 2 && beats.allSatisfy { ends.contains($0.next) }, "\(beats.map(\.next))")
        }
    }

    @Test("开合的箭头是同一个符号转出来的:对话与任务卡的代码里没有 chevron.down")
    func oneChevron() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Vela/Chat").standardized
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        #expect(files.count > 5)
        var right: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            // 权限档那粒是下拉单的标记,不是开合
            if file.lastPathComponent != "PermissionOptionsMenu.swift" { #expect(!text.contains("chevron.down"), "\(file.lastPathComponent)") }
            if text.contains("chevron.right") { right.append(file.lastPathComponent) }
        }
        #expect(right == ["Disclosure.swift"])
    }
}
