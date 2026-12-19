import Foundation

// 外部挂钩(ADR-0028 第 12 节):按事件的名字挂上来、载荷是 JSON 的挂钩来源。MCP 的钩子走这条路,适配器在组装根;
// 这里只定线格式——外部挂钩回的 JSON 怎么翻译成那个点的结论、认不出时怎么看通用写法。
// 事件载荷怎么变成 JSON、按事件名挂的表在 `LoopExternal.swift`。循环与事件实例不认识任何来源:
// 对它们,外部挂钩只是又一个注册上来的闭包

// MARK: - 调用

/// 外部挂钩的一次调用:给它事件的载荷(`LoopEvent.hookInput`),交回它回包里的文字(一个 JSON 对象;nil = 这次没有结论)。
/// 来源自己的实现在 `call` 里把错接住,不往外抛(ADR-0028 第 4 节);真抛了,这里当没意见并报一条。
/// 停止(`CancellationError`)不算错:原样放出去,循环照旧按打断收尾
public struct LoopExternalCaller: Sendable {
    public let call: @Sendable (_ input: JSONValue) async throws -> String?
    /// 回包翻译不出结论这类问题报到这里(适配器接到问题通道)
    public let report: @Sendable (String) -> Void

    public init(call: @escaping @Sendable (_ input: JSONValue) async throws -> String?,
                report: @escaping @Sendable (String) -> Void = { _ in }) {
        self.call = call
        self.report = report
    }
}

/// 配置里写了循环没有的事件
public struct HookWireError: Error, Equatable, Sendable {
    public let event: String
    public init(event: String) { self.event = event }
}

// MARK: - 线格式

public enum HookWire {
    /// 一次调用最多等多久(规则没写时):钩子站在循环的每个点上,每一步都要等它,所以比工具调用的时限短得多
    public static let defaultTimeout: Duration = .seconds(10)

    /// 能挂外部挂钩的事件:循环还在发的 14 个点与 4 种播报,名字与事件类型上的固定名字相同
    public static let eventNames: [String] = [
        RunDidStart.name, InputDidArrive.name, StepBoundary.name, CompactionWillRun.name, ObservationWillRecord.name,
        RequestWillSend.name, RequestDidFail.name, ReplyWillRecord.name, PlanCalls.name, CallWillExecute.name,
        ResultWillRecord.name, TurnWillEnd.name, TurnDidEnd.name, RunDidEnd.name,
        Thinking.name, TextDelta.name, Executing.name, ToolFinished.name,
    ]

    /// 一次调用到结论:调 → 解析回包 → 先按本点的形状翻译,认不出再看通用写法 → 都不行报一条、当没意见。
    /// 停止原样抛出去
    static func reply<R: LoopReply>(_ caller: LoopExternalCaller, event: String, input: JSONValue,
                                    decode: (JSONValue) -> R?) async throws -> R {
        let text: String?
        do {
            text = try await caller.call(input)
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            caller.report("调用失败:\(error)")
            return .noOpinion
        }
        guard let text else { return .noOpinion }
        guard let value = parse(text) else {
            caller.report("回包不是一个 JSON 对象")
            return .noOpinion
        }
        // 本点的形状认得出就是它——包括明确说的「没意见」({"skip": false} 这种),不报
        if let reply = decode(value) { return reply }
        if let reply = decode(compat(value, event: event, input: input)) { return reply }
        if isVacant(value) { return .noOpinion }
        caller.report("回的内容翻译不成 \(event) 的结论")
        return .noOpinion
    }

    /// 只通知的事件上的一次调用:回包不看。停止原样放出去
    static func notify(_ caller: LoopExternalCaller, input: JSONValue) async throws {
        do {
            _ = try await caller.call(input)
        } catch let cancelled as CancellationError {
            throw cancelled
        } catch {
            caller.report("调用失败:\(error)")
        }
    }

    /// 回包文字 → JSON 对象。首尾的代码围栏(```json … ```,一行或多行)剥掉;不是 JSON、不是对象都是 nil(当没意见)
    public static func parse(_ text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if trimmed.hasPrefix("```") {
            // 夹在围栏里的才是回包:从第一个 { 到最后一个 }
            guard let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}") else { return nil }
            body = String(trimmed[open...close])
        } else {
            body = trimmed
        }
        guard let value = JSONValue.parse(body), case .object = value else { return nil }
        return value
    }

    /// 没有一句话的回包:空对象,或者里面只有空的容器({"verdicts": {}} 这种)。算没意见,不报
    static func isVacant(_ value: JSONValue) -> Bool {
        switch value {
        case .object(let fields): return fields.values.allSatisfy(isVacant)
        case .array(let items): return items.allSatisfy(isVacant)
        default: return false
        }
    }

    /// 通用写法(Claude Code 的钩子回包,它的 `mcp_tool` 钩子工具不用改就能用;ADR-0028 第 12 节):只在本点的形状认不出时才看。
    /// 映射是定死的几处——拦(`decision: "block"`、`permissionDecision: "deny"`)在「调用执行前」拦下这次调用、「调用编排」上全部不执行、
    /// 「步边界」上收口;`continue: false` 在「步边界」上收口;`additionalContext` 在能追加条目的三个点上追加一条话。
    /// 别的点、别的写法不映射
    static func compat(_ raw: JSONValue, event: String, input: JSONValue) -> JSONValue {
        guard case .object(let given) = raw else { return raw }
        var out: [String: JSONValue] = [:]
        // 给了空串:追加零条(空话不追加),不算翻译不成
        if let context = given["additionalContext"], canAdd(event), let texts = texts(context) {
            out["added"] = .array(texts.map(JSONValue.string))
        }
        let specific = given["hookSpecificOutput"].flatMap(fields)
        let verdict = given["decision"].flatMap(string) ?? specific?["permissionDecision"].flatMap(string)
        let reason = given["reason"].flatMap(string) ?? given["permissionDecisionReason"].flatMap(string)
            ?? specific?["permissionDecisionReason"].flatMap(string)
        let blocked = verdict == "block" || verdict == "deny"
        let stopped = given["continue"].flatMap(bool) == false
        switch event {
        case CallWillExecute.name where blocked:
            out["block"] = .string(reason ?? "钩子拦下了这次调用")
        case PlanCalls.name where blocked:
            if case .array(let calls)? = input["calls"] {
                var verdicts: [String: JSONValue] = [:]
                for index in calls.indices { verdicts[String(index)] = .object(["skip": .string(reason ?? "钩子拦下了这一步的调用")]) }
                out["verdicts"] = .object(verdicts)
            }
        case StepBoundary.name where blocked || stopped:
            out["ending"] = .object(["reason": .string(reason ?? "钩子要求这一轮到此为止")])
        default:
            break
        }
        return out.isEmpty ? raw : .object(out)
    }

    /// 规则写了「失败时拦下」、这次调用失败时,这个点的回包(各点的「拦下」)。拦不了的点没有,当没意见。
    /// `input` 是这次事件的载荷:「调用编排」要知道这一步有几个调用
    public static func blockReply(event: String, reason: String, input: JSONValue) -> String? {
        let reply: JSONValue
        switch event {
        case CallWillExecute.name:
            reply = .object(["block": .string(reason)])
        case PlanCalls.name:
            guard case .array(let calls)? = input["calls"] else { return nil }
            var verdicts: [String: JSONValue] = [:]
            for index in calls.indices { verdicts[String(index)] = .object(["skip": .string(reason)]) }
            reply = .object(["verdicts": .object(verdicts)])
        case StepBoundary.name:
            reply = .object(["ending": .object(["reason": .string(reason)])])
        case CompactionWillRun.name:
            reply = .object(["skip": .bool(true)])
        case TurnWillEnd.name:
            reply = .object(["again": .object(["perStep": .array([.string(reason)])])])
        case RequestDidFail.name:
            reply = .object(["giveUp": .bool(true)])
        default:
            return nil
        }
        return reply.encoded()
    }

    /// 能追加条目的三个点(ADR-0028 第 4 节「追加条目只许在三处」)
    private static func canAdd(_ event: String) -> Bool {
        [InputDidArrive.name, StepBoundary.name, TurnWillEnd.name].contains(event)
    }

    // MARK: 取值:形状不对就是取不到(翻译不成)

    static func fields(_ value: JSONValue) -> [String: JSONValue]? {
        if case .object(let object) = value { return object }
        return nil
    }

    static func string(_ value: JSONValue) -> String? {
        if case .string(let text) = value { return text }
        return nil
    }

    static func bool(_ value: JSONValue) -> Bool? {
        if case .bool(let flag) = value { return flag }
        return nil
    }

    /// 整数:小数、无穷、超出范围都取不到
    static func int(_ value: JSONValue) -> Int? {
        guard case .number(let number) = value, number.isFinite, number.rounded() == number else { return nil }
        return Int(exactly: number)
    }

    /// 字符串数组;单独一个字符串也算一项。数组里有不是字符串的取不到;空串不算一项(追加一条空话没有意义)
    static func texts(_ value: JSONValue) -> [String]? {
        if let text = string(value) { return text.isEmpty ? [] : [text] }
        guard case .array(let items) = value else { return nil }
        var out: [String] = []
        for item in items {
            guard let text = string(item) else { return nil }
            if !text.isEmpty { out.append(text) }
        }
        return out
    }

    static func data(_ value: JSONValue) -> Data? {
        guard let text = string(value) else { return nil }
        return Data(base64Encoded: text)
    }

    // MARK: 放 JSON

    /// 自己会编码的值(工具调用、工具结果、工具定义这些)→ JSON
    static func json<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return .null }
        return json
    }

    /// 字节数 → base64;没有就不写这个键(线格式里不出现 null)
    static func put(_ key: String, _ value: JSONValue?, into fields: inout [String: JSONValue]) {
        if let value { fields[key] = value }
    }
}
