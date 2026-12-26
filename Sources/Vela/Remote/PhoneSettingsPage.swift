import RemoteBridge
import StatusSurface
import SwiftUI

/// 「手机」页(ADR-0036 第 3.7 节):开关、配对二维码、在听的地址、连着的手机、换令牌,与安全说明。
/// 只读 `PhoneSettingsModel`,操作都经它
struct PhoneSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        PhoneSettingsForm(model: env.phoneSettings)
    }
}

private struct PhoneSettingsForm: View {
    @ObservedObject var model: PhoneSettingsModel
    /// 换令牌前先确认:配过对的手机全部作废
    @State private var confirmingRotation = false

    var body: some View {
        Form {
            Section {
                Toggle("允许手机连接", isOn: Binding(get: { model.listening }, set: { model.setListening($0) }))
                if let reason = model.blockedReason {
                    LabeledContent("没听成") {
                        StatusCaption(reason, symbol: "exclamationmark.triangle.fill", tint: SurfaceColors.orange, font: DesignTokens.Typography.body)
                    }
                }
            } footer: {
                SectionFooter("打开后 Vela 在本机的网络上监听,配过对的手机能连上来。默认不开;关掉后不再接受新连接,已经连着的手机在连接空闲下来后一分钟内断开。"
                    + "手机端发话、放行、看任务的界面还没做,现在只能对上版本。")
            }

            if model.listening {
                // 想开但没听成时没有地址也没有二维码,这一节整个不出,只留上面那行原因
                if !model.listenerTexts.isEmpty {
                    pairing
                }
                phones
            }

            token
        }
        .formStyle(.grouped)
        .confirmationDialog("换令牌后,配过对的手机全部作废,要重新扫码。", isPresented: $confirmingRotation, titleVisibility: .visible) {
            Button("换令牌", role: .destructive) { Task { await model.rotateToken() } }
        }
    }

    private var pairing: some View {
        Section {
            if let image = model.pairingImage {
                // 图按屏幕倍率出好了(每个模块整数个像素),照它自己的点数放,不再缩放
                Image(nsImage: image)
                    .interpolation(.none)
                    .accessibilityLabel("配对二维码")
            }
            LabeledContent("在听的地址") {
                VStack(alignment: .trailing, spacing: DesignTokens.Spacing.xs) {
                    ForEach(model.listenerTexts, id: \.self) { Text($0) }
                }
                .foregroundStyle(SurfaceColors.secondaryText)
            }
        } header: {
            Text("配对")
        } footer: {
            SectionFooter("用手机上的 Vela 扫这个二维码。")
        }
    }

    private var phones: some View {
        Section("连着的手机") {
            if model.peerRows.isEmpty {
                Text("还没有手机连过。配对后调过用的手机会出现在这里。")
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
            ForEach(model.peerRows) { row in
                LabeledContent(row.address) { Text(row.detail).foregroundStyle(SurfaceColors.secondaryText) }
            }
        }
    }

    private var token: some View {
        Section {
            Button("换令牌") { confirmingRotation = true }
            if let failure = model.tokenFailure {
                StatusCaption(failure, symbol: "exclamationmark.triangle.fill", tint: SurfaceColors.red, font: DesignTokens.Typography.body)
            }
        } footer: {
            SectionFooter("换令牌后,配过对的手机全部作废,要重新扫码。")
            SectionFooter("手机与 Mac 之间不加密:局域网、飞连两路上,同一网络里的人看得到对话内容与任务里的屏幕文字;"
                + "拿到配对码的设备能像你本人一样驱动 Vela,权限档选「自动放行」时只有高危动作才问,而卡在那台手机上就能答。")
            SectionFooter("令牌文件在 ~/.vela/remote-token,只有本机本人的账户读得到。")
        }
    }
}
