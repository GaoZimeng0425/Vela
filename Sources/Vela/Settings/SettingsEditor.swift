import StatusSurface
import SwiftUI

/// 表单弹窗共用的壳:要填的格子,底部「还不能保存」的问题清单;左上取消,右上保存(有问题或正在保存时点不了)。
/// 设置窗口里的第一张弹窗是入口配置的(ADR-0035),照 macOS 的惯例摆;agent 配置那页(ADR-0038)的弹窗也用它
struct EditorFrame<Fields: View>: View {
    let title: String
    let isSaving: Bool
    let problems: [String]
    let cancel: () -> Void
    let save: () -> Void
    /// true = `fields` 自己分好了 Section,这里不再包一层
    var sectioned = false
    /// 还没走完的下一步(不是错误):灰字写在底部,「保存」置灰
    var nextStep: String?
    var confirmTitle = "保存"
    /// false = 回车不触发确认键:它要用户亲手点(打开插件)
    var confirmsOnReturn = true
    /// 上一次没做成的原因:只说出来,确认键照样能再点
    var failure: String?
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        NavigationStack {
            Form {
                if sectioned { fields() } else { Section { fields() } }
                if let nextStep {
                    Section {
                        Text(nextStep).font(DesignTokens.Typography.caption).foregroundStyle(SurfaceColors.secondaryText)
                    }
                }
                if let failure {
                    Section { Warning(failure) }
                }
                if !problems.isEmpty {
                    Section {
                        ForEach(problems, id: \.self) { problem in
                            Warning(problem)
                        }
                    } header: {
                        Text("还不能\(confirmTitle)")
                    }
                }
            }
            .formStyle(.grouped)
            .scrollFade() // 弹窗是另一扇窗,SettingsWindow 那一处套不到
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    // 这个位置系统默认配回车;不要的明说不配
                    Button(confirmTitle, action: save)
                        .keyboardShortcut(confirmsOnReturn ? KeyboardShortcut.defaultAction : nil)
                        .disabled(!problems.isEmpty || nextStep != nil || isSaving)
                }
            }
        }
    }
}

/// 表单里一节下面的说明。系统给这个位置的颜色在浅色下不够 4.5 比 1,换成说明文字的颜色
struct SectionFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).foregroundStyle(SurfaceColors.secondaryText)
    }
}

/// 格子下面带一句说明(同模型页的数字项)
struct Hinted<Control: View>: View {
    let hint: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            control()
            Text(hint)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
        }
    }
}

/// 弹窗里要写整段文字的格子(系统提示词、参数、一行一条的清单):名字放在上面一行,格子占满一行、文字靠左,下面一句说明。
/// 表单里带名字的格子会把名字排在左边、文字靠右,一两行的值好看,整段文字不行(离屏出图看过,ADR-0038)
struct LongField: View {
    let name: String
    @Binding var text: String
    /// 显示几行;到了上限在里面滚
    var lines: ClosedRange<Int> = 2...8
    /// 等宽字体(代码、一行一条的清单)
    var monospaced = false
    let hint: String
    /// 空格子里的灰字;不给就用名字
    var prompt: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(name)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
            // 名字只当格子里的占位:表单会给带名字的格子排一个左边的名字,这里把它藏掉
            TextField(name, text: $text, prompt: prompt.map { Text($0) }, axis: .vertical)
                .labelsHidden()
                .lineLimit(lines)
                .multilineTextAlignment(.leading)
                .font(monospaced ? DesignTokens.Typography.mono : nil)
            Text(hint)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(SurfaceColors.secondaryText)
        }
    }
}

/// 弹窗里填一个数的格子:名字在左,右边一小格。留空时的默认值写进名字里(灰字的占位靠不住,离屏出图里不显示)
struct ShortField: View {
    let name: String
    @Binding var text: String

    var body: some View {
        LabeledContent(name) {
            TextField("", text: $text)
                .labelsHidden()
                .multilineTextAlignment(.leading)
                .frame(width: 96)
        }
    }
}

/// 设置清单里的一条:标题、一行等宽的细节、一句说明;右边是这一条自己的按钮,再是编辑与删除(哪个没有就不出)。
/// 入口配置那页(ADR-0035)先用的,agent 配置那页(ADR-0038)的四个清单也是它
struct SettingsRow<Extra: View>: View {
    let title: String
    let detail: String
    /// 细节与说明之间的一行人话(定时的状态),用说明那种字体
    let status: String?
    let note: String?
    /// 说明最多几行;nil = 全写出来
    let noteLineLimit: Int?
    var edit: (() -> Void)?
    var remove: (() -> Void)?
    @ViewBuilder let extra: () -> Extra

    init(title: String, detail: String, note: String?, edit: (() -> Void)?, remove: (() -> Void)?) where Extra == EmptyView {
        self.init(title: title, detail: detail, note: note, edit: edit, remove: remove) { EmptyView() }
    }

    init(title: String, detail: String, status: String? = nil, note: String?, noteLineLimit: Int? = 3, edit: (() -> Void)?,
         remove: (() -> Void)?, @ViewBuilder extra: @escaping () -> Extra) {
        self.title = title
        self.detail = detail
        self.status = status
        self.note = note
        self.noteLineLimit = noteLineLimit
        self.edit = edit
        self.remove = remove
        self.extra = extra
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(title)
                Text(detail)
                    .font(DesignTokens.Typography.monoCaption)
                    .foregroundStyle(SurfaceColors.secondaryText)
                    .textSelection(.enabled)
                if let status {
                    Text(status)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(SurfaceColors.secondaryText)
                }
                if let note, !note.isEmpty {
                    Text(note)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(SurfaceColors.secondaryText)
                        .lineLimit(noteLineLimit)
                }
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            extra()
            if let edit { Button("编辑…", action: edit).controlSize(.small).accessibilityLabel("编辑「\(title)」") }
            if let remove { Button("删除…", role: .destructive, action: remove).controlSize(.small).accessibilityLabel("删除「\(title)」") }
        }
    }
}

/// 配置文件里还有明文密钥时的一行:几处、一个按钮搬进钥匙串(ADR-0040)。没有明文就不出现
struct PlaintextSecretsRow: View {
    let file: String
    let count: Int
    let isSaving: Bool
    let store: () -> Void

    var body: some View {
        if count > 0 {
            LabeledContent {
                Button("存进钥匙串", action: store).disabled(isSaving)
            } label: {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Text("\(file) 里有 \(count) 处密钥是明文")
                    Text("存进去之后,文件里只留记号 \(ConfigSecrets.mark)。")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(SurfaceColors.secondaryText)
                }
            }
        }
    }
}

/// 设置页里打开一个配置文件、在 Finder 里显示它
enum Reveal {
    @MainActor
    static func open(_ url: URL) { NSWorkspace.shared.open(url) }

    @MainActor
    static func showInFinder(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

/// 弹窗里一段多行文字的行:空的不要
enum SettingsText {
    static func lines(_ text: String) -> [String] {
        text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// 一行一个的名字或参数(工具名、MCP 的参数):空的行不要,每行两边的空白去掉——缩进一下不该变成带空格的参数
    static func names(_ text: String) -> [String] {
        lines(text).map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
