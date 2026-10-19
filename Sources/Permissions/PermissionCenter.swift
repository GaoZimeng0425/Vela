import AppKit
import Foundation

/// 巡检与引导中枢(spec §4.14;工单 I1)。
/// - 检测闭包(`PermissionDetectors`)与 URL opener 均可注入,单测不触真系统;
/// - `updates()` 汇总状态 AsyncStream:订阅即回放最近快照,`snapshot()`/`requestAuthorization` 后广播;
/// - `deepLink(to:)` 直达系统设置对应锚点;
/// - `startPatrol` 定时巡检:用户在系统设置手动开启后,红点/清单自动消。
@MainActor
public final class PermissionCenter: PermissionSourcing {

    public typealias URLOpener = @MainActor @Sendable (URL) -> Bool

    private let detectors: PermissionDetectors
    private let opener: URLOpener
    private var streams: [UUID: AsyncStream<[PermissionReport]>.Continuation] = [:]
    private var patrolTask: Task<Void, Never>?

    /// 最近一次汇总快照(广播与回放用)。
    private(set) public var latest: [PermissionReport] = []

    public init(
        detectors: PermissionDetectors = .system(),
        opener: @escaping URLOpener = { NSWorkspace.shared.open($0) }
    ) {
        self.detectors = detectors
        self.opener = opener
    }

    // MARK: - 巡检

    /// 全量预检(不触发系统弹窗),更新 `latest` 并广播。`PermissionSourcing` 见证。
    public func snapshot() async -> [PermissionReport] {
        var reports: [PermissionReport] = []
        for item in PermissionItem.allCases {
            let state = await detectors.detector(for: item)(.preflight)
            reports.append(PermissionReport(item: item, state: state))
        }
        latest = reports
        broadcast(reports)
        return reports
    }

    /// 同 `snapshot()`(菜单/引导侧的语义别名)。
    @discardableResult
    public func refresh() async -> [PermissionReport] {
        await snapshot()
    }

    /// 汇总状态流:订阅即回放最近一次快照(如有),此后每次巡检/授权后广播新快照。
    public func updates() -> AsyncStream<[PermissionReport]> {
        let id = UUID()
        return AsyncStream { continuation in
            streams[id] = continuation
            if !latest.isEmpty { continuation.yield(latest) }
            continuation.onTermination = { @Sendable [weak self] _ in
                Task { @MainActor in self?.streams[id] = nil }
            }
        }
    }

    // MARK: - 引导

    /// 触发单项授权(必要时弹系统框;拒绝过的项不会再弹,文案见 `PermissionCopy`)。
    /// 完成后更新该项并广播,返回请求后的状态。
    @discardableResult
    public func requestAuthorization(for item: PermissionItem) async -> PermissionState {
        let state = await detectors.detector(for: item)(.request)
        var reports = latest
        if let idx = reports.firstIndex(where: { $0.item == item }) {
            reports[idx] = PermissionReport(item: item, state: state)
        } else {
            reports.append(PermissionReport(item: item, state: state))
        }
        latest = reports
        broadcast(reports)
        return state
    }

    /// 直达系统设置对应面板。返回 opener 结果。
    @discardableResult
    public func deepLink(to item: PermissionItem) -> Bool {
        guard let url = PermissionDeepLink.url(for: item) else { return false }
        return opener(url)
    }

    // MARK: - 定时巡检

    /// 启动定时巡检(默认 30s):系统设置里手动开启后,无需重启即恢复绿灯。
    public func startPatrol(every interval: Duration = .seconds(30)) {
        stopPatrol()
        patrolTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                await self.refresh()
            }
        }
    }

    public func stopPatrol() {
        patrolTask?.cancel()
        patrolTask = nil
    }

    private func broadcast(_ reports: [PermissionReport]) {
        for continuation in streams.values {
            continuation.yield(reports)
        }
    }
}
