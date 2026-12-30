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
                          ScriptRule(), MCPToolRule(), PluginActionRule(), CalendarWriteRule(),
                          DangerRule(), ForegroundRule(shown: shown)])
    }

    enum Verdict: Sendable {
        case reject(String)
        case items([GateAsk])
    }

    /// 按序判;有一条拒了,后面的不再判
    func judge(_ call: ToolCall, in scene: GateScene) -> Verdict {
        var items: [GateAsk] = []
        for rule in rules {
            switch rule.judge(call, in: scene) {
            case .pass: continue
            case .reject(let reason): return .reject(reason)
            case .ask(let asks): items += asks
            }
        }
        return .items(items)
    }

    /// 一张卡上写什么
    struct Card: Sendable, Equatable {
        /// 第一行问话,第二行起命令块
        let reason: String
        /// 「始终允许」管什么;卡上有任何一件高危就没有
        let alwaysScope: String?
        /// 点「允许」还会把前台记到这场对话(卡上含前台)
        let onceAlsoRemembers: Bool
    }

    static func card(_ asks: [GateAsk]) -> Card {
        // 同一条命令的几类共用一句问话与命令块,只写一遍
        let question = unique(asks.map(\.question)).reduce("") { joined, next in
            // 前一句是问号收尾的直接接
            joined.isEmpty || joined.hasSuffix("?") || joined.hasSuffix("?") ? joined + next : "\(joined);\(next)"
        }
        let detail = asks.lazy.compactMap(\.detail).first
        let always = asks.compactMap(\.always)
        return Card(reason: detail.map { "\(question)\n\($0)" } ?? question,
                    alwaysScope: always.count == asks.count ? unique(always.map(\.scope)).joined(separator: "、") : nil,
                    onceAlsoRemembers: asks.contains { $0.refusal != nil })
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
