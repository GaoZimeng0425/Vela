import Speaker
import SwiftUI

/// 通用页:声音反馈开关。
struct GeneralSettingsPage: View {
    @AppStorage(NSSoundFeedback.enabledKey) private var soundEnabled = true

    var body: some View {
        Form {
            Section {
                Toggle("声音反馈", isOn: $soundEnabled)
            } footer: {
                SectionFooter("开始收音、完成、出错时播放提示音。")
            }
        }
        .formStyle(.grouped)
    }
}
