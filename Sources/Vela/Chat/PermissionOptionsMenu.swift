import AgentCore
import SwiftUI

/// 对话窗口输入框下方的权限档菜单(ADR-0025):一粒胶囊显示当前档,点开三档任选。
/// 只管当面发起的任务;定时、Webhook 起头的任务始终按「标准」。每次启动回到「标准」,这里不存档。
struct PermissionOptionsMenu: View {
    @ObservedObject var options: PermissionOptions

    var body: some View {
        Menu {
            ForEach(PermissionMode.allCases, id: \.self) { mode in
                Button { options.select(mode) } label: {
                    if mode == options.mode {
                        Label("\(mode.title) · \(mode.detail)", systemImage: "checkmark")
                    } else {
                        Text("\(mode.title) · \(mode.detail)")
                    }
                }
            }
            Divider()
            Text("定时与 Webhook 起头的任务始终按「标准」;每次启动回到「标准」")
        } label: {
            HStack(spacing: 4) {
                Image(systemName: Self.symbol(for: options.mode))
                Text(options.mode.title)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Self.tint(for: options.mode))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.white.opacity(0.07)))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("权限档:\(options.mode.title)——\(options.mode.detail)")
        .accessibilityLabel("权限档")
        .accessibilityValue(options.mode.title)
    }

    /// 标准档不抢眼;放宽与收紧都用颜色提醒现在不是标准档
    private static func tint(for mode: PermissionMode) -> Color {
        switch mode {
        case .standard: Color.white.opacity(0.45)
        case .autoApprove: .orange
        case .readOnly: Color(red: 0.55, green: 0.78, blue: 1.0)
        }
    }

    private static func symbol(for mode: PermissionMode) -> String {
        switch mode {
        case .standard: "shield"
        case .autoApprove: "checkmark.shield"
        case .readOnly: "eye"
        }
    }
}
