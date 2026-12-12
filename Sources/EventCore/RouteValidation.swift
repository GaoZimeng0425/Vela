import Foundation

/// EventCore 对外报的一个问题:错误(这份表不能用 / 事件没能落盘)或警告(照常运行,但要让人知道)。
/// 加载器的校验结果、EventHub 的问题回调都用它;组装根负责记日志、提示用户。
public struct EventCoreProblem: Sendable, Equatable, CustomStringConvertible {
    public enum Severity: String, Sendable, Equatable {
        case error
        case warning
    }

    /// 问题出在哪一块:组装根据此决定弹给用户还是只记日志
    public enum Area: String, Sendable, Equatable {
        /// 路由表加载与校验(含 app 交来的规则)
        case routeTable
        /// 日志库打不开、读写失败
        case storage
        /// 入口或产出句柄交来的事件被拒收(信任边界、声明外类型)
        case intake
        /// 节点处理出错、投递的事件读不出
        case node
    }

    public let severity: Severity
    public let area: Area
    public let message: String

    public init(_ severity: Severity, _ message: String, area: Area = .routeTable) {
        self.severity = severity
        self.area = area
        self.message = message
    }

    public static func error(_ message: String, area: Area = .routeTable) -> EventCoreProblem { .init(.error, message, area: area) }
    public static func warning(_ message: String, area: Area = .routeTable) -> EventCoreProblem { .init(.warning, message, area: area) }

    public var description: String { "[\(severity.rawValue)] \(message)" }
}

/// app 交给加载器的额外校验规则(ADR-0023 第 8 条末、ADR-0024 4.5 第 7 条):
/// EventCore 不认识任务,任务协议要求的路由、入口去处、节点认得与否由 app 用这类规则检查。
public typealias RouteRule = @Sendable (RouteTable) -> [EventCoreProblem]

/// 路由表的通用校验(ADR-0023 第 8 条)。有错误的表不该被采用;警告照常加载。
public enum RouteValidator {
    /// 只有这两个入口节点可以产出与 input.* 有交集的类型(用户的话按来源认,第 7 条)
    public static let userInputNodes: Set<String> = ["voice", "keyboard"]
    static let userInputPattern = "input.*"

    /// 信任边界(第 7 条):input.* 只能来自 voice、keyboard;hub 落库前按它硬拦
    static func isTrustedInput(type: String, source: String) -> Bool {
        !TypePattern.matches(userInputPattern, type: type) || userInputNodes.contains(source)
    }

    public static func validate(_ table: RouteTable, rules: [RouteRule] = []) -> [EventCoreProblem] {
        var problems = patternProblems(table)
        problems += routeProblems(table)
        problems += inputProblems(table)
        problems += cycleWarnings(table)
        for rule in rules { problems += rule(table) }
        return problems
    }

    /// 写法不合法的类型模式(如 "*"、"task.*.x"、"a..b")
    static func patternProblems(_ table: RouteTable) -> [EventCoreProblem] {
        var problems: [EventCoreProblem] = []
        for (id, node) in table.nodes.sorted(by: { $0.key < $1.key }) {
            for pattern in node.consumes + node.produces where !TypePattern.isValid(pattern) {
                problems.append(.error("节点 \(id) 的声明里有写法不对的类型「\(pattern)」:只能写精确类型或「前缀.*」"))
            }
        }
        for route in table.routes where !TypePattern.isValid(route.from) {
            problems.append(.error("路由 \(route.from) → \(route.to) 的 from 写法不对:只能写精确类型或「前缀.*」"))
        }
        return problems
    }

    /// 每条路由:to 节点已声明且吃得下 from;from 有节点产出——写了 source 时,该 source 须是已声明的节点且它产出 from
    static func routeProblems(_ table: RouteTable) -> [EventCoreProblem] {
        var problems: [EventCoreProblem] = []
        for route in table.routes {
            let label = "路由 \(route.from) → \(route.to)"
            if let source = route.source {
                if let producer = table.nodes[source] {
                    if !producer.produces.contains(where: { TypePattern.overlaps($0, route.from) }) {
                        problems.append(.error("\(label):source 节点 \(source) 的 produces 不产出「\(route.from)」"))
                    }
                } else {
                    problems.append(.error("\(label):source 节点 \(source) 没有在 nodes 里声明"))
                }
            }
            if let target = table.nodes[route.to] {
                if !target.consumes.contains(where: { TypePattern.covers($0, route.from) }) {
                    problems.append(.error("\(label):节点 \(route.to) 的 consumes 没有声明吃「\(route.from)」"))
                }
            } else {
                problems.append(.error("\(label):节点 \(route.to) 没有在 nodes 里声明"))
            }
            let produced = table.nodes.values.contains { node in
                node.produces.contains { TypePattern.overlaps($0, route.from) }
            }
            if route.source == nil, !produced {
                problems.append(.error("\(label):没有任何节点的 produces 产出「\(route.from)」"))
            }
        }
        return problems
    }

    /// 只有 voice、keyboard 可以产出 input.*
    static func inputProblems(_ table: RouteTable) -> [EventCoreProblem] {
        var problems: [EventCoreProblem] = []
        for (id, node) in table.nodes.sorted(by: { $0.key < $1.key }) where !userInputNodes.contains(id) {
            for pattern in node.produces where TypePattern.overlaps(pattern, userInputPattern) {
                problems.append(.error("节点 \(id) 声明产出「\(pattern)」:只有 voice、keyboard 两个入口可以产出 input.* 事件"))
            }
        }
        return problems
    }

    /// 成环只提示、照常加载(第 8 条):每个环给出经过的节点与事件类型。
    /// 边 A → B:有一条到 B 的路由,其 from 与 A 的 produces 有交集(且 source 过滤允许 A)。
    static func cycleWarnings(_ table: RouteTable) -> [EventCoreProblem] {
        let edges = flowEdges(table)
        let ids = table.nodes.keys.sorted()
        var adjacency: [String: [String]] = [:]
        for edge in edges { adjacency[edge.from, default: []].append(edge.to) }
        return StronglyConnected.components(ids, adjacency).compactMap { component in
            let members = Set(component)
            let inner = edges.filter { members.contains($0.from) && members.contains($0.to) }
            guard component.count > 1 || !inner.isEmpty else { return nil }
            let types = Array(Set(inner.map(\.type))).sorted()
            let path = inner.map { "\($0.from) → \($0.to)" }.uniqued().sorted()
            return .warning("路由成环:节点 \(component.sorted().joined(separator: "、")) 互相触发(\(path.joined(separator: ","))),"
                + "经过的事件类型:\(types.joined(separator: "、"))。照常加载,请确认这是有意的")
        }
    }

    struct FlowEdge: Equatable {
        let from: String
        let to: String
        let type: String
    }

    static func flowEdges(_ table: RouteTable) -> [FlowEdge] {
        var edges: [FlowEdge] = []
        for (id, node) in table.nodes.sorted(by: { $0.key < $1.key }) {
            for route in table.routes where table.nodes[route.to] != nil {
                if let source = route.source, source != id { continue }
                if node.produces.contains(where: { TypePattern.overlaps($0, route.from) }) {
                    edges.append(FlowEdge(from: id, to: route.to, type: route.from))
                }
            }
        }
        return edges
    }
}

/// Tarjan 强连通分量(成环检测用);节点按传入顺序遍历,结果稳定。
enum StronglyConnected {
    static func components(_ nodes: [String], _ adjacency: [String: [String]]) -> [[String]] {
        var index = 0
        var indices: [String: Int] = [:]
        var lowLinks: [String: Int] = [:]
        var stack: [String] = []
        var onStack = Set<String>()
        var result: [[String]] = []

        func visit(_ node: String) {
            indices[node] = index
            lowLinks[node] = index
            index += 1
            stack.append(node)
            onStack.insert(node)
            for next in adjacency[node] ?? [] {
                if indices[next] == nil {
                    visit(next)
                    lowLinks[node] = min(lowLinks[node]!, lowLinks[next]!)
                } else if onStack.contains(next) {
                    lowLinks[node] = min(lowLinks[node]!, indices[next]!)
                }
            }
            guard lowLinks[node] == indices[node] else { return }
            var component: [String] = []
            while let top = stack.popLast() {
                onStack.remove(top)
                component.append(top)
                if top == node { break }
            }
            result.append(component)
        }

        for node in nodes where indices[node] == nil { visit(node) }
        return result
    }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
