import Foundation

// MARK: - 规则表(ADR-0008:默认直通,前置规则表触发 confirm)

/// 门控裁决。
public enum Verdict: Sendable, Equatable {
    case pass
    /// 需要用户放行(reason 面板展示;ruleID 供会话内同类放行记忆)
    case confirm(ruleID: String, reason: String)
    /// 无法放行(比如面板没法如实展示的命令):不问用户,以失败结果回喂,大脑自行改道
    case reject(reason: String)
}

/// 门控判定(纯函数,可单测)。
public protocol GateKeeping: Sendable {
    func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict
}

/// 规则表:终端回车(含带换行的打字)/ 任意 ⌘Q / run_shortcut / run_script / quit_app。
public struct RuleTableGateKeeper: GateKeeping {
    /// 终端类 bundle id(集成终端的编辑器也算)。
    public static let terminalBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.todeskg.iterm2",
        "dev.warp.Warp-Stable",
        "dev.zap.Zap",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.mitchellh.ghostty",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",  // Cursor(集成终端)
    ]

    /// 回车键位:Return / 小键盘 Enter
    static let returnKeyCodes: Set<UInt8> = [0x24, 0x4C]
    /// 终端里等同回车的 ctrl 组合:ctrl+m(CR)、ctrl+j(LF)、ctrl+o(bash 执行并取下一行)
    static let controlEnterKeyCodes: Set<UInt8> = [0x2E, 0x26, 0x1F]

    public init() {}

    public func verdict(for call: ToolCall, frontmostBundleID: String?) -> Verdict {
        // 按键按**解析后的语义**判(与 press_key 发事件用同一个 KeyChord):
        // 字符串比对会被修饰键/空白变体绕过(shift+enter、ctrl+m、"enter\t"…)
        let chord = call.name == "press_key" ? call.string("key").flatMap(KeyChord.parse) : nil
        let inTerminal = frontmostBundleID.map(Self.terminalBundleIDs.contains) ?? false
        // 规则 1:终端上的回车(任意修饰键)或等效 ctrl 组合;
        // 规则 4:往终端打带换行的文字,效果同回车——共用一条规则,放行一次本会话都过
        let pressesEnter = chord.map(Self.isEnterLike) ?? false
        let typesNewline = call.name == "type_text"
            && (call.string("text")?.contains(where: \.isNewline) ?? false)
        if inTerminal, pressesEnter || typesNewline {
            return .confirm(ruleID: "terminal-enter", reason: "终端里按回车会执行命令,确认要执行吗?")
        }
        // 规则 2:任意带 ⌘ 的 Q(⌘Q 退出应用、⇧⌘Q 注销)
        if let chord, chord.modifiers.contains(.command), chord.mainKeyCode == KeyChord.letterKeys["q"] {
            return .confirm(ruleID: "cmd-q", reason: "⌘Q 会退出当前应用,确认吗?")
        }
        // 规则 3:快捷指令可含「运行 Shell 脚本」,能力等价执行命令
        if call.name == "run_shortcut" {
            let name = call.string("name") ?? "?"
            return .confirm(ruleID: "run-shortcut", reason: "快捷指令「\(name)」可能包含 Shell 脚本等动作,放行执行?")
        }
        // 规则 6:退出应用(与 ⌘Q 同理);放行记忆按应用名(同一应用本链只问一次,换一个重问)。
        // 名字进面板与规则 id:缺名字、过长、带换行/不可见字符的直接拒,不让用户对着看不全的名字点放行
        if call.name == "quit_app" {
            guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
                return .reject(reason: "quit_app 缺少应用名")
            }
            let hidden = name.unicodeScalars.contains {
                [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            }
            guard !hidden else { return .reject(reason: "应用名里有换行或不可见字符,面板无法如实展示,已拒绝") }
            guard name.count <= 80 else { return .reject(reason: "quit_app 应用名过长") }
            return .confirm(ruleID: "quit-app:\(name.lowercased())", reason: "退出「\(name)」?有未保存内容时应用会自己提示保存")
        }
        // 规则 5:shell 命令每条都要放行,面板展示完整命令;放行记忆按命令(同一条本会话只问一次,换一条重问)。
        // 面板没法完整如实展示的命令(空 / 超长 / 含不可见字符)直接拒绝,不让用户对着看不全的命令点放行
        if call.name == "run_script" {
            guard let command = ScriptCommand.text(of: call) else { return .reject(reason: "run_script 缺少命令") }
            if let problem = ScriptCommand.undisplayableReason(command) { return .reject(reason: problem) }
            return .confirm(ruleID: "run-script:\(command)", reason: "执行命令?\n\(command)")
        }
        return .pass
    }

    static func isEnterLike(_ chord: KeyChord.Parsed) -> Bool {
        guard let main = chord.mainKeyCode else { return false }
        return returnKeyCodes.contains(main)
            || (chord.modifiers.contains(.control) && controlEnterKeyCodes.contains(main))
    }
}

// MARK: - 放行与中间件

/// 向用户请求放行(面板按钮实现;false = 拒绝/超时/取消)。
public protocol Approving: Sendable {
    func approve(reason: String) async -> Bool
}

/// 用户拒绝放行:中止整个任务(不是普通工具失败)。
public struct GateDenied: Error, Sendable, Equatable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

/// 放行记忆:放行过的规则集合。编排层把同一个实例注入每次新建的执行器,跨运行保留;
/// 主 Agent 距上次运行结束超过清理窗口、或「重新开始」时 reset(ADR-0024 第 7 节;原 ADR-0014 的延续链已退役)。
/// 锁保护的引用类型:编排层(init 同步恢复)与 actor 执行器都要同步读写。
public final class ApprovalMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<String> = []

    public init() {}

    public func grant(_ ruleID: String) {
        lock.withLock { ids.insert(ruleID) }
    }

    public func hasGranted(_ ruleID: String) -> Bool {
        lock.withLock { ids.contains(ruleID) }
    }

    /// 清空(超过清理窗口 / 首次运行 / 重新开始)。
    public func reset() {
        lock.withLock { ids.removeAll() }
    }

    /// 落盘快照与启动恢复。
    public var snapshot: Set<String> {
        lock.withLock { ids }
    }

    public func replaceAll(_ newIDs: Set<String>) {
        lock.withLock { ids = newIDs }
    }
}

/// 一次非直通的门控裁决(上报给会话记录,ADR-0020;pass 不报)。
public struct GateDecision: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        /// 用户点了放行
        case approved
        /// 用户拒绝 / 超时
        case denied
        /// 等放行时会话被打断
        case cancelled
        /// 本链已放行过同一规则,直通
        case remembered
        /// 规则表直接拒(不问用户,失败结果回喂)
        case rejected
    }

    public let callID: String
    public let tool: String
    /// 触发的规则(rejected 没有规则 id)
    public let ruleID: String?
    public let reason: String
    public let outcome: Outcome
    /// 等用户决定的毫秒数(只有真的弹了放行才有)
    public let waitMs: Int?

    public init(callID: String, tool: String, ruleID: String?, reason: String, outcome: Outcome, waitMs: Int? = nil) {
        self.callID = callID
        self.tool = tool
        self.ruleID = ruleID
        self.reason = reason
        self.outcome = outcome
        self.waitMs = waitMs
    }
}

/// 门控中间件:规则表裁决 → 需要时请求放行 → 交给内层执行。
/// 默认自带新记忆 = 独立会话(ADR-0008 原语义);编排层注入共享记忆即跨运行保留放行。
public actor GatedExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let gate: any GateKeeping
    private let approver: any Approving
    private let frontmostBundleID: @Sendable () async -> String?
    private let memory: ApprovalMemory
    private let onDecision: @Sendable (GateDecision) async -> Void

    public init(
        inner: any ToolExecuting,
        gate: any GateKeeping,
        approver: any Approving,
        frontmostBundleID: @escaping @Sendable () async -> String?,
        memory: ApprovalMemory = ApprovalMemory(),
        onDecision: @escaping @Sendable (GateDecision) async -> Void = { _ in }
    ) {
        self.specs = inner.specs
        self.inner = inner
        self.gate = gate
        self.approver = approver
        self.frontmostBundleID = frontmostBundleID
        self.memory = memory
        self.onDecision = onDecision
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        let verdict = gate.verdict(for: call, frontmostBundleID: await frontmostBundleID())
        switch verdict {
        case .pass:
            break
        case .reject(let reason):
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: nil, reason: reason, outcome: .rejected))
            return .failure(reason)
        case .confirm(let ruleID, let reason) where memory.hasGranted(ruleID):
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: .remembered))
        case .confirm(let ruleID, let reason):
            let asked = ContinuousClock.now
            let approved = await approver.approve(reason: reason)
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                          outcome: approved ? .approved : Task.isCancelled ? .cancelled : .denied, waitMs: asked.duration(to: .now).milliseconds))
            try Task.checkCancellation()
            guard approved else { throw GateDenied(reason: reason) }
            memory.grant(ruleID)
        }
        return try await inner.execute(call)
    }
}

extension Duration {
    /// 整毫秒(会话记录的计时字段统一用毫秒整数)。
    public var milliseconds: Int {
        Int(components.seconds) * 1_000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
