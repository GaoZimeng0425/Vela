/// Permissions — 权限引导与巡检。spec §4.14;ADR-0006/0007。
/// 真实现见工单 I1。
public enum PermissionItem: String, CaseIterable, Sendable {
    case screenRecording   // 录屏与系统录音
    case deviceControl     // 设备控制和数据访问(旧「辅助功能」)
    case microphone
    case globeKeyHint      // 🌐键→无操作:无法检测,只能引导
}

public enum PermissionState: Sendable, Equatable {
    case ok
    case undetermined
    case denied   // 拒绝过 → 系统不再弹窗,必须手动开
    case needsManualCheck
}

public struct PermissionReport: Sendable, Equatable {
    public let item: PermissionItem
    public let state: PermissionState
    public init(item: PermissionItem, state: PermissionState) {
        self.item = item
        self.state = state
    }
}

public protocol PermissionSourcing: Sendable {
    func snapshot() async -> [PermissionReport]
}

/// 占位实现(I0);I1 替换。
public struct NoopPermissions: PermissionSourcing {
    public init() {}
    public func snapshot() async -> [PermissionReport] { [] }
}
