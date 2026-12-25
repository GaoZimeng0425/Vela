import Foundation

/// 审批规则链(ADR-0025 第 9 节):有序规则,整链判一遍,问的几件合成一张卡。
public struct GateChain: Sendable {
    public let rules: [any GateRule]

    public init(rules: [any GateRule]) {
        self.rules = rules
    }

    /// 标准链。前台放最后:前面拒了就轮不到它记「动过手」。前台规则记着这次运行动没动过手,每次运行建一条链
    public static func standard(shown: ShownMark = ShownMark()) -> GateChain {
        GateChain(rules: [TerminalEnterRule(), LogoutRule(), QuitKeyRule(), QuitAppRule(), RunShortcutRule(), ReadImageRule(),
                          ScriptRule(), MCPToolRule(), DangerRule(), ForegroundRule(shown: shown)])
    }

    /// 要问的一件,带着是哪条规则提的(对「始终允许」清单要问回那条规则)
    struct Item: Sendable {
        let ask: GateAsk
        let rule: any GateRule
    }

    enum Verdict: Sendable {
        case reject(String)
        case items([Item])
    }

    /// 按序判;有一条拒了,后面的不再判
    func judge(_ call: ToolCall, in scene: GateScene) -> Verdict {
        var items: [Item] = []
        for rule in rules {
            switch rule.judge(call, in: scene) {
            case .pass: continue
            case .reject(let reason): return .reject(reason)
            case .ask(let asks): items += asks.map { Item(ask: $0, rule: rule) }
            }
        }
        return .items(items)
    }

    /// 一张卡上写什么
    struct Card: Sendable, Equatable {
        /// 第一行问话,第二行起命令块
        let reason: String
        let conversationScope: String
        /// 每一件都给得起才有
        let alwaysScope: String?
        /// 只问前台时 false:不出「放行」
        let offersOnce: Bool
        /// 有「放行」,而点它还会把前台那一类记到这场对话
        let onceAlsoRemembers: Bool
    }

    static func card(_ asks: [GateAsk]) -> Card {
        // 同一条命令的几类共用一句问话与命令块,只写一遍
        let question = unique(asks.map(\.question)).reduce("") { joined, next in
            // 前一句是问号收尾的直接接
            joined.isEmpty || joined.hasSuffix("?") || joined.hasSuffix("?") ? joined + next : "\(joined);\(next)"
        }
        let detail = asks.lazy.compactMap(\.detail).first
        var scope = unique(asks.map(\.kind.scope)).joined(separator: "、")
        let foreground = asks.contains { $0.refusal != nil }
        if foreground, asks.count > 1 { scope += "。点「放行」:前台整场都同意,其余只这一次" }
        let always = asks.compactMap(\.always)
        // 含前台的合卡不给「始终允许」:一键会把命令和全局前台一起永久写进清单
        let offersAlways = always.count == asks.count && !(foreground && asks.count > 1)
        return Card(reason: detail.map { "\(question)\n\($0)" } ?? question,
                    conversationScope: scope,
                    alwaysScope: offersAlways ? unique(always.map(\.scope)).joined(separator: "、") : nil,
                    offersOnce: !(foreground && asks.count == 1),
                    onceAlsoRemembers: foreground && asks.count > 1)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
