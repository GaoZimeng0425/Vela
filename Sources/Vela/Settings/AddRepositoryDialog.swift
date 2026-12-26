import StatusSurface
import SwiftUI

/// 「添加仓库…」的弹窗:一格地址;拉取时能取消,失败留在这里;加完列出加了哪些、跳过了哪些
struct AddRepositoryDialog: View {
    @StateObject private var form: AddRepositoryForm
    @Environment(\.dismiss) private var dismiss

    init(model: PluginSettingsModel) {
        _form = StateObject(wrappedValue: AddRepositoryForm(model: model))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                AddRepositorySections(address: $form.address, isPulling: form.isPulling, failure: form.failure,
                                      added: form.added, submit: form.submit)
            }
            .formStyle(.grouped)
            .scrollFade() // 弹窗是另一扇窗,SettingsWindow 那一处套不到
            HStack(spacing: DesignTokens.Spacing.sm) {
                Spacer()
                if form.added == nil {
                    Button(form.isPulling ? "停止拉取" : "取消") {
                        if form.isPulling { form.cancel() } else { dismiss() }
                    }
                    .keyboardShortcut(.cancelAction)
                    Button("添加", action: form.submit)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!form.canSubmit)
                } else {
                    Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(DesignTokens.Spacing.lg)
        }
        .frame(width: 480, height: 320)
        .onDisappear { form.cancel() }
    }
}

struct AddRepositorySections: View {
    @Binding var address: String
    let isPulling: Bool
    let failure: String?
    let added: PluginRepositoryChange?
    let submit: () -> Void

    var body: some View {
        if let added {
            Section("加好了,插件都还关着") {
                ForEach(PluginChangeText.notes(added), id: \.self) { PluginNoteRow(note: $0) }
            }
        } else {
            Section {
                Hinted(hint: "先下载、列出来,不会运行里面的任何东西。只支持公开仓库,私有的先克隆到本机再选文件夹。") {
                    TextField("仓库", text: $address, prompt: Text("owner/repo、GitHub 网址或本机文件夹路径"))
                        .autocorrectionDisabled()
                        .onSubmit(submit)
                        .disabled(isPulling)
                }
                Button("选择文件夹…") {
                    if let path = PluginPaths.pick(directory: true) { address = path }
                }
                .disabled(isPulling)
                if isPulling {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Caption("正在拉取…")
                    }
                }
                if let failure { Warning(failure) }
            } header: {
                Text("添加仓库")
            }
        }
    }
}
