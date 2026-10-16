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
            return "尚未授权。点「去授权」会弹出系统确认框,同意后即可使用;也可直接打开系统设置为 VoiceOS 勾选。"
        case .denied:
            return "此权限拒绝过不会再弹窗,需手动打开系统设置为 VoiceOS 勾选。"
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
