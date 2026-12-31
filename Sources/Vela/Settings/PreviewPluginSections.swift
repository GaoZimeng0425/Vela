import Session
import StatusSurface
import SwiftUI

/// 界面预览:「插件」页与它的两种弹窗
struct PreviewPluginSections: View {
    @StateObject private var empty = PluginSettingsModel(plugins: SamplePlugins(repositories: []))
    @StateObject private var filled = PluginSettingsModel(plugins: SamplePlugins())
    private let agents = [PluginAgentChoice(id: AgentProfile.mainID), PluginAgentChoice(id: "desktop")]

    var body: some View {
        PreviewGroupTitle("插件")
        PreviewSection(title: "插件页·空的", caption: "说清插件是什么、怎么加") {
            page(empty, height: 280).task { await empty.refresh() }
        }
        PreviewSection(title: "插件页·仓库与状态", caption: "一个仓库一节,一个插件一行;状态一律有字") {
            page(filled, height: 1250).task { await filled.refresh() }
        }
        PreviewSection(title: "插件页·窄", caption: "窄的时候状态换行,按钮和开关不挤掉") {
            page(filled, height: 1400).frame(width: 420)
        }
        PreviewSection(title: "插件弹窗·头一次打开", caption: "先列出要一直运行的命令") {
            dialog(SamplePlugins.slack(review: .firstOpen), height: 800)
        }
        PreviewSection(title: "插件弹窗·平时", caption: "参数、给谁用、任务说明、能做的事、日志") {
            dialog(SamplePlugins.slack(), height: 900)
        }
        PreviewSection(title: "添加仓库弹窗", caption: "一格地址;失败的原因留在弹窗里") {
            Form {
                AddRepositorySections(address: .constant("example/private"), isPulling: false,
                                      failure: "拉不到:仓库不存在,或者是私有的。", added: nil, submit: {})
            }
            .formStyle(.grouped)
            .scrollFade()
            .frame(height: 260)
        }
    }

    private func page(_ model: PluginSettingsModel, height: CGFloat) -> some View {
        PluginsSettingsForm(model: model, agents: agents)
            .scrollDisabled(true)
            .frame(height: height)
    }

    private func dialog(_ plugin: PluginInfo, height: CGFloat) -> some View {
        Form {
            PluginDialogSections(plugin: plugin, agents: agents,
                                 draft: .constant(PluginDraft(plugin, defaultAgent: AgentProfile.mainID)),
                                 log: ["已连上 Slack"], restart: {})
        }
        .formStyle(.grouped)
        .scrollFade()
        .scrollDisabled(true)
        .frame(height: height)
    }
}
