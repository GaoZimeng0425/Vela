import Foundation
import Testing
import TestWaits

// 干活 Agent 任务池与命令测试共用的闸门(原先定义在 AgentCommandsTests 里)

actor TestGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var watchers: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    /// 停在闸门上。故意的无限期等待,不包 `TestWaits.bounded`:停在 `wait()` 上的多半是产品侧任务
    /// (卡在替身上),场景本身就会取消它(watchdogReleasesEscape、lateInClosingWindow 断言「取消了还卡着」),
    /// bounded 响应取消会把替身放开,测试要的那句话就没了。测试取消时由套件时限与测试侧的辅助兜底
    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            watchers.forEach { $0.resume() }
            watchers = []
        }
    }

    /// 等到确实有人停在 `wait()` 上;等不到(实现退化)时到上限(默认 5 秒)记一条失败、不再等。
    /// 闭包标 @Sendable:不继承本 actor 的隔离,由 bounded 的子任务跨 actor 调进来
    func waitUntilWaiting(sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await TestWaits.bounded(sourceLocation: sourceLocation) { @Sendable in await self.unboundedWaitUntilWaiting() }
    }

    private func unboundedWaitUntilWaiting() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { watchers.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
