import Foundation

/// 门控中间件(ADR-0025 第 9 节):整条规则链判一遍 → 去掉不用问的 → 剩下的合成一张卡 → 按回答折算 → 交给内层。
/// 记忆按对话(`ConversationApprovals`),不传就自带一份新的 = 独立会话。
/// `permissions`:权限档与「始终允许」清单,每次裁决现读;nil = 不按档位、不套清单。
public actor GatedExecutor: ToolExecuting {
    public nonisolated let specs: [ToolSpec]
    private let inner: any ToolExecuting
    private let chain: GateChain
    private let approver: any Approving
    private let scene: @Sendable (ToolCall) async -> GateScene
    private let conversation: ConversationApprovals
    private let permissions: PermissionState?
    private let foreground: ForegroundUse?
    private let onDecision: @Sendable (GateDecision) async -> Void
    /// 正挂着的那张卡与等它的:一次只挂一张。文字全同的共用回答(值是回答),不同的与高危的等它答完再来(值是 nil)
    private var asking: (card: GateChain.Card, waiters: [(card: GateChain.Card, continuation: CheckedContinuation<Approval?, Never>)])?

    public static let changedSinceAsked = "界面和刚才问的时候不一样了,这一步没有执行。重新 look 再决定。"

    public static let changedDefinition = "这个工具在用户回答之前换过了,这一步没有执行。要做就重新调用一次。"

    public static let changedScript = "脚本文件和刚才问的时候不一样了,这一步没有执行。看一眼现在的内容再决定跑不跑。"

    public static let deniedBySettings = "用户在设置里不允许这个动作,没有执行。"

    public init(
        inner: any ToolExecuting,
        chain: GateChain,
        approver: any Approving,
        scene: @escaping @Sendable (ToolCall) async -> GateScene = { _ in GateScene() },
        conversation: ConversationApprovals = ConversationApprovals(),
        permissions: PermissionState? = nil,
        foreground: ForegroundUse? = nil,
        onDecision: @escaping @Sendable (GateDecision) async -> Void = { _ in }
    ) {
        self.specs = inner.specs
        self.inner = inner
        self.chain = chain
        self.approver = approver
        self.scene = scene
        self.conversation = conversation
        self.permissions = permissions
        self.foreground = foreground
        self.onDecision = onDecision
    }

    /// 裁决的结果:执行,或带着结果收尾
    private enum Verdict {
        case run
        case stop(ToolResult)
    }

    public func execute(_ call: ToolCall) async throws -> ToolResult {
        if let refusal = await inner.refusalBeforeGate(call) { return refusal }
        while true {
            let scene = await scene(call)
            // 取现场要读盘、问 git,这工夫运行可能被停了
            try Task.checkCancellation()
            let items: [GateAsk]
            switch chain.judge(call, in: scene) {
            case .reject(let reason):
                await report(call, ruleID: nil, reason: reason, outcome: .rejected)
                return .failure(reason)
            case .items(let judged): items = judged
            }
            guard !items.isEmpty else { return try await inner.execute(call) }
            guard let verdict = try await decide(call, items) else { continue }
            if case .stop(let result) = verdict { return result }
            return try await run(call, items, scene)
        }
    }

    /// 先看用户给这个动作单独选的;再往下:高危的(没有 `always`)留下、始终要问,其余过权限档、清单、这场对话的记忆。
    /// nil = 重新裁决
    private func decide(_ call: ToolCall, _ items: [GateAsk]) async throws -> Verdict? {
        var asks = items
        if let permissions {
            // 档位与清单一次拿齐:分两次拿,中间被改了就对不上是按哪一份放的行
            let settings = permissions.snapshot()
            asks = []
            for item in items {
                switch item.userChooses ? settings.permission(item.kind.key) : .follow {
                case .follow: break
                case .ask:
                    asks.append(item.askingEveryTime)
                    continue
                case .allow:
                    await report(call, ruleID: item.kind.key, reason: Self.text(item), outcome: .alwaysAllowed)
                    continue
                case .deny:
                    await report(call, ruleID: nil, reason: Self.deniedBySettings, outcome: .rejected)
                    return .stop(.failure(Self.deniedBySettings))
                }
                guard let key = item.always?.key else {
                    asks.append(item)
                    continue
                }
                if settings.mode == .autoApprove {
                    await report(call, item, outcome: .autoApproved)
                } else if settings.rules.contains(key) {
                    await report(call, ruleID: key, reason: Self.text(item), outcome: .alwaysAllowed)
                } else {
                    asks.append(item)
                }
            }
        }
        if let denied = asks.first(where: { $0.refusal != nil && conversation.decision(for: $0.kind.key) == false }) {
            await report(call, denied, outcome: .deniedBefore)
            return .stop(ToolResult(effect: .refused, detail: denied.refusal ?? ""))
        }
        let conversation = conversation
        let remembered = { (ask: GateAsk) in ask.always != nil && conversation.decision(for: ask.kind.key) == true }
        for ask in asks where remembered(ask) {
            await report(call, ask, outcome: .remembered)
        }
        asks.removeAll(where: remembered)
        guard !asks.isEmpty else { return .run }
        return try await ask(call, asks, all: items)
    }

    private func ask(_ call: ToolCall, _ asks: [GateAsk], all: [GateAsk]) async throws -> Verdict? {
        let card = GateChain.card(asks)
        if asking != nil {
            let answer = await withCheckedContinuation { asking?.waiters.append((card, $0)) }
            if Task.isCancelled {
                await report(call, asks, card, outcome: .cancelled)
                throw CancellationError()
            }
            guard let answer, answer != .recheck, !overruled(asks) else { return nil }
            return try await shared(answer, call, asks, card, all: all)
        }
        // 弹卡前记下:卡挂着的时候 server、插件可能换了定义
        let asked = definitions(behind: asks)
        asking = (card, [])
        var settled: Approval?
        defer { release(with: settled) }
        let started = ContinuousClock.now
        let answer = await approver.approve(request(asks, card))
        let waitMs = started.duration(to: .now).milliseconds
        // 等放行的时候运行被停了:记一笔就收尾。用户点的那下不作数,不进记忆、不写清单
        if Task.isCancelled {
            await report(call, asks, card, outcome: .cancelled, waitMs: waitMs)
            throw CancellationError()
        }
        // 卡挂着时在设置里改成了不允许:重新裁决(结果是拒),旧卡上点的不算
        if denied(asks) { return nil }
        // 同意是对旧定义点的:不记、不执行;等着同一张卡的拿不到这个回答,重新裁决
        if answer == .allowed || answer == .always, definitions(behind: asks) != asked {
            await report(call, asks, card, outcome: .approved, waitMs: waitMs, always: false)
            return .stop(ToolResult(effect: .refused, detail: Self.changedDefinition))
        }
        settled = answer
        return try await fold(answer, call, asks, card, all: all, waitMs: waitMs)
    }

    private func denied(_ asks: [GateAsk]) -> Bool {
        guard let settings = permissions?.snapshot() else { return false }
        return asks.contains { $0.userChooses && settings.permission($0.kind.key) == .deny }
    }

    /// 排队等别人那张卡的工夫,设置里改过了:不能照那张卡的回答过
    private func overruled(_ asks: [GateAsk]) -> Bool {
        guard let settings = permissions?.snapshot() else { return false }
        return asks.contains { ask in
            guard ask.userChooses else { return false }
            let choice = settings.permission(ask.kind.key)
            return choice == .deny || (choice == .ask && ask.always != nil)
        }
    }

    /// 卡上各件所属前缀(`mcp-tool:<server>/`、`plugin-action:<插件>/`)现在的定义指纹;没有指纹的那几类是空的
    private func definitions(behind asks: [GateAsk]) -> [String?] {
        let known = permissions?.definitions ?? [:]
        return asks.map { ask in
            ask.kind.key.firstIndex(of: "/").flatMap { known[String(ask.kind.key[...$0])] }
        }
    }

    private func release(with answer: Approval?) {
        guard let asking else { return }
        self.asking = nil
        // 高危的各问各的:文字全同也不共用回答
        let shareable = asking.card.alwaysScope != nil
        for waiter in asking.waiters {
            waiter.continuation.resume(returning: shareable && waiter.card == asking.card ? answer : nil)
        }
    }

    private func request(_ asks: [GateAsk], _ card: GateChain.Card) -> ApprovalRequest {
        let conversation = conversation
        let permissions = permissions
        return ApprovalRequest(
            reason: card.reason, alwaysScope: permissions == nil ? nil : card.alwaysScope,
            onceAlsoRemembers: card.onceAlsoRemembers,
            covered: {
                let settings = permissions?.snapshot()
                return asks.allSatisfy { ask in
                    // 设置里改成直接允许或不允许的,卡都不用挂了:收掉重新裁决
                    if ask.userChooses, let choice = settings?.permission(ask.kind.key),
                       choice == .allow || choice == .deny { return true }
                    guard let key = ask.always?.key else { return false }
                    return settings?.rules.contains(key) == true || conversation.decision(for: ask.kind.key) == true
                }
            })
    }

    /// 几个按钮怎么记,只在这里折算
    private func fold(_ answer: Approval, _ call: ToolCall, _ asks: [GateAsk], _ card: GateChain.Card, all: [GateAsk],
                      waitMs: Int) async throws -> Verdict? {
        var always = false
        switch answer {
        case .recheck: return nil
        case .withdrawn, .denied, .expired:
            // 只问前台的被拒:记到这场对话
            if answer == .denied, Self.refusal(of: asks) != nil { conversation.remember(asks.map(\.kind), allowed: false) }
            return try await turnedDown(answer, call, asks, card, waitMs: waitMs)
        case .always where permissions != nil && card.alwaysScope != nil:
            // 写进清单之后才上报:说了「始终」,清单里就得有
            let keys = asks.compactMap(\.always?.key)
            keys.forEach { permissions?.allowAlways($0) }
            // 卡弹出之后改成了每次都问的,写不进:只算这一次
            let rules = permissions?.alwaysRules ?? []
            always = keys.allSatisfy(rules.contains)
        case .allowed, .always:
            // 前台那类记到这场对话;其余只这一次
            conversation.remember(asks.filter { $0.refusal != nil }.map(\.kind), allowed: true)
        }
        await report(call, asks, card, outcome: .approved, waitMs: waitMs, always: always)
        return try await recheck(call, all: all)
    }

    /// 卡上只问前台时,拒绝回给模型的话
    private static func refusal(of asks: [GateAsk]) -> String? {
        asks.count == 1 ? asks.first?.refusal : nil
    }

    /// 共用别人那张卡的回答:放行按只这一次过,不放行的同样收场
    private func shared(_ answer: Approval, _ call: ToolCall, _ asks: [GateAsk], _ card: GateChain.Card,
                        all: [GateAsk]) async throws -> Verdict {
        switch answer {
        case .withdrawn, .denied, .expired:
            return try await turnedDown(answer, call, asks, card, waitMs: nil)
        case .allowed, .always, .recheck:
            await report(call, asks, card, outcome: .remembered)
            return try await recheck(call, all: all)
        }
    }

    private func turnedDown(_ answer: Approval, _ call: ToolCall, _ asks: [GateAsk], _ card: GateChain.Card,
                            waitMs: Int?) async throws -> Verdict {
        if answer == .withdrawn {
            await report(call, asks, card, outcome: .withdrawn, waitMs: waitMs)
            return .stop(.approvalWithdrawn)
        }
        await report(call, asks, card, outcome: .denied, waitMs: waitMs)
        // 只问前台的被拒:任务不中止,告诉模型改用后台做法
        if answer == .denied, let refusal = Self.refusal(of: asks) {
            return .stop(ToolResult(effect: .refused, detail: refusal))
        }
        throw GateDenied(reason: card.reason)
    }

    /// 高危的与读过脚本的,放行后、执行前整条链重判一次:与刚才问的不一样就不执行。只重判这一次,不再弹卡。
    /// 看整次判出的(`all`)而不只卡上那几件:命令那一类记住了、卡上只问前台时,脚本照样可能被换
    private func recheck(_ call: ToolCall, all: [GateAsk]) async throws -> Verdict {
        guard all.contains(where: \.recheck) else { return .run }
        let current = await scene(call)
        try Task.checkCancellation()
        if case .items(let now) = chain.judge(call, in: current) {
            // 内容编号单独比:那几行没变、别处加了东西的,卡面看不出来
            if Set(now.map(\.kind)) == Set(all.map(\.kind)), now.map(\.fingerprint) == all.map(\.fingerprint),
               GateChain.card(now).reason == GateChain.card(all).reason {
                return .run
            }
        }
        let script = call.name == "run_script" && all.contains { $0.fingerprint != nil }
        return .stop(ToolResult(effect: .refused, detail: script ? Self.changedScript : Self.changedSinceAsked))
    }

    /// 判出过前台那一件的(不管怎么过的),记一笔用了前台
    private func run(_ call: ToolCall, _ asks: [GateAsk], _ scene: GateScene) async throws -> ToolResult {
        guard let foreground, asks.contains(where: { $0.kind.key == ForegroundRule.key }) else {
            return try await inner.execute(call)
        }
        foreground.begin(ForegroundRule.appName(for: call, in: scene))
        do {
            let result = try await inner.execute(call)
            foreground.finish(result.effect)
            return result
        } catch {
            foreground.finish(nil) // 半路停下的不知道做到了哪一步,按用过算
            throw error
        }
    }

    // MARK: - 记录

    private static func text(_ ask: GateAsk) -> String {
        ask.detail.map { "\(ask.question)\n\($0)" } ?? ask.question
    }

    private func report(_ call: ToolCall, ruleID: String?, reason: String, outcome: GateDecision.Outcome) async {
        await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ruleID, reason: reason, outcome: outcome))
    }

    private func report(_ call: ToolCall, _ ask: GateAsk, outcome: GateDecision.Outcome) async {
        await report(call, ruleID: ask.ruleID, reason: Self.text(ask), outcome: outcome)
    }

    /// 一张卡问几件就记几行;等了多久只写第一行
    private func report(_ call: ToolCall, _ asks: [GateAsk], _ card: GateChain.Card, outcome: GateDecision.Outcome,
                        waitMs: Int? = nil, always: Bool? = nil) async {
        for (index, ask) in asks.enumerated() {
            await onDecision(GateDecision(callID: call.id, tool: call.name, ruleID: ask.ruleID, reason: card.reason,
                                          outcome: outcome, waitMs: index == 0 ? waitMs : nil,
                                          always: outcome == .approved ? always : nil))
        }
    }
}
