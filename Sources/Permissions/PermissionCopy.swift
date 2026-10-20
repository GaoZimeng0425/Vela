import Foundation

/// 权限引导文案(spec §4.14)。
/// denied 必须显式说明「拒绝过不会再弹窗,需手动打开」——TCC 实测教训:拒绝过的项系统永不复弹。
public enum PermissionCopy {

    public static func title(for item: PermissionItem) -> String {
        switch item {
        case .screenRecording: return "录屏与系统录音"
        case .deviceControl: return "设备控制和数据访问"
        case .microphone: return "麦克风"
        case .globeKeyHint: return "🌐键设为「无操作」"
        }
    }

    public static func guidance(for report: PermissionReport) -> String {
        switch report.state {
        case .ok:
            return "已授权,无需处理。"
        case .undetermined:
            return "尚未授权。点「去授权」会弹出系统确认框,同意后即可使用;也可直接打开系统设置为 Vela 勾选。"
        case .denied:
            return "此权限拒绝过不会再弹窗,需手动打开系统设置为 Vela 勾选。"
        case .needsManualCheck:
            return "无法自动检测:请打开 系统设置 → 键盘,确认「按下🌐键」选择「无操作」,否则按 fn 说话会触发输入法切换(ADR-0006)。"
        }
    }
}

/// 菜单栏联动汇总(工单:缺权限时菜单显示红点 + 缺失清单;红点与清单由 AppShell/StatusSurface 消费)。
/// 🌐键恒 needsManualCheck:只进提示清单,不点红点——否则红点永不熄灭。
public enum PermissionSummary {

    /// 需要处理的缺失项(红点依据):undetermined / denied。
    public static func actionableMissing(in reports: [PermissionReport]) -> [PermissionReport] {
        reports.filter { $0.state == .undetermined || $0.state == .denied }
    }

    /// 无法自动检测、仅提示的项(如 🌐键)。
    public static func manualHints(in reports: [PermissionReport]) -> [PermissionReport] {
        reports.filter { $0.state == .needsManualCheck }
    }

    /// 红点判据。
    public static func hasBlocking(in reports: [PermissionReport]) -> Bool {
        !actionableMissing(in: reports).isEmpty
    }

    /// 巡检绿灯判据(spec §4.14 验收:权限齐备后巡检绿灯)。
    public static func isAllSatisfied(in reports: [PermissionReport]) -> Bool {
        actionableMissing(in: reports).isEmpty
    }
}

/// 一行权限状态(纯值;设置页只负责渲染与路由 action)。
public struct PermissionRow: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        /// 未决定:触发系统确认框
        case requestAuthorization
        /// 拒绝过 / 无法检测:只能去系统设置手动开
        case openSettings
    }

    public let item: PermissionItem
    public let title: String
    /// nil = 已授权,不可点
    public let action: Action?

    public init(item: PermissionItem, title: String, action: Action?) {
        self.item = item
        self.title = title
        self.action = action
    }
}

extension PermissionCopy {
    /// 展示顺序:越靠前越关键(没有设备控制,Agent 读不了屏幕也操作不了)。
    /// 🌐键不再展示:热键改为 KeyboardShortcuts 组合键,不用 fn(ADR-0012)。
    static let displayOrder: [PermissionItem] = [.deviceControl, .microphone, .screenRecording]

    public static func row(for report: PermissionReport) -> PermissionRow {
        let name = title(for: report.item)
        switch report.state {
        case .ok:
            return PermissionRow(item: report.item, title: "✅ \(name)", action: nil)
        case .undetermined:
            return PermissionRow(item: report.item, title: "⚠️ \(name):未授权 — 点此授权", action: .requestAuthorization)
        case .denied:
            return PermissionRow(item: report.item, title: "⛔️ \(name):已拒绝 — 去系统设置开启", action: .openSettings)
        case .needsManualCheck:
            return PermissionRow(item: report.item, title: "ℹ️ \(name)— 去键盘设置确认", action: .openSettings)
        }
    }

    /// 只列 `displayOrder` 里的项,按其顺序。
    public static func rows(for reports: [PermissionReport]) -> [PermissionRow] {
        reports
            .filter { displayOrder.contains($0.item) }
            .sorted { (displayOrder.firstIndex(of: $0.item) ?? .max) < (displayOrder.firstIndex(of: $1.item) ?? .max) }
            .map(row(for:))
    }
}
