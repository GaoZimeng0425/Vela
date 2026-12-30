import AgentCore
import Foundation

/// 问用户的工具(ADR-0063):主 Agent 拿不准时停下来让用户选,答完才继续。与 DSH 的 `ask_user_question` 同一口径:
/// 参数扁平(工具目录没有嵌套与枚举,同 MCP 工具的压法),`options` 一行一个「标签 | 说明」;回给模型紧凑 JSON。
/// 不过放行链(问问题不是动作,三档权限都能用),只给主 Agent——干活 Agent 没人答。
/// 话先到、调用后到的照放行卡的规矩让路(`yields`),不挂卡、按未执行回给模型让它先读新话(ADR-0060)。
/// 用户跳过、到点没答都不算同意,如实回给模型,让它按自己的假设往下做并说明。
/// 调用时状态浮窗出一句「想问你:…」(声明在工具目录上,ADR-0062)
@MainActor
public final class AskUserTool: ToolExecuting {
    /// 挂卡之前问一句此刻该不该让开(用户有话在等着读);组装根接运行器的
    public var yields: @MainActor () -> Bool = { false }

    public let center: QuestionCenter

    public init(center: QuestionCenter) {
        self.center = center
    }

    public nonisolated let specs: [ToolSpec] = [AskUserTool.spec]

    public nonisolated func execute(_ call: ToolCall) async throws -> ToolResult { try await perform(call) }

    private func perform(_ call: ToolCall) async throws -> ToolResult {
        guard let question = Self.text(call, "question") else { return .failure("缺 question(问的话,一句)") }
        let parsed = Self.options(call.string("options"))
        guard parsed.count <= Self.optionLimit else {
            return .failure("选项最多 \(Self.optionLimit) 个,挑最可能的;要问的超过一件就分几次问")
        }
        let multiple = call.bool("multi_select") ?? false
        guard !multiple || !parsed.isEmpty else { return .failure("multi_select 要给了 options 才有意义;让用户自己写的不要它") }
        // 让路:与放行卡同一条规矩(ADR-0060),问与挂卡之间没有 await
        if yields() { return .questionWithdrawn }
        let asked = call.number("timeout_seconds").flatMap { $0 > 0 ? Duration.milliseconds(Int64($0 * 1_000)) : nil }
        let asking = QuestionCenter.Asking(question: question, options: parsed.map(\.option), multiple: multiple,
                                           header: Self.text(call, "header"), detail: Self.text(call, "detail"),
                                           recommended: parsed.firstIndex(where: \.isRecommended))
        let answer: QuestionCenter.Answer
        do {
            answer = try await center.ask(asking, timeout: asked)
        } catch {
            throw CancellationError() // 运行被停止:卡已收走,这一轮按停止收尾
        }
        switch answer {
        case .selected(let picked, let custom):
            return .success(Self.render(options: asking.options, picked: picked, custom: custom))
        case .skipped:
            return .success("用户跳过了这个问题,没有回答(不算同意)。按你自己的判断往下做,在回复里说明你是怎么定的")
        case .timedOut:
            return .success("等了 \(QuestionCenter.describe(asked ?? center.timeout)) 用户没有回答(不算同意)。"
                + "先做别的,或按你自己的假设往下做,在回复里说明")
        }
    }

    // MARK: - 参数

    /// 一行一个「标签 | 说明」,与它是不是推荐项;模型常给空的当没给
    static func options(_ written: String?) -> [(option: QuestionCenter.Option, isRecommended: Bool)] {
        guard let written else { return [] }
        return written.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            let (label, marked) = unmark(parts[0].trimmingCharacters(in: .whitespaces))
            guard !label.isEmpty else { return nil }
            let note = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            return (QuestionCenter.Option(label: label, description: note.isEmpty ? nil : note), marked)
        }
    }

    /// 推荐项的标记:标签末尾的「(推荐)」(半角、全角括号都认),也认 DSH 写法的「(Recommended)」
    static let recommendedMarks = ["(推荐)", "（推荐）", "(Recommended)", "(recommended)"]

    /// 去掉标签末尾的推荐标记
    private static func unmark(_ label: String) -> (String, Bool) {
        for mark in recommendedMarks where label.hasSuffix(mark) {
            return (String(label.dropLast(mark.count)).trimmingCharacters(in: .whitespaces), true)
        }
        return (label, false)
    }

    /// 选项最多几个
    static let optionLimit = 8

    /// 回给模型的答案:紧凑 JSON,选了哪几个标签、自己写了什么(与 DSH 同形:`selected` + `custom`)。
    /// 自由回答(没有选项)只有 `custom`
    static func render(options: [QuestionCenter.Option], picked: [Int], custom: String?) -> String {
        var object: [String: JSONValue] = [:]
        if !options.isEmpty {
            object["selected"] = .array(picked.compactMap { options.indices.contains($0) ? .string(options[$0].label) : nil })
        }
        if let custom { object["custom"] = .string(custom) }
        return JSONValue.object(object).encoded()
    }

    /// 模型常给没用的可选参数填空串,当没给
    private static func text(_ call: ToolCall, _ key: String) -> String? {
        guard let value = call.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    // MARK: - 工具定义(说明跟着工具走:用户可以整份换掉系统提示词,只有这些说明永远在)

    nonisolated static let spec = ToolSpec(name: MainAgentToolName.askUser, description: """
    问用户一句:拿不准、且做错了代价大(要删东西、要花钱、要往外发、方向可能整个错)才问;能自己定的不要问,在回复里说明你怎么定的。\
    question 是问的话,一次只问一件;options 一行一个「标签 | 说明」,2–5 个,推荐项放第一个、标签末尾加「(推荐)」;\
    不给 options 就是让用户自己写。multi_select 为 true 可多选(要给了 options);header 是小标题;detail 是补充说明;\
    timeout_seconds 是最多等多少秒。用户跳过或没答不算同意:按你的假设往下做,并在回复里说明。
    """, parameters: [
        ToolParam(type: "string", name: "question", description: "问的话,一句"),
        ToolParam(type: "string", name: "options", description: "一行一个「标签 | 说明」;推荐项放第一个、标签末尾加「(推荐)」;不给 = 让用户自己写", required: false),
        ToolParam(type: "boolean", name: "multi_select", description: "可多选(要给了 options)", required: false),
        ToolParam(type: "string", name: "header", description: "小标题,两三个字", required: false),
        ToolParam(type: "string", name: "detail", description: "补充说明(背景、取舍)", required: false),
        ToolParam(type: "number", name: "timeout_seconds", description: "最多等多少秒;不填用默认", required: false),
    ], needsFreshObservation: false, toast: "想问你:{question}")
}
