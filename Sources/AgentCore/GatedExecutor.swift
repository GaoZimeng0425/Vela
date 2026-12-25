import Foundation

// MARK: - 放行与中间件

/// 用户对一次放行的回答(ADR-0025 起三态)。
public enum Approval: Sendable, Equatable {
    /// 拒绝 / 超时 / 运行被停止
    case denied
    /// 放行:这次运行内同一条规则不再问
    case allowed
    /// 始终允许:写进清单,以后对得上的调用都不再问
    case always
    /// 撤下:没人答,等的时候用户说了新的话(或话早已在等着读)。这个调用没有执行,这一轮不停
    case withdrawn
}

/// 向用户请求放行(面板按钮实现)。
public protocol Approving: Sendable {
    /// alwaysRule:这条规则能「始终允许」时它记进清单的样子;nil = 卡上不出「始终允许」
    func approve(reason: String, alwaysRule: AlwaysRule?) async -> Approval
}

/// 用户拒绝放行:中止整个任务(不是普通工具失败)。
public struct GateDenied: Error, Sendable, Equatable {
    public let reason: String
    public init(reason: String) { self.reason = reason }
}

/// 放行记忆:一次运行内放行过的规则集合(隔离单位是干活 Agent 的这次运行,ADR-0024 4.2 第 1 条;
/// 原 ADR-0014 的延续链已退役)。每次运行新建一个,编排层注入这次运行的执行器。
/// 锁保护的引用类型:编排层与 actor 执行器都要同步读写。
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

    /// 清空。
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
        /// 用户点了放行(或始终允许,见 `always`)
        case approved
        /// 用户拒绝 / 超时
        case denied
        /// 等放行时会话被打断
        case cancelled
        /// 这次运行内放行过同一规则,直通
        case remembered
        /// 规则表直接拒(不问用户,失败结果回喂)
        case rejected
        /// 权限档是「自动放行」:没问就过(ADR-0025)
        case autoApproved
        /// 对上了「始终允许」清单:没问就过(ADR-0025)
        case alwaysAllowed
        /// 等放行时用户说了新的话,卡撤下,没有执行(2026-12-24)
        case withdrawn
    }

    public let callID: String
    public let tool: String
    /// 触发的规则(rejected 没有规则 id;alwaysAllowed 是清单里那一条的键)
    public let ruleID: String?
    public let reason: String
    public let outcome: Outcome
    /// 等用户决定的毫秒数(只有真的弹了放行才有)
    public let waitMs: Int?
    /// 用户点的是「始终允许」(只有 approved 时有;ADR-0025)
    public let always: Bool?

    public init(callID: String, tool: String, ruleID: String?, reason: String, outcome: Outcome, waitMs: Int? = nil,
                always: Bool? = nil) {
        self.callID = callID
        self.tool = tool
        self.ruleID = ruleID
        self.reason = reason
        self.outcome = outcome
        self.waitMs = waitMs
        self.always = always
    }
}

/// 门控中间件:规则表裁决 → 需要时请求放行 → 交给内层执行。
/// 默认自带新记忆 = 独立会话(ADR-0008 原语义);编排层注入共享记忆即跨运行保留放行。
/// `permissions`(ADR-0025):权限档与「始终允许」清单,每次裁决现读;nil = 不按档位、不套清单
/// (没接权限设置的装配)。
public actor GatedExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let gate: any GateKeeping
    private let approver: any Approving
    private let frontmostBundleID: @Sendable () async -> String?
    private let memory: ApprovalMemory
    private let permissions: PermissionState?
    private let onDecision: @Sendable (GateDecision) async -> Void
    /// 正在等的放行,按规则:同一条规则同时来了几个调用时只问一次(ADR-0026 第 7 节),后到的等这一份的回答。
    /// 值是等的那些;没有在等的规则不在里面
    private var asking: [String: [CheckedContinuation<Approval, Never>]] = [:]

    public init(
        inner: any ToolExecuting,
        gate: any GateKeeping,
        approver: any Approving,
        frontmostBundleID: @escaping @Sendable () async -> String?,
        memory: ApprovalMemory = ApprovalMemory(),
        permissions: PermissionState? = nil,
        onDecision: @escaping @Sendable (GateDecision) async -> Void = { _ in }
    ) {
        self.specs = inner.specs
        self.inner = inner
        self.gate = gate
        self.approver = approver
        self.frontmostBundleID = frontmostBundleID
        self.memory = memory
        self.permissions = permissions
        self.onDecision = onDecision
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        let verdict = gate.verdict(for: call, frontmostBundleID: await frontmostBundleID())
        switch verdict {
        case .pass:
            break
        case .reject(let reason):
            await report(call, ruleID: nil, reason: reason, outcome: .rejected)
            return .failure(reason)
        case .confirm(let ruleID, let reason):
            // 自动放行档、对上「始终允许」清单的:不问就过(各记一笔,会话记录里分得清是怎么过的)。
            // 档位与清单一次拿齐:分两次拿,中间被改了就对不上是按哪一份放的行
            if let permissions {
                let settings = permissions.snapshot()
                if settings.mode == .autoApprove {
                    await report(call, ruleID: ruleID, reason: reason, outcome: .autoApproved)
                    break
                }
                if let matched = gate.alwaysMatch(ruleID: ruleID, allowed: settings.rules) {
                    await report(call, ruleID: matched, reason: reason, outcome: .alwaysAllowed)
                    break
                }
            }
            if memory.hasGranted(ruleID) {
                await report(call, ruleID: ruleID, reason: reason, outcome: .remembered)
                break
            }
            // 同一条规则已经在等(同一步里并行读同一个文件夹的几张图):不再各弹一张卡,等那一份的回答。
            // 那一份被拒,这个调用也按放行被拒收尾;运行被停止时照旧报取消
            if asking[ruleID] != nil {
                let answer = await withCheckedContinuation { asking[ruleID, default: []].append($0) }
                if Task.isCancelled {
                    await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: .cancelled))
                    throw CancellationError()
                }
                if answer == .withdrawn {
                    await report(call, ruleID: ruleID, reason: reason, outcome: .withdrawn)
                    return .approvalWithdrawn
                }
                guard answer != .denied else { throw GateDenied(reason: reason) }
                await report(call, ruleID: ruleID, reason: reason, outcome: .remembered)
                break
            }
            // 先到的这一个在自己的任务里问:停止时放行照旧立刻以拒绝返回。问完(放行、被拒、取消)再放等的
            asking[ruleID] = []
            var settled = Approval.denied
            defer {
                for waiter in asking.removeValue(forKey: ruleID) ?? [] { waiter.resume(returning: settled) }
            }
            let asked = ContinuousClock.now
            // 这条规则不能始终允许、或这次运行不套清单的:卡上不出「始终允许」
            let rule = permissions == nil ? nil : gate.alwaysRule(for: ruleID)
            let answer = await approver.approve(reason: reason, alwaysRule: rule)
            let waitMs = asked.duration(to: .now).milliseconds
            // 等放行的时候运行被停了:记一笔就收尾。用户点的那下不作数——不记进运行内记忆,也不写清单,
            // 免得会话记录说「已始终允许」、清单里却没有
            if Task.isCancelled {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .cancelled, waitMs: waitMs))
                throw CancellationError()
            }
            if answer == .withdrawn {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .withdrawn, waitMs: waitMs))
                settled = .withdrawn
                return .approvalWithdrawn
            }
            guard answer != .denied else {
                await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                              outcome: .denied, waitMs: waitMs))
                throw GateDenied(reason: reason)
            }
            // 记下了再说「始终」:清单写进去之后才上报
            memory.grant(ruleID)
            let always = answer == .always && rule != nil
            if always, let rule { permissions?.allowAlways(rule.key) }
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason,
                                          outcome: .approved, waitMs: waitMs, always: always))
            settled = answer
        }
        return try await inner.execute(call)
    }

    private func report(_ call: ToolCall, ruleID: String?, reason: String, outcome: GateDecision.Outcome) async {
        await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: outcome))
    }
}

extension Duration {
    /// 整毫秒(会话记录的计时字段统一用毫秒整数)。
    public var milliseconds: Int {
        Int(components.seconds) * 1_000 + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}
