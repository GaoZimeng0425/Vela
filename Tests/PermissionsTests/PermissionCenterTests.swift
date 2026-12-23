import Foundation
import Testing
@testable import Permissions

/// NSLock 保护的脚本记录器:让 @Sendable 闭包能记录调用、按脚本返回(测试模块内共享)。
final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var state: PermissionState = .ok
    private var modes: [PermissionDetectors.Mode] = []
    private var urls: [URL] = []
    private var returns: [Bool] = []

    var currentState: PermissionState {
        get { lock.lock(); defer { lock.unlock() }; return state }
        set { lock.lock(); state = newValue; lock.unlock() }
    }

    var recordedModes: [PermissionDetectors.Mode] {
        lock.lock(); defer { lock.unlock() }; return modes
    }

    var recordedURLs: [URL] {
        lock.lock(); defer { lock.unlock() }; return urls
    }

    func record(_ mode: PermissionDetectors.Mode) {
        lock.lock(); modes.append(mode); lock.unlock()
    }

    func open(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        urls.append(url)
        return returns.isEmpty ? true : returns.removeFirst()
    }

    func scriptReturns(_ values: [Bool]) {
        lock.lock(); returns = values; lock.unlock()
    }
}

/// 四个可检测项走脚本状态;🌐键恒 needsManualCheck(与真实现一致)。
func scriptedDetectors(_ script: Script) -> PermissionDetectors {
    PermissionDetectors(
        screenRecording: { mode in script.record(mode); return script.currentState },
        deviceControl: { mode in script.record(mode); return script.currentState },
        microphone: { mode in script.record(mode); return script.currentState },
        globeKeyHint: { mode in script.record(mode); return .needsManualCheck }
    )
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PermissionCenterTests {
    @Test func snapshotRunsPreflightOnlyForEachItem() async {
        let script = Script()
        let center = PermissionCenter(detectors: scriptedDetectors(script), opener: { _ in true })

        let reports = await center.snapshot()

        #expect(reports.map(\.item) == PermissionItem.allCases)
        #expect(reports.dropLast().allSatisfy { $0.state == .ok })
        #expect(reports.last?.state == .needsManualCheck)
        #expect(script.recordedModes == [.preflight, .preflight, .preflight, .preflight])
    }

    @Test func updatesStreamBroadcastsAndReplaysLatest() async {
        let script = Script()
        let center = PermissionCenter(detectors: scriptedDetectors(script), opener: { _ in true })
        var iterator = center.updates().makeAsyncIterator()

        _ = await center.snapshot()
        // 这些等待不包 TestWaits:AsyncStream 的 next() 自己响应取消,套件时限到点即交回结束、随后的断言红;
        // 本套件在主线程上,迭代器送不进 TestWaits 起的子任务
        let first = await iterator.next()
        #expect(first?.count == PermissionItem.allCases.count)
        let firstScreen = first?.first { $0.item == .screenRecording }
        #expect(firstScreen?.state == .ok)

        script.currentState = .denied
        _ = await center.snapshot()
        let second = await iterator.next()
        let secondScreen = second?.first { $0.item == .screenRecording }
        #expect(secondScreen?.state == .denied)

        // 新订阅回放最近快照
        var replayIterator = center.updates().makeAsyncIterator()
        let replay = await replayIterator.next()
        #expect(replay == second)
    }

    @Test func requestAuthorizationUsesRequestModeAndUpdatesSingleItem() async {
        let script = Script()
        let center = PermissionCenter(detectors: scriptedDetectors(script), opener: { _ in true })
        _ = await center.snapshot()

        script.currentState = .denied
        let state = await center.requestAuthorization(for: .microphone)

        #expect(state == .denied)
        #expect(script.recordedModes.last == .request)
        #expect(center.latest.first { $0.item == .microphone }?.state == .denied)
        #expect(center.latest.filter { $0.item != .microphone }.dropLast().allSatisfy { $0.state == .ok })
        #expect(center.latest.last?.state == .needsManualCheck)
    }

    @Test func requestAuthorizationBeforeSnapshotAppendsSingleReport() async {
        let center = PermissionCenter(detectors: .uniform(.ok), opener: { _ in true })
        let state = await center.requestAuthorization(for: .screenRecording)
        #expect(state == .ok)
        #expect(center.latest.map(\.item) == [.screenRecording])
    }

    @Test func worksThroughSourcingExistential() async {
        let sourcing: any PermissionSourcing = PermissionCenter(
            detectors: .uniform(.ok),
            opener: { _ in true }
        )
        let reports = await sourcing.snapshot()
        #expect(reports.count == PermissionItem.allCases.count)
        #expect(reports.allSatisfy { $0.state == .ok })
    }

    @Test func noopPermissionsStaysEmpty() async {
        let reports = await NoopPermissions().snapshot()
        #expect(reports.isEmpty)
    }

    @Test func patrolLifecycleIsSafe() async throws {
        let center = PermissionCenter(detectors: .uniform(.ok), opener: { _ in true })
        // 先订阅广播再开巡检:等第一轮巡检的广播,不按时长(并发负载下巡检调度可能晚于任意固定时长,工单 02)
        var updates = center.updates().makeAsyncIterator()
        center.startPatrol(every: .milliseconds(10))
        _ = await updates.next()
        center.stopPatrol()
        #expect(!center.latest.isEmpty) // 至少巡检过一轮;停表后不再崩溃/泄漏
    }

    /// 真 API 只读冒烟:preflight 模式绝不弹窗;状态落在合法集合内(具体值随机器 TCC 状态而变)。
    @Test func systemPreflightIsReadOnlyAndSane() async {
        let system = PermissionDetectors.system()

        let screen = await system.detector(for: .screenRecording)(.preflight)
        #expect(screen == .ok || screen == .undetermined)

        let control = await system.detector(for: .deviceControl)(.preflight)
        #expect(control == .ok || control == .undetermined)

        let mic = await system.detector(for: .microphone)(.preflight)
        #expect([PermissionState.ok, .undetermined, .denied].contains(mic))

        // 🌐键无 API 可查:request 模式也不会弹任何框
        let globe = await system.detector(for: .globeKeyHint)(.request)
        #expect(globe == .needsManualCheck)
    }
}
