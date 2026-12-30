import AppKit
import StatusSurface
import Testing
import TestTempRoot
import TestWaits
@testable import Session
@testable import Vela

/// 一件任务一扇的小窗:照读屏看得到的件核里面写着什么,量窗口多高
@MainActor
@Suite("任务小窗", .serialized, .windowTurn, .motionSwitch, .timeLimit(.minutes(5)))
struct TaskPanelWindowTests {
    fileprivate func task(_ instruction: String, steps: Int, id: String = "a") -> ChatFeed.TaskEntry {
        .init(taskID: id, kind: "desktop", instruction: instruction, stage: .running, worker: "desktop",
              steps: (0..<steps).map { .init(tool: "look", note: "", callID: "c\($0)", detail: "第 \($0) 步", state: .ok) }, journalID: "j", dispatchedAt: 1)
    }

    fileprivate func withPanel(_ tasks: [ChatFeed.TaskEntry], approvals: TaskCardApprover? = nil,
                               _ body: @MainActor (ChatFeed, TaskPanelController) async throws -> Void) async throws {
        _ = NSApplication.shared
        let suite = TestTempRoot.suiteName("floating")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            // 位置的自动保存名是写死的生产名:不清的话,这里改过的大小会带进后面的测试
            for style in [TaskPanelStyle.list, .columns] { UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaTaskPanel.\(style.rawValue)") }
        }
        let feed = ChatFeed()
        tasks.forEach(feed.updateTask)
        let actions = ChatTaskActions(approvals: approvals, stop: { _ in }, stepDetail: { _, _ in nil })
        let panel = TaskPanelController(feed: feed, actions: actions, defaults: defaults)
        try await ChatWindowApprovalProbe.reading {
            panel.apply()
            defer { panel.settings.setOpen(false) }
            try await body(feed, panel)
        }
    }

    fileprivate func settles(_ window: NSWindow, _ what: Comment? = nil, _ condition: @MainActor () -> Bool) async {
        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(50)) {
            window.contentView?.layoutSubtreeIfNeeded()
            return condition()
        }, what)
    }

    @Test("任务说明不重复写:标题写得下就只在标题里;标题写不全(后面还有话、一句太长)才多一行全文。类型名不出现,步骤直接铺着", arguments: [
        ("看看官网通不通", false), ("看看官网通不通。", false), ("归档截图。重名的先别动", true),
        ("把下载目录里上个月的截图全部按日期分进各自的文件夹再列一份清单给我看", true),
    ])
    func instructionOnce(instruction: String, spelledOut: Bool) async throws {
        try await withPanel([task(instruction, steps: 1)]) { _, panel in
            let window = try #require(panel.floatingWindow("a"))
            @MainActor func texts() -> [String] { ChatWindowApprovalProbe.items(in: window).map(\.text) }
            let title = try #require(panel.floatingTitle("a"))
            await settles(window) {
                texts().contains("已看屏幕,第 0 步,已收起") && texts().filter { $0.contains(title) }.count == (spelledOut ? 2 : 1)
            }
            #expect(!spelledOut || texts().last { $0.contains(title) } == instruction, "\(texts())") // 多出来的那一行是全文
            #expect(texts().contains("进行中") && texts().contains("停止任务 a"))
            #expect(!texts().contains { $0.contains("desktop") || $0.hasPrefix("任务,") }, "\(texts())")
        }
    }

    @Test("高度跟内容走:步骤少就矮,多了长高,到上限为止在窗里滚;上沿不动,别的小窗不受影响;用户自己拉过大小的不再改")
    func heightFollowsContent() async throws {
        try await withPanel([task("甲", steps: 1), task("乙", steps: 1, id: "b")]) { feed, panel in
            let window = try #require(panel.floatingWindow("a")), other = try #require(panel.floatingWindow("b"))
            let top = window.frame.maxY, limit = TaskPanelController.floatingSize.height
            await settles(window, "一步:矮") { window.frame.height < 170 }
            await settles(other, "另一扇也矮") { other.frame.height < 170 }
            let short = window.frame.height, untouched = other.frame
            feed.updateTask(task("甲", steps: 3))
            await settles(window, "三步:长高") { window.frame.height >= short + 2 * ActivityMetrics.minHitHeight && window.frame.height < limit }
            feed.updateTask(task("甲", steps: 40))
            await settles(window, "四十步:到上限") { window.frame.height == limit }
            #expect(window.frame.maxY == top && other.frame == untouched)

            window.setContentSize(NSSize(width: 400, height: 500))
            panel.windowDidEndLiveResize(Notification(name: NSWindow.didEndLiveResizeNotification, object: window))
            feed.updateTask(task("甲", steps: 2))
            let list = try #require(ChatWindowFixture.scrollViews(in: window).first?.view)
            await settles(window, "内容变少了") { (list.documentView?.frame.height ?? .infinity) < 200 }
            try? await Task.sleep(for: .milliseconds(100)) // 等的是「没有发生」:高度要是会改,这会儿已经改了
            #expect(window.frame.height == 500)
        }
    }

    @Test("打开时步骤已经多得放不下:一开窗就停在最新一步;再来一步接着跟")
    func opensAtLatestStep() async throws {
        try await withPanel([task("甲", steps: 40)]) { feed, panel in
            let window = try #require(panel.floatingWindow("a"))
            for steps in [40, 41] {
                if steps > 40 { feed.updateTask(task("甲", steps: steps)) }
                await settles(window, "\(steps) 步") {
                    guard let list = ChatWindowFixture.scrollViews(in: window).first?.view else { return false } // 还没排出来
                    let height = list.documentView?.frame.height ?? 0
                    // 步骤多了只露最近的 16 步,照样高过窗口
                    return height > CGFloat(TaskStepFold.limit) * ActivityMetrics.minHitHeight && list.contentView.bounds.maxY >= height - 2
                        && ChatWindowApprovalProbe.items(in: window).contains { $0.text == "已看屏幕,第 \(steps - 1) 步,已收起" }
                }
            }
        }
    }

    @Test("步骤多得要滚:状态与停止一直露着;来问放行时,按钮也露在窗里,不用往上翻")
    func controlsStayVisible() async throws {
        let approvals = TaskCardApprover(timeout: .seconds(60))
        try await withPanel([task("甲", steps: 40)], approvals: approvals) { _, panel in
            let window = try #require(panel.floatingWindow("a"))
            @MainActor func shows(_ text: String) -> Bool {
                let bounds = CGRect(origin: .zero, size: window.frame.size)
                return ChatWindowApprovalProbe.items(in: window).contains { $0.text == text && bounds.contains($0.frame) }
            }
            await settles(window, "跟到底了") { shows("已看屏幕,第 39 步,已收起") }
            #expect(shows("进行中") && shows("停止任务 a"))
            let asking = Task { await approvals.approver(for: "a").approve(reason: "执行命令?\ngit status -s", alwaysRule: nil) }
            defer { asking.cancel() }
            await settles(window, "允许按钮露着") { shows("允许") && shows("拒绝") }
            #expect(shows("进行中") && shows("停止任务 a"))
        }
    }

    @Test("左上角是系统的关闭键:不压圆角,与标题排在一行、不重叠;自画的没有了。关小窗只是不再看它,任务照跑")
    func systemCloseButton() async throws {
        try await withPanel([task("甲", steps: 1)]) { feed, panel in
            @MainActor func check(_ window: NSWindow, title: String, radius: CGFloat) async throws {
                @MainActor func found(_ text: String) -> ChatWindowApprovalProbe.Item? {
                    ChatWindowApprovalProbe.items(in: window).first { $0.text == text }
                }
                @MainActor func item(_ text: String) -> CGRect? { found(text)?.frame }
                await settles(window, "\(title) 排好了") { item(title) != nil && item("置顶任务面板") != nil }
                let key = try #require(ChatWindowFixture.closeButton(in: window), "\(title)")
                #expect(ChatWindowFixture.cornerClearance(of: key, radius: radius) >= 8, "\(title) \(key)")
                let name = try #require(item(title)), pin = try #require(item("置顶任务面板"))
                #expect(name.minX - key.maxX >= 8 && abs(name.midY - key.midY) <= 1, "\(title) \(key) \(name)")
                #expect(pin.maxX > window.frame.width - 30 && item("关闭") == nil, "\(title) \(pin)")
                // 真的点一下看它变不变:列表的滚动视图伸进标题栏时会盖住它
                ChatWindowApprovalProbe.click(try #require(found("置顶任务面板")), in: window)
                #expect(panel.settings.isPinned, "\(title):置顶点得到")
                panel.settings.togglePin()
                try #require(window.standardWindowButton(.closeButton)).performClick(nil)
            }
            try await check(try #require(panel.floatingWindow("a")), title: "甲", radius: DesignTokens.Radius.xl)
            #expect(panel.openFloatingIDs.isEmpty && panel.settings.isOpen && feed.tasks["a"]?.stage == .running)

            for style in [TaskPanelStyle.list, .columns] {
                panel.settings.setStyle(style)
                panel.settings.setOpen(true)
                try await check(try #require(panel.listWindow), title: "任务面板 · \(style.title)", radius: DesignTokens.Radius.window)
                #expect(!panel.settings.isOpen && feed.tasks["a"]?.stage == .running)
            }
        }
    }

    @Test("一步的小窗刚好装下,底下不空、步骤也不被切掉;三种窗口的最小尺寸里标题栏的高不多算、也不少算")
    func minimumSize() async throws {
        try await withPanel([task("甲", steps: 1)]) { _, panel in
            let floating = try #require(panel.floatingWindow("a"))
            let list = try #require(ChatWindowFixture.scrollViews(in: floating).first?.view)
            await settles(floating, "收到刚好装下") {
                floating.frame.height < 170 && abs(list.contentView.bounds.height - (list.documentView?.frame.height ?? 0)) < 1
                    && abs(list.convert(list.bounds, to: nil).minY) < 1
            }
            #expect(await ChatWindowFixture.squeezed(floating) == NSSize(width: 260, height: 106))
            for (style, size) in [(TaskPanelStyle.list, NSSize(width: 300, height: 286)), (.columns, NSSize(width: 520, height: 326))] {
                panel.settings.setStyle(style)
                #expect(await ChatWindowFixture.squeezed(try #require(panel.listWindow)) == size, "\(style)")
            }
        }
    }

    @Test("长高时上沿不动;会伸到屏幕底下时往上挪,原本就有一截在屏幕外的不管")
    func fittedFrame() {
        let visible = NSRect(x: 0, y: 50, width: 1000, height: 900)
        func fit(y: CGFloat, height: CGFloat, to new: CGFloat) -> NSRect {
            TaskPanelLayout.fitted(NSRect(x: 10, y: y, width: 320, height: height), height: new, visible: visible)
        }
        #expect(fit(y: 500, height: 120, to: 200) == NSRect(x: 10, y: 420, width: 320, height: 200))
        #expect(fit(y: 60, height: 120, to: 260) == NSRect(x: 10, y: 50, width: 320, height: 260))
        #expect(fit(y: 20, height: 120, to: 260) == NSRect(x: 10, y: -120, width: 320, height: 260))
    }
}

/// 放在「开合」这一套里:它与那一套都要临时换掉「减弱动态效果」这个全局开关,同一套里逐条跑才不会互相踩
extension DisclosureTests {
    @Test("小窗里点开、收起一步:窗口的高度与内容一起变,上沿一点不动,没有别的抖动;系统开了「减弱动态效果」就一步到位")
    func heightMovesWithTheFold() async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        let panels = TaskPanelWindowTests()
        try await panels.withPanel([panels.task("甲", steps: 3)]) { _, panel in
            let window = try #require(panel.floatingWindow("a"))
            let closed = "已看屏幕,第 1 步,已收起", opened = "已看屏幕,第 1 步,已展开"
            @MainActor func item(_ text: String) -> ChatWindowApprovalProbe.Item? { ChatWindowApprovalProbe.items(in: window).first { $0.text == text } }
            // 停稳了才算收着的高
            var looks: [CGFloat] = []
            await panels.settles(window) {
                looks.append(window.frame.height)
                return item(closed)?.isEnabled == true && window.frame.height < 200 && looks.count > 6 && Set(looks.suffix(6)).count == 1
            }
            let top = window.frame.maxY, short = window.frame.height
            for reduced in [false, true] {
                ReducedMotion.isOn = { reduced }
                var midway = 0
                for _ in 1...6 where midway == 0 {
                    for (from, to) in [(closed, opened), (opened, closed)] {
                        var frames = [window.frame]
                        ChatWindowApprovalProbe.click(try #require(item(from)), in: window)
                        #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(8)) {
                            frames.append(window.frame)
                            let still = frames.suffix(30)
                            guard item(to) != nil, still.count == 30, Set(still.map(\.height)).count == 1 else { return false }
                            return (window.frame.height == short) == (to == closed)
                        })
                        let heights = frames.map(\.height)
                        #expect(frames.allSatisfy { $0.maxY == top && $0.minX == frames[0].minX }, "\(frames.map(\.maxY))")
                        #expect(to == opened ? heights == heights.sorted() : heights == heights.sorted(by: >), "\(heights)") // 只朝一个方向变
                        midway += Set(heights).subtracting([heights[0], heights[heights.count - 1]]).count
                        print("DISCLOSURE|小窗|减弱 \(reduced)|\(to)|\(heights.reduce(into: [CGFloat]()) { if $0.last != $1 { $0.append($1) } })")
                    }
                    if reduced { break }
                }
                #expect(reduced ? midway == 0 : midway > 0)
            }
        }
    }

    /// 用户拉大小:系统先说开始,拉到多大是多大,再说结束
    private func drag(_ window: NSWindow, to height: CGFloat) {
        NotificationCenter.default.post(name: NSWindow.willStartLiveResizeNotification, object: window)
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - height, width: window.frame.width, height: height), display: true)
        NotificationCenter.default.post(name: NSWindow.didEndLiveResizeNotification, object: window)
    }

    /// 接下来 400 毫秒(开合的两倍长)里窗口有过哪几种高
    private func heights(of window: NSWindow) async -> Set<CGFloat> {
        var seen: Set<CGFloat> = []
        let start = ContinuousClock.now
        _ = await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(8)) {
            seen.insert(window.frame.height)
            return .now - start > .milliseconds(400)
        }
        return seen
    }

    @Test("别的窗口正在开合时,这扇小窗换高度照旧一步到位;用户紧接着拉大小,往后照他的")
    func othersFoldingIsNotOurs() async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { false }
        let panels = TaskPanelWindowTests()
        try await panels.withPanel([panels.task("甲", steps: 3), panels.task("乙", steps: 3, id: "b")]) { feed, panel in
            let window = try #require(panel.floatingWindow("a")), other = try #require(panel.floatingWindow("b"))
            let row = "已看屏幕,第 1 步,已收起"
            @MainActor func item(_ window: NSWindow) -> ChatWindowApprovalProbe.Item? { ChatWindowApprovalProbe.items(in: window).first { $0.text == row } }
            for one in [window, other] { await panels.settles(one) { item(one)?.isEnabled == true && one.frame.height < 200 } }
            #expect(await heights(of: window).count == 1)
            let short = window.frame.height

            ChatWindowApprovalProbe.click(try #require(item(other)), in: other)
            feed.updateTask(panels.task("甲", steps: 5))
            var seen: [CGFloat] = []
            #expect(await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(1)) {
                window.contentView?.layoutSubtreeIfNeeded()
                seen.append(window.frame.height)
                return window.frame.height != short
            })
            #expect(window.frame.height >= short + 2 * ActivityMetrics.minHitHeight, "\(seen)") // 头一次变就到了,没有途中
            drag(window, to: 500)
            #expect(await heights(of: window) == [500])
            feed.updateTask(panels.task("甲", steps: 1))
            #expect(await heights(of: window) == [500])
        }
    }

    @Test("这扇小窗自己开合到一半,用户拉大小:停在他拉到的高,不再改回去,往后照他的")
    func draggingWinsOverTheFold() async throws {
        let system = ReducedMotion.isOn
        defer { ReducedMotion.isOn = system }
        ReducedMotion.isOn = { false }
        let panels = TaskPanelWindowTests()
        try await panels.withPanel([panels.task("甲", steps: 3)]) { feed, panel in
            let window = try #require(panel.floatingWindow("a"))
            let closed = "已看屏幕,第 1 步,已收起", opened = "已看屏幕,第 1 步,已展开"
            @MainActor func item(_ text: String) -> ChatWindowApprovalProbe.Item? { ChatWindowApprovalProbe.items(in: window).first { $0.text == text } }
            await panels.settles(window) { item(closed)?.isEnabled == true && window.frame.height < 200 }
            var ends: Set<CGFloat> = []
            // 先开合一个来回,记下两头的高;再点开,一离开收着的高就拉。机器忙时一拍都没赶上的,收起来重来
            for text in [closed, opened] {
                ChatWindowApprovalProbe.click(try #require(item(text)), in: window)
                await panels.settles(window) { item(text) == nil }
                _ = await heights(of: window)
                ends.insert(window.frame.height)
            }
            #expect(ends.count == 2)
            var midway = false
            for _ in 1...6 where !midway {
                ChatWindowApprovalProbe.click(try #require(item(closed)), in: window)
                _ = await TestWaits.untilOnMain(within: ChatWindowApprovalProbe.patience, every: .milliseconds(1)) { window.frame.height != ends.min() }
                midway = !ends.contains(window.frame.height)
                guard !midway else { break }
                ChatWindowApprovalProbe.click(try #require(item(opened)), in: window)
                await panels.settles(window) { window.frame.height == ends.min() }
            }
            #expect(midway, "一次都没赶上途中")
            drag(window, to: 500)
            #expect(await heights(of: window) == [500])
            feed.updateTask(panels.task("甲", steps: 1))
            #expect(await heights(of: window) == [500])
        }
    }
}
