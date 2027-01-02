import AppKit
import ScreenContext
import Session
import Testing
import TestWaits
@testable import Vela

/// 选择器(ADR-0050)的悬停与滚轮:卡写什么、层级怎么换、一次只挂一个读任务、
/// 换元素回默认层级而同一元素保持换过的层级。纯函数直接打;状态机在真视图上跑
/// (假读链口,不开真窗、不碰用户环境)
@MainActor
@Suite("PointingHovering", .timeLimit(.minutes(5)))
struct PointingHoveringTests {
    /// 三级小链:按钮 › 窗口 › 应用(最深在前,默认层级 = 按钮那级)
    private func chain(appFrame: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600)) -> ProbedChain {
        ProbedChain(
            frames: [CGRect(x: 10, y: 10, width: 40, height: 20),
                     CGRect(x: 0, y: 0, width: 500, height: 400),
                     appFrame],
            roles: ["AXButton", "AXWindow", "AXApplication"],
            labels: ["登录", "登录页", "Safari"],
            defaultIndex: 0,
            windowFrame: CGRect(x: 0, y: 0, width: 500, height: 400),
            appName: "Safari")
    }

    /// 菜单链(ADR-0057 决定 1):菜单项 › 菜单 › 应用,带「最上层是菜单」的标记
    private func menuChain() -> ProbedChain {
        ProbedChain(
            frames: [CGRect(x: 10, y: 30, width: 120, height: 22),
                     CGRect(x: 8, y: 24, width: 200, height: 200),
                     CGRect(x: 0, y: 0, width: 800, height: 600)],
            roles: ["AXMenuItem", "AXMenu", "AXApplication"],
            labels: ["拷贝", "编辑", "备忘录"],
            defaultIndex: 0,
            windowFrame: nil,
            appName: "备忘录",
            topmostIsMenu: true)
    }

    // MARK: - 卡

    @Test("卡:角色「标题」;面包屑从外到内最多三级(「›」连,中文角色名);应用级写应用「名」、没有面包屑、高亮落在那扇窗口上")
    func cardLines() {
        let chain = self.chain()
        let element = PointingHovering.card(for: chain, level: 0)
        #expect(element.title == "button「登录」") // 第一行标题照 displayText 的口径,普通元素仍是英文短名
        #expect(element.breadcrumb == "应用 › 窗口 › 按钮")
        let window = PointingHovering.card(for: chain, level: 1)
        #expect(window.title == "窗口「登录页」" && window.breadcrumb == "应用 › 窗口")
        let app = PointingHovering.card(for: chain, level: 2)
        #expect(app.title == "应用「Safari」" && app.breadcrumb.isEmpty)
        #expect(app.highlight == chain.windowFrame) // 应用级:高亮落在指针所在的那扇窗口上
        #expect(PointingHovering.Card.hint == "滚轮 换层级")
        // 链更深时只取离根最近的两位祖先 + 自己,还是三级
        let deep = ProbedChain(
            frames: chain.frames + [CGRect(x: 0, y: 0, width: 30, height: 30)],
            roles: ["AXButton", "AXGroup", "AXWindow", "AXApplication"],
            labels: ["登录", "面板", "登录页", "Safari"],
            defaultIndex: 0, windowFrame: chain.windowFrame, appName: "Safari")
        #expect(PointingHovering.card(for: deep, level: 0).breadcrumb == "应用 › 窗口 › 按钮")
    }

    @Test("记号胶囊的口径(ADR-0050):应用级写应用「名」、窗口级写窗口「标题」,与悬停卡同一个泉源,不落成 other「…」")
    func markerTextMatchesLevels() {
        func marker(_ target: PointedElement) -> String {
            PointingOverlayView.markerText(for: PointingMarker(
                owner: 1, ordinal: 3, gesture: .select(point: .zero, level: nil), target: target)).string
        }
        #expect(marker(PointedElement(ref: "e1", role: "AXApplication", label: "", appName: "Safari"))
            == "3 应用「Safari」")
        #expect(marker(PointedElement(ref: "e2", role: "AXWindow", label: "起始页", appName: "Safari"))
            .contains("窗口「起始页」"))
        #expect(marker(PointedElement(ref: "e3", role: "AXButton", label: "登录", appName: "Safari"))
            .contains("button「登录」"))
    }

    @Test("卡的位置:放高亮框上方居中,顶上放不下放下方,水平夹进屏内")
    func cardPlacement() {
        let bounds = NSRect(x: 0, y: 0, width: 800, height: 600)
        let size = NSSize(width: 120, height: 30)
        let frame = NSRect(x: 100, y: 100, width: 200, height: 50)
        let above = PointingHovering.cardRect(of: size, above: frame, in: bounds, gap: 10)
        #expect(above.midX == frame.midX) // 居中
        #expect(above.minY == frame.maxY + 10) // 上方,不盖住高亮框
        let nearTop = NSRect(x: 100, y: 590, width: 200, height: 5) // 顶上放不下
        let below = PointingHovering.cardRect(of: size, above: nearTop, in: bounds, gap: 10)
        #expect(below.maxY <= nearTop.minY && below.minY >= bounds.minY) // 放到下方
        let clamped = PointingHovering.cardRect(
            of: size, above: NSRect(x: 20, y: 100, width: 30, height: 10), in: bounds, gap: 10)
        #expect(clamped.minX >= bounds.minX)
    }

    // MARK: - 滚轮换层级

    @Test("滚轮:触控板按累计位移分级(每 40 点),向下收窄;到顶/到底夹住且剩余位移作废;滚轮(行单位)一格一级")
    func wheelLevels() {
        #expect(PointingHovering.level(after: 45, accumulated: 0, precise: true, current: 0, count: 5).level == 1)
        let saved = PointingHovering.level(after: 30, accumulated: 5, precise: true, current: 1, count: 5)
        #expect(saved.level == 1 && saved.accumulated == 35) // 不到 40 不升级,余量攒着
        let second = PointingHovering.level(after: 30, accumulated: 35, precise: true, current: 1, count: 5)
        #expect(second.level == 2 && second.accumulated == 25)
        let down = PointingHovering.level(after: -45, accumulated: 0, precise: true, current: 2, count: 5)
        #expect(down.level == 1 && down.accumulated == -5) // 向下的余量记负值
        let top = PointingHovering.level(after: 400, accumulated: 0, precise: true, current: 4, count: 5)
        #expect(top.level == 4 && top.accumulated == 0) // 到顶再滚不攒着
        let bottom = PointingHovering.level(after: -400, accumulated: 0, precise: true, current: 0, count: 5)
        #expect(bottom.level == 0 && bottom.accumulated == 0)
        #expect(PointingHovering.level(after: 1, accumulated: 0, precise: false, current: 0, count: 5).level == 1)
        #expect(PointingHovering.level(after: -1, accumulated: 0, precise: false, current: 0, count: 5).level == 0)
        #expect(PointingHovering.level(after: 1, accumulated: 99, precise: false, current: 0, count: 5).accumulated == 0)
    }

    // MARK: - 界面清单(ADR-0050 第 8 条)

    @Test("界面清单:可挑的三件是选择器、圈选、截图,没有图钉;工具键 1 归选择器;旧记录的「图钉」还能解码")
    func visibleTools() {
        #expect(PointingTool.selectable == [.selector, .lasso, .screenshot, .arrow])
        #expect(!PointingTool.selectable.contains(.pin))
        #expect(PointingTool.keyed(1) == .selector && PointingTool.keyed(2) == .lasso && PointingTool.keyed(3) == .screenshot)
        #expect(PointingTool(rawValue: "图钉") == .pin)
        #expect(PointingGesture.select(point: .zero, level: nil).tool == .selector)
    }

    // MARK: - 悬停状态机(真视图 + 假读链口)

    /// 门控的读链口:记录请求点;第一次调用停在门上,放行后才回,之后的调用直接回
    private final class ProbeGate: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private(set) var points: [CGPoint] = []
        var chain: ProbedChain?

        func probe(_ point: CGPoint) -> ProbedChain? {
            lock.lock()
            points.append(point)
            let isFirst = points.count == 1
            let answer = chain
            lock.unlock()
            if isFirst { _ = semaphore.wait() } // 测试放行才回:模拟一个慢应用
            return answer
        }

        func release() { semaphore.signal() }

        var requested: [CGPoint] {
            lock.lock(); defer { lock.unlock() }
            return points
        }
    }

    private func makeView(probe: (@Sendable (CGPoint) -> ProbedChain?)?) -> PointingOverlayView {
        let view = PointingOverlayView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.loadedTool = { .selector }
        view.primaryHeight = { 600 }
        view.hoverProbe = probe
        return view
    }

    /// 提/落层级记账:视图每次报的方向按先后记下(overlay 的 setMenuRaised 收到什么这里记什么)
    @MainActor
    private final class MenuRaisedLog {
        private(set) var entries: [Bool] = []
        func record(_ raised: Bool) { entries.append(raised) }
        var last: Bool? { entries.last }
    }

    @Test("菜单链的层级切换(ADR-0057):读到菜单链提层级;挪回普通窗口落回;读不到链落回;清悬停落回;卸装填不回落(结果丢弃)")
    func hoverMenuLevelSwitch() async {
        let gate = ProbeGate()
        let normal = chain()
        let menu = menuChain()
        gate.chain = menu
        let view = makeView(probe: { gate.probe($0) })
        let log = MenuRaisedLog()
        view.onMenuRaised = { log.record($0) }
        // 指针悬在菜单上:读回菜单链 → 提(读卡在门上,放行才回)
        view.hoverMoved(to: CGPoint(x: 10, y: 10))
        gate.release()
        await TestWaits.untilOnMain { log.last == true }
        #expect(view.hoverChain?.topmostIsMenu == true)
        // 挪回普通窗口:读到普通链 → 落回
        gate.chain = normal
        view.hoverMoved(to: CGPoint(x: 30, y: 30))
        gate.release()
        await TestWaits.untilOnMain { view.hoverChain == normal && log.last == false }
        #expect(log.last == false)
        // 再到菜单、然后指针挪出(读不到链):照旧落回
        gate.chain = menu
        view.hoverMoved(to: CGPoint(x: 40, y: 40))
        gate.release()
        await TestWaits.untilOnMain { log.last == true }
        gate.chain = nil
        view.hoverMoved(to: CGPoint(x: 50, y: 50))
        gate.release()
        await TestWaits.untilOnMain { view.hoverChain == nil && log.last == false }
        // 清悬停(卸装填/换工具走它):再报一次 false 落回(幂等在 overlay,视图只管报)
        view.clearHover()
        #expect(log.last == false)
    }

    @Test("悬停:一次只挂一个读任务,读期间的移动只记最新点,回来接着读;换元素回默认层级,同一元素保持滚轮换过的层级")
    func hoverThrottlesAndResets() async {
        let gate = ProbeGate()
        let first = chain()
        gate.chain = first
        let view = makeView(probe: { gate.probe($0) })
        let p1 = CGPoint(x: 10, y: 10)
        view.hoverMoved(to: p1)
        await TestWaits.untilOnMain { gate.requested == [p1] } // 第一次读已挂上(停在门上)
        let p2 = CGPoint(x: 20, y: 20)
        view.hoverMoved(to: p2)
        #expect(gate.requested == [p1]) // 读在飞:只记最新点,不挂第二个任务
        gate.release()
        await TestWaits.untilOnMain { gate.requested == [p1, p2] } // 回来接着读最新点
        await TestWaits.untilOnMain { view.hoverChain == first && view.hoverLevel == 0 } // 默认层级

        // 同一元素:滚轮换到应用级(累计 80 点升两级),再动两次(同链)层级保持
        view.wheel(levelMovedBy: 80, precise: true)
        #expect(view.hoverLevel == 2)
        view.hoverMoved(to: CGPoint(x: 30, y: 30))
        await TestWaits.untilOnMain { gate.requested.count == 3 }
        view.hoverMoved(to: CGPoint(x: 40, y: 40))
        await TestWaits.untilOnMain { gate.requested.count == 4 && view.hoverChain == first }
        #expect(view.hoverLevel == 2) // 链没变:用户换过的层级不动

        // 换元素:回到默认层级
        let other = ProbedChain(frames: [CGRect(x: 50, y: 50, width: 10, height: 10),
                                         CGRect(x: 0, y: 0, width: 500, height: 400),
                                         CGRect(x: 0, y: 0, width: 800, height: 600)],
                                roles: ["AXGroup", "AXWindow", "AXApplication"],
                                labels: ["", "登录页", "Safari"],
                                defaultIndex: 0, windowFrame: nil, appName: "Safari")
        gate.chain = other
        view.hoverMoved(to: CGPoint(x: 50, y: 60))
        await TestWaits.untilOnMain { view.hoverChain == other }
        #expect(view.hoverLevel == 0) // 指针挪到别的元素:回默认层级
    }

    @Test("读链口回 nil:高亮收掉;读期间卸了装填的结果丢弃")
    func hoverNilAndUnloadDiscards() async {
        // 读不到链(nil):不高亮,状态清空
        let gate = ProbeGate()
        gate.chain = nil
        let view = makeView(probe: { gate.probe($0) })
        view.hoverMoved(to: CGPoint(x: 1, y: 2))
        await TestWaits.untilOnMain { !gate.requested.isEmpty }
        gate.release()
        await TestWaits.untilOnMain { view.hoverChain == nil && view.hoverLevel == nil }
        // 卸装填:在飞的读回来了也不落
        let second = ProbeGate()
        second.chain = chain()
        view.hoverProbe = { second.probe($0) }
        view.hoverMoved(to: CGPoint(x: 3, y: 4))
        await TestWaits.untilOnMain { !second.requested.isEmpty } // 停在门上
        view.loadedTool = { nil }
        view.clearHover()
        second.release()
        try? await Task.sleep(for: .milliseconds(50)) // 给在飞的读一点时间回来(上限 50ms)
        #expect(view.hoverChain == nil && view.hoverLevel == nil)
    }
}
