import Foundation

// MARK: - 审批规则链的词汇(ADR-0025 第 9 节)

/// 链上的一条规则:只判「这次调用要不要问」,不弹卡、不记账(那是 `GatedExecutor`)。
public protocol GateRule: Sendable {
    func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement
}

public enum GateJudgement: Sendable, Equatable {
    case pass
    /// 无法放行:不问用户,以失败结果回喂
    case reject(String)
    case ask([GateAsk])
}

/// 「同意」记到哪一类上。`scope` 是给用户看的范围
public struct GateClass: Sendable, Hashable {
    public let key: String
    public let scope: String

    public init(key: String, scope: String) {
        self.key = key
        self.scope = scope
    }
}

/// 要问用户的一件事
public struct GateAsk: Sendable, Equatable {
    public let ruleID: String
    public let kind: GateClass
    /// nil = 高危:每次都问,不看清单与记忆,卡上没有「始终允许」
    public let always: AlwaysRule?
    /// 一句,不带换行
    public let question: String
    /// 命令块(命令原文、图片路径、MCP 参数)
    public let detail: String?
    /// 非 nil = 只问一次、拒绝也记住,拒绝时回给模型的话;只有前台给
    public let refusal: String?
    /// 放行后执行前再裁决一次:高危三类,与读过脚本文件的命令
    public let recheck: Bool
    /// 问的时候读到的脚本内容编号,执行前比一遍;没读脚本是 nil
    public let fingerprint: String?
    /// 这一件用户能单独选权限(`kind.key` 就是选法的键);只有插件动作
    public let userChooses: Bool

    public init(ruleID: String, kind: GateClass, always: AlwaysRule? = nil, question: String, detail: String? = nil,
                refusal: String? = nil, recheck: Bool = false, userChooses: Bool = false, fingerprint: String? = nil) {
        self.ruleID = ruleID
        self.kind = kind
        self.always = always
        self.question = question
        self.detail = detail
        self.refusal = refusal
        self.recheck = recheck
        self.userChooses = userChooses
        self.fingerprint = fingerprint
    }

    /// 用户选了每次都问:去掉「始终」,不记、不共用别的卡的回答
    var askingEveryTime: GateAsk {
        GateAsk(ruleID: ruleID, kind: kind, question: question, detail: detail, refusal: refusal,
                recheck: recheck, userChooses: userChooses, fingerprint: fingerprint)
    }
}

/// 这次调用会按到的控件(高危规则按它认)
public struct GateControl: Sendable, Equatable {
    public let role: String
    public let label: String
    public let isTextInput: Bool
    /// 自己有 AXPress
    public let pressable: Bool
    /// 控件实际属于哪个应用,不是任务的目标
    public let bundleID: String?
    public let appName: String?

    public init(role: String, label: String, isTextInput: Bool = false, pressable: Bool = false,
                bundleID: String? = nil, appName: String? = nil) {
        self.role = role
        self.label = label
        self.isTextInput = isTextInput
        self.pressable = pressable
        self.bundleID = bundleID
        self.appName = appName
    }
}

/// 一次调用的现场
public struct GateScene: Sendable {
    /// 落点应用
    public let bundleID: String?
    public let appName: String?
    public let appPID: pid_t?
    /// 这次调用会按到的控件,由近到远(自己、上一级、上两级)。同步 AX,有预算;只有高危规则读
    public let controls: @Sendable () -> [GateControl]
    /// 这条命令要跑的脚本文件里踩中的高危;组现场时读好,规则只拿值
    public let scripts: ScriptInspection

    /// 这个网址在这场会话里出现过没有(读网页的规则读);没接记录的按没出现过
    public let seenAddress: @Sendable (WebAddress) -> Bool

    public init(bundleID: String? = nil, appName: String? = nil, appPID: pid_t? = nil,
                controls: @escaping @Sendable () -> [GateControl] = { [] }, scripts: ScriptInspection = .none,
                seenAddress: @escaping @Sendable (WebAddress) -> Bool = { _ in false }) {
        self.scripts = scripts
        self.seenAddress = seenAddress
        self.bundleID = bundleID
        self.appName = appName
        self.appPID = appPID
        self.controls = controls
    }
}
