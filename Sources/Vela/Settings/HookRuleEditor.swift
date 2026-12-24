import AgentCore
import StatusSurface
import SwiftUI

/// 添加或编辑一条钩子规则的弹窗里的草稿:文字照填的留着,落成规则时才收拾(`rule`)。
/// 两种:调 MCP 工具(server、tool、参数),或跑一条命令(事件载荷的 JSON 写在它的标准输入上,ADR-0028 第 15 节)
struct HookRuleDraft: Equatable {
    /// 跑命令的那种(true)还是调 MCP 工具的那种(false);也是身份的一部分,改已有的那条时不能换
    var runsCommand = false
    var event: String
    var server: String
    var tool: String
    /// 要跑的那条命令
    var command = ""
    /// JSON 对象的文本;留空 = 不传参数。跑命令的那种没有参数可写
    var input = ""
    /// 秒;留空 = 默认
    var timeout = ""
    var blocks = false

    init(existing: HookRule?) {
        event = existing?.event ?? HookWire.eventNames[0]
        server = existing?.server ?? ""
        tool = existing?.tool ?? ""
        guard let existing else { return }
        runsCommand = existing.command != nil
        server = existing.server ?? ""
        tool = existing.tool ?? ""
        command = existing.command ?? ""
        input = existing.input.map { String(decoding: (try? JSONEncoder().encode($0)) ?? Data(), as: UTF8.self) } ?? ""
        timeout = existing.timeout == HookWire.defaultTimeout ? "" : Self.text(existing.timeoutSeconds)
        blocks = existing.blockOnFailure
    }

    /// 落成一条规则。写不成结构的两处(参数不是 JSON 对象、时限不是数)在这里放一个能过的值,由 `localProblems` 另报
    var rule: HookRule {
        HookRule(event: event,
                 action: runsCommand
                     ? .command(command.trimmingCharacters(in: .whitespacesAndNewlines))
                     : .mcpTool(server: server.trimmingCharacters(in: .whitespaces),
                                tool: tool.trimmingCharacters(in: .whitespaces), input: Self.object(input)),
                 timeout: Self.duration(timeout) ?? HookWire.defaultTimeout, blockOnFailure: blocks)
    }

    /// 写不成结构的地方:读的那一套查不到(根本写不进文件),只能在这里查。
    /// 空白的命令不在这里报:读的那一套按「缺 command」报
    var localProblems: [String] {
        var problems: [String] = []
        if !runsCommand, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, Self.object(input) == nil {
            problems.append("参数要是一个 JSON 对象({…})")
        }
        if !timeout.trimmingCharacters(in: .whitespaces).isEmpty, Self.duration(timeout) == nil {
            problems.append("时限要是正数(秒),最多 \(Int(HookRule.maxTimeout.components.seconds))")
        }
        return problems
    }

    /// 改已有的那条落回去的样子:身份(事件、类型、server、工具、命令)以原规则为准——弹窗里这些格子禁用了,
    /// 这里再兜一道:就算它们变了,落回去的还是原来那一条,不会多出一条;能改的只有参数、时限、失败拦不拦
    func amended(existing: HookRule) -> HookRule {
        let action: HookAction
        switch existing.action {
        case .command:
            action = existing.action
        case .mcpTool(let server, let tool, _):
            action = .mcpTool(server: server, tool: tool, input: rule.input)
        }
        return HookRule(event: existing.event, action: action, timeout: rule.timeout, blockOnFailure: rule.blockOnFailure)
    }

    private static func object(_ text: String) -> JSONValue? {
        guard let data = text.data(using: .utf8), let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object = value else { return nil }
        return value
    }

    /// 秒数换成时限(同解析的换算与范围:正数、不超过上限);不是数、出界的都是 nil
    private static func duration(_ text: String) -> Duration? {
        guard let seconds = Double(text.trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds > 0,
              seconds <= Double(HookRule.maxTimeout.components.seconds) else { return nil }
        return .milliseconds((seconds * 1000).rounded())
    }

    /// 秒数写成文字:原样读得回来的最短写法(0.25 写 0.25,不留成 0.2);整数不带小数点
    static func text(_ seconds: Double) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
    }
}

/// 添加或编辑一条钩子规则
struct HookRuleEditor: View {
    @ObservedObject var model: AgentConfigSettingsModel
    @State private var draft: HookRuleDraft
    /// 保存被拦下时的问题;格子一改就清掉
    @State private var failure: [String] = []
    @Environment(\.dismiss) private var dismiss
    /// 改已有的那一条(非 nil):身份字段不能改,落回时以原规则为准
    private let existing: HookRule?
    private var isExisting: Bool { existing != nil }

    init(model: AgentConfigSettingsModel, existing: HookRule?) {
        self.model = model
        _draft = State(initialValue: HookRuleDraft(existing: existing))
        self.existing = existing
    }

    /// 换上(或加上)这一条之后的整份规则:校验查的是整份。「添加」时顶掉了现有的一条不算数——那由 `newRuleProblems` 另报。
    /// 改已有的那条身份以原规则为准(`amended`),按身份落回原位,不会多出一条
    private var candidate: HookConfig {
        let rule = existing.map { draft.amended(existing: $0) } ?? draft.rule
        var rules = model.hooks.config.rules
        if let index = rules.firstIndex(where: { $0.identity == rule.identity }) {
            rules[index] = rule
        } else {
            rules.append(rule)
        }
        return HookConfig(rules: rules)
    }

    private var problems: [String] {
        draft.localProblems + (isExisting ? [] : model.newRuleProblems(draft.rule)) + HookConfig.fileProblems(candidate) + failure
    }

    /// 能选的 server:mcp.json 里现在生效的;这一条写着、清单里已经没有的也留着,让人看见它断了
    private var serverNames: [String] {
        let names = model.mcp.config.servers.map(\.name)
        return draft.server.isEmpty || names.contains(draft.server) ? names : names + [draft.server]
    }

    var body: some View {
        EditorFrame(title: isExisting ? "编辑钩子规则" : "添加钩子规则", isSaving: model.saving, problems: problems,
                    cancel: { dismiss() }, save: { Task { await save() } }) {
            Hinted(hint: "调 MCP 工具,还是跑一条命令。也是这一条的身份:要换,删掉重加。") {
                Picker("类型", selection: $draft.runsCommand) {
                    Text("调 MCP 工具").tag(false)
                    Text("跑命令").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(isExisting)
            }
            Hinted(hint: "循环走到这个时刻时调用。") {
                Picker("事件", selection: $draft.event) {
                    ForEach(HookWire.eventNames, id: \.self) { event in
                        Text(HookEventLabel.menuTitle(event)).tag(event)
                    }
                }
                .disabled(isExisting)
            }
            if draft.runsCommand {
                LongField(name: "命令", text: $draft.command, lines: 1...8, monospaced: true,
                          hint: "在用户的登录 shell 里跑。事件载荷的 JSON 写在它的标准输入上;"
                              + "输出一个 JSON 对象回给循环,不输出就是没有意见。标准错误会并进回执,日志写文件。")
                    .disabled(isExisting)
            } else {
                if serverNames.isEmpty {
                    LabeledContent("MCP server") {
                        Text("还没有,先在上面添加")
                            .foregroundStyle(SurfaceColors.secondaryText)
                    }
                } else {
                    Picker("MCP server", selection: $draft.server) {
                        ForEach(serverNames, id: \.self) { name in
                            Text(name).tag(name)
                        }
                    }
                    .disabled(isExisting)
                }
                Hinted(hint: "这个 server 上的工具名,照它给的清单写。") {
                    TextField("工具", text: $draft.tool)
                        .disabled(isExisting)
                }
                LongField(name: "参数", text: $draft.input, lines: 1...8, monospaced: true,
                          hint: "JSON 对象,留空是不传。字符串里的 ${路径} 从事件载荷里取,如 ${call.name}、${step}。")
            }
            Hinted(hint: "一次调用最多等多久,最多 60。挂在每一步都走的时刻上,别给长了。") {
                ShortField(name: "最多等(秒,留空是 \(HookWire.defaultTimeout.components.seconds))", text: $draft.timeout)
            }
            Hinted(hint: "钩子失败(超时、没跑成、连不上)时拦下;在这个时刻拦不了的话,当没意见。") {
                Picker("失败时", selection: $draft.blocks) {
                    Text("不拦").tag(false)
                    Text("拦下").tag(true)
                }
                .pickerStyle(.segmented)
            }
        }
        .onChange(of: draft) { _, _ in failure = [] }
    }

    private func save() async {
        switch await model.save(hooks: candidate) {
        case .success: dismiss()
        case .failure(let error): failure = error.texts
        }
    }
}
