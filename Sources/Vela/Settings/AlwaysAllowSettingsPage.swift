import AgentCore
import StatusSurface
import SwiftUI

/// 「始终允许」页(ADR-0025):清单逐条移除、全部移除,顺带说明权限档在哪切、管到哪。
/// 这里只读不添:规则只能从审批卡上点「始终允许」进来(对着那一次动作点,看得到范围)。
struct AlwaysAllowSettingsPage: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        Form {
            Section {
                Text("权限档在对话窗口输入框下方切换:只读规划(只留看屏、查控件、查应用、打开应用、搜索和读网页,"
                    + "搜索词和网址会发给联网服务)、"
                    + "标准(要确认的动作弹审批卡)、自动放行(只有高危动作才问)。重启后仍是上次选的。"
                    + "高危动作(发送、删除、付款、改系统、往外传这一类)每次都问,清单管不到,"
                    + "除非你在插件设置里把那个动作选成直接允许。"
                    + "这一档和下面的清单,对哪种来源起头的任务都一样算,Webhook 与定时也在内。")
                    .font(DesignTokens.Typography.body)
            } header: {
                Text("权限档")
            }

            // 清单单独一个视图、直接观察 PermissionOptions:它的变化不经过 AppEnvironment
            ConversationSection(options: env.permissionOptions)
            RulesSection(options: env.permissionOptions)
        }
        .formStyle(.grouped)
    }
}

extension ConversationApprovals.Entry {
    /// 设置页这一行写什么:同意的写范围;记住的拒绝只有前台
    var title: String { allowed ? scope : "不让用前台" }
}

/// 这场对话里记下的:每行一条,带移除
struct ConversationSection: View {
    @ObservedObject var options: PermissionOptions

    var body: some View {
        Section {
            if options.conversationEntries.isEmpty {
                Text("这场对话里还没有。")
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
            ForEach(options.conversationEntries, id: \.key) { entry in
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: entry.allowed ? "checkmark.bubble" : "xmark")
                        .foregroundStyle(SurfaceColors.secondaryText)
                        .frame(width: DesignTokens.Spacing.xl) // 两种图标宽窄不一,定宽才对得齐文字
                    Text(entry.title)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    Button("移除") { options.forgetInConversation(entry.key) }
                        .controlSize(.small)
                        .help("移除后,这类动作下一次照旧问")
                }
            }
            if !options.conversationEntries.isEmpty {
                RemoveAllButton(message: "这些动作在这场对话里下一次照旧问。") { options.forgetConversation() }
            }
        } header: {
            Text("这场对话里")
        } footer: {
            SectionFooter("在审批卡上点「允许」同意用前台,或拒绝用前台,会记在这里,到这场对话结束为止。")
        }
    }
}

/// 清单:每行一条,带移除
private struct RulesSection: View {
    @ObservedObject var options: PermissionOptions

    var body: some View {
        Section {
            if options.rules.isEmpty {
                Text("还没有始终允许的规则。")
                    .foregroundStyle(SurfaceColors.secondaryText)
            }
            ForEach(options.rules) { rule in
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(SurfaceColors.secondaryText)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(rule.label.kind).font(DesignTokens.Typography.label).foregroundStyle(SurfaceColors.secondaryText)
                        Text(rule.label.target)
                            .font(DesignTokens.Typography.mono)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Button("移除") { options.revoke(rule.key) }
                        .controlSize(.small)
                        .help("移除后,这类动作下一次照旧弹审批卡")
                }
            }
            if !options.rules.isEmpty {
                RemoveAllButton(message: "这 \(options.rules.count) 类动作下一次照旧弹审批卡。") { options.revokeAll() }
            }
        } header: {
            Text("始终允许的规则")
        } footer: {
            SectionFooter("在审批卡(任务卡或状态浮窗)上点「始终允许」会记在这里:以后同类动作不再问。"
                + "移除后这类动作下一次照旧弹审批卡。插件动作在插件设置里也能选。清单存在 ~/.vela/always-allow.json;"
                + "在 Vela 之外改过的不加载。")
        }
    }
}

/// 「全部移除…」:找不回来,先确认
private struct RemoveAllButton: View {
    let message: String
    let remove: () -> Void
    @State private var isConfirming = false

    var body: some View {
        Button("全部移除…", role: .destructive) { isConfirming = true }
            .confirmationDialog("全部移除?", isPresented: $isConfirming, titleVisibility: .visible) {
                Button("全部移除", role: .destructive, action: remove)
            } message: {
                Text(message)
            }
    }
}
