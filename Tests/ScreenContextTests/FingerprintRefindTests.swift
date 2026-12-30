@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import ScreenContext

/// ref 失效按特征重找(ADR-0057 决定 3):AXSnapshotter 的 `operationalElement` 各路径。
/// 树读取与焦点窗口都注入假件(不碰真 AX、不开真窗);判活与标识读取对不存在的 pid(9_999)
/// 直接失败,天然构成「死句柄」
@Suite("FingerprintRefind", .timeLimit(.minutes(1)))
struct FingerprintRefindTests {
    /// 焦点窗口的查询计数:重找走没走、负缓存有没有省掉,从这里断
    private final class WindowCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        let element: AXUIElement
        init(element: AXUIElement) { self.element = element }
        func focus(_ pid: pid_t) -> AXUIElement? {
            lock.withLock { count += 1 }
            return element
        }

        var reads: Int { lock.withLock { count } }
    }

    /// 假快照器:树读取注入(每个节点读出来都一样)、焦点窗口注入(计数)
    private func snapshotter(readerTree info: AXNodeInfo, children: [AXUIElement] = [],
                             windowCounter: WindowCounter? = nil) -> AXSnapshotter {
        let focus: @Sendable (pid_t) -> AXUIElement?
        if let windowCounter {
            focus = { windowCounter.focus($0) }
        } else {
            focus = { _ in AXUIElementCreateApplication(9_999) }
        }
        return AXSnapshotter(
            reader: { _ in (info, children) },
            focusedWindow: focus)
    }

    private let deadElement = AXUIElementCreateApplication(9_999) // 不存在的进程:句柄必死

    /// 钉住一个按钮(带指纹):role/label 与假树对上,标识读不到(nil)
    private func pinButton(_ snapshotter: AXSnapshotter, role: String = "AXButton",
                           label: String = "删除") throws -> PointedElement {
        snapshotter.beginPointingBatch(7)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        return try #require(snapshotter.pin(element: deadElement, pid: 9_999, role: role, label: label,
                                            appName: "备忘录", generation: 7, until: deadline))
    }

    @Test("死句柄 + 带指纹 → 现场重找,唯一过线 → 改绑:钉表与表的句柄同换,摘要沿用第一次的,回执标注 true")
    func refindsAndRebinds() throws {
        let snapshotter = snapshotter(readerTree: AXNodeInfo(
            role: "AXButton", title: "删除", frame: CGRect(x: 10, y: 10, width: 20, height: 20)))
        let pinned = try pinButton(snapshotter)
        // 判活:句柄已死(9_999 读不出 frame)
        #expect(snapshotter.element(for: pinned.ref)?.currentFrame() == nil)
        let rebound = try #require(snapshotter.operationalElement(for: pinned.ref) as? AXElementHandle)
        #expect(rebound.refoundByFingerprint) // 工具回执的标注位
        #expect(rebound.summary == "button「删除」") // 摘要沿用第一次的(与「同 ref 再钉」同口径)
        #expect(rebound.pid == 9_999)
        // 表与钉表同换
        #expect(snapshotter.element(for: pinned.ref)?.refoundByFingerprint == true)
        #expect(snapshotter.pinnedTable.entries[pinned.ref]?.brief.handle.refoundByFingerprint == true)
        #expect(snapshotter.pinnedTable.entries[pinned.ref]?.brief.fingerprint?.role == "AXButton")
        // 改绑后 refindFailures 不留尾巴
        #expect(snapshotter.refindFailures.isEmpty)
    }

    @Test("不过线(没有同角色候选)→ 照旧返回死句柄(工具按现口径报失效),失败记负缓存:第二次不再烧预算")
    func failedRefindCachesNegative() throws {
        let counter = WindowCounter(element: AXUIElementCreateApplication(9_999))
        // 假树里没有 AXButton(窗口节点是 AXGroup):重找不到候选
        let snapshotter = snapshotter(readerTree: AXNodeInfo(role: "AXGroup"), windowCounter: counter)
        let pinned = try pinButton(snapshotter)
        let again = try #require(snapshotter.operationalElement(for: pinned.ref) as? AXElementHandle)
        #expect(!again.refoundByFingerprint) // 没改绑:原句柄
        #expect(counter.reads == 1) // 重找烧了一次焦点窗口查询
        #expect(snapshotter.refindFailures.contains(pinned.ref))
        // 第二次:负缓存命中,不再查窗口
        _ = snapshotter.operationalElement(for: pinned.ref)
        #expect(counter.reads == 1)
        #expect(snapshotter.refindFailures.contains(pinned.ref))
        // 解钉:负缓存清掉,再钉再失效就再找
        snapshotter.releasePointing(7)
        #expect(snapshotter.refindFailures.isEmpty)
        _ = try pinButton(snapshotter)
        let repinned = try pinButton(snapshotter) // 同元素再钉:沿用原 ref 也可能是新 ref(解钉过),按返回的算
        _ = snapshotter.operationalElement(for: repinned.ref)
        #expect(counter.reads == 2) // 再试了一次
    }

    @Test("两个同分候选(长得一样)不绑:宁可不绑也不能绑错")
    func identicalCandidatesDoNotBind() throws {
        // 假树读出的每个节点都是同一个「删除」按钮:钉住的一个 + 树里一个 → 两候选同分 → 不绑
        let same = AXNodeInfo(role: "AXButton", title: "删除", frame: CGRect(x: 10, y: 10, width: 20, height: 20))
        let child = AXUIElementCreateApplication(9_998)
        let snapshotter = snapshotter(readerTree: same, children: [child])
        let pinned = try pinButton(snapshotter)
        let handle = try #require(snapshotter.operationalElement(for: pinned.ref) as? AXElementHandle)
        #expect(!handle.refoundByFingerprint)
        #expect(snapshotter.refindFailures.contains(pinned.ref))
    }

    @Test("菜单角色不存指纹不重找:钉住返回原句柄,焦点窗口一次都不查(瞬态,菜单收起就该报失效)")
    func menuRolesAreNotRefound() throws {
        let counter = WindowCounter(element: AXUIElementCreateApplication(9_999))
        let snapshotter = snapshotter(readerTree: AXNodeInfo(role: "AXMenuItem", title: "拷贝"), windowCounter: counter)
        let pinned = try pinButton(snapshotter, role: "AXMenuItem", label: "拷贝")
        #expect(snapshotter.pinnedTable.entries[pinned.ref]?.brief.fingerprint == nil)
        let handle = snapshotter.operationalElement(for: pinned.ref)
        #expect(handle != nil) // 原样返回(工具按现口径报失效)
        #expect(counter.reads == 0) // 一次都没查
        #expect(snapshotter.refindFailures.isEmpty)
    }

    @Test("非钉住的 ref(快照与 find_control 的)照旧:不判活不重找,死了由工具按现口径报失效")
    func capturedRefsPassThrough() throws {
        let counter = WindowCounter(element: AXUIElementCreateApplication(9_999))
        let snapshotter = snapshotter(readerTree: AXNodeInfo(
            role: "AXButton", title: "删除", frame: CGRect(x: 10, y: 10, width: 20, height: 20)), windowCounter: counter)
        let search = snapshotter.findControls(matching: "删除", pid: 9_999, budget: .seconds(1))
        let ref = try #require(search.elements.first?.ref)
        let handle = try #require(snapshotter.element(for: ref))
        #expect(!handle.refoundByFingerprint)
        let before = counter.reads // findControls 自己查过一次窗口:以此为基准
        _ = snapshotter.operationalElement(for: ref)
        #expect(counter.reads == before) // 不判活、不重找(快路径零开销)
        #expect(snapshotter.refindFailures.isEmpty)
    }

    @Test("重钉(同 ref 再钉)清负缓存:再失效时还会再找一次")
    func repinningClearsNegativeCache() throws {
        let counter = WindowCounter(element: AXUIElementCreateApplication(9_999))
        let snapshotter = snapshotter(readerTree: AXNodeInfo(role: "AXGroup"), windowCounter: counter)
        let pinned = try pinButton(snapshotter)
        _ = snapshotter.operationalElement(for: pinned.ref) // 失败一次,记负缓存
        #expect(snapshotter.refindFailures.contains(pinned.ref))
        // 同 ref 再钉(同元素):负缓存清掉
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        _ = snapshotter.pin(element: deadElement, pid: 9_999, role: "AXButton", label: "删除",
                            appName: "备忘录", generation: 7, until: deadline)
        #expect(snapshotter.refindFailures.isEmpty)
        _ = snapshotter.operationalElement(for: pinned.ref)
        #expect(counter.reads == 2) // 负缓存清了:又查了一次
    }
}
