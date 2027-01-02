import HotkeyCenter
import SwiftUI

/// 热键页(工单 17 / 18):录制三个全局组合键 + 确认阈值。
/// 冲突校验在 `HotkeyRecorder` 里(系统快捷键、菜单由库查;三个热键之间不得重复)。
struct HotkeySettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment
    @AppStorage(PointingToolbar.onDemandKey) private var toolbarOnDemand = false

    var body: some View {
        Form {
            Section {
                recorder(for: .dictation)
                recorder(for: .agent)
            } header: {
                Text("按住说话")
            } footer: {
                SectionFooter("按住组合键说话,松开结束;按一下就松开 = 打断当前会话。")
            }
            Section {
                recorder(for: .handsFree)
            } header: {
                Text("免提")
            } footer: {
                SectionFooter("按一下开始 Agent 免提收音,再按一下结束。")
            }
            Section {
                ForEach(PointingToolKey.allCases, id: \.rawValue) { key in
                    PointingToolKeyRecorder(key) { env.hotkeyComboChanged() }
                }
                Toggle("指点工具栏用到才显示", isOn: $toolbarOnDemand)
            } header: {
                Text("指点工具键")
            } footer: {
                SectionFooter("按住 Agent 键说话时按住它,就装填那个指点工具;松手卸下。只在说话期间生效,平时不占键。"
                    + "默认是 Agent 键的修饰键加数字;清掉就恢复默认。"
                    + "打开「用到才显示」后,说话时先不浮出工具栏,按了工具键才出来。")
            }
            Section {
                ChatWindowHotkeyRecorder { env.hotkeyComboChanged() } // 与别的录制控件同一个收口:没录过的指点工具键跟着让路
            } header: {
                Text("对话窗口")
            } footer: {
                SectionFooter("按一下打开文字对话窗口,再按一下收起。")
            }
            Section {
                TodoPanelHotkeyRecorder { env.hotkeyComboChanged() } // 与别的录制控件同一个收口:没录过的指点工具键跟着让路
            } header: {
                Text("待办面板")
            } footer: {
                SectionFooter("按一下打开待办面板,再按一下收起。默认 ⌃⌥T,可以改成别的组合;清掉就没有热键,走菜单或对话窗口输入框上方的待办胶囊。")
            }
            Section {
                thresholdSlider
            } header: {
                Text("按住多久才算")
            } footer: {
                SectionFooter("短于这个时长就松开算点按,只用来打断;0 = 一按下就开始。")
            }
        }
        .formStyle(.grouped)
        .onAppear { env.refreshHotkeyLabels() }
    }

    private func recorder(for action: HotkeyAction) -> some View {
        HotkeyRecorder(action) { env.hotkeyComboChanged() }
    }

    private var thresholdSlider: some View {
        let range = HotkeyPreferences.holdThresholdRange
        return LabeledContent("\(env.holdThresholdMs) ms") {
            Slider(
                value: Binding(
                    get: { Double(env.holdThresholdMs) },
                    set: { env.setHoldThreshold(ms: Int($0)) }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 10
            )
        }
    }
}
