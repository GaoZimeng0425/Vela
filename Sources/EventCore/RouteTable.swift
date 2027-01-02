import Foundation

/// 路由表(ADR-0023 第 2 条):节点声明 + from → to 的路由。流转的全部编排在这里,事件里不写流向。
/// JSON 形状:{"nodes": {id: {"consumes": [...], "produces": [...]}}, "routes": [{"from", "to", "source"?}]}
public struct RouteTable: Sendable, Equatable, Codable {
    public var nodes: [String: NodeDeclaration]
    public var routes: [Route]

    /// 空表:没有节点、没有路由,所有事件只记录不投递
    public static let empty = RouteTable(nodes: [:], routes: [])

    public init(nodes: [String: NodeDeclaration], routes: [Route]) {
        self.nodes = nodes
        self.routes = routes
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        nodes = try container.decodeIfPresent([String: NodeDeclaration].self, forKey: .nodes) ?? [:]
        routes = try container.decodeIfPresent([Route].self, forKey: .routes) ?? []
    }

    /// 兜底节点(主 Agent):通配路由交给它的事,有精确路由点名交给别的节点时不再给它(ADR-0064 决定 6)
    public static let catchAllNode = "main"

    /// 一条事件该投给哪些节点(第 3 条):命中几条路由投几个节点;同一节点只投一次;
    /// 精确与通配同时命中都算,只有一处收窄:命中了一条去别处的精确路由,指向兜底节点的通配路由不算。
    /// 顺序按路由在表里首次命中的先后,结果稳定。
    public func targets(forType type: String, source: String) -> [String] {
        let hits = routes.filter { $0.matches(type: type, source: source) }
        let claimed = hits.contains { TypePattern.wildcardPrefix($0.from) == nil && $0.to != Self.catchAllNode }
        var seen = Set<String>()
        return hits
            .filter { !(claimed && $0.to == Self.catchAllNode && TypePattern.wildcardPrefix($0.from) != nil) }
            .compactMap { seen.insert($0.to).inserted ? $0.to : nil }
    }

    /// 节点声明的产出是否包含这类事件(声明里可以写通配);未声明的节点返回 nil
    public func declares(node: String, produces type: String) -> Bool? {
        guard let declaration = nodes[node] else { return nil }
        return declaration.produces.contains { TypePattern.matches($0, type: type) }
    }
}

/// 节点声明:吃哪些事件类型、吐哪些事件类型(都可写「前缀.*」通配)
public struct NodeDeclaration: Sendable, Equatable, Codable {
    public var consumes: [String]
    public var produces: [String]

    public init(consumes: [String] = [], produces: [String] = []) {
        self.consumes = consumes
        self.produces = produces
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        consumes = try container.decodeIfPresent([String].self, forKey: .consumes) ?? []
        produces = try container.decodeIfPresent([String].self, forKey: .produces) ?? []
    }
}

/// 一条路由:哪类事件(可通配)到哪个节点;source 可选,写了就只认这个来源(精确匹配)
public struct Route: Sendable, Equatable, Codable {
    public var from: String
    public var to: String
    public var source: String?

    public init(from: String, to: String, source: String? = nil) {
        self.from = from
        self.to = to
        self.source = source
    }

    public func matches(type: String, source eventSource: String) -> Bool {
        if let source, source != eventSource { return false }
        return TypePattern.matches(from, type: type)
    }
}

/// 事件类型模式(ADR-0023 第 7 条):精确,或「前缀.*」——命中以「前缀.」开头的全部类型,
/// 后面几段都算(task.* 命中 task.desktop.notice),不命中「前缀」本身(task.* 不命中 task)。
enum TypePattern {
    /// 通配的前缀(含结尾的点);精确模式返回 nil
    static func wildcardPrefix(_ pattern: String) -> String? {
        pattern.hasSuffix(".*") ? String(pattern.dropLast()) : nil
    }

    /// 写法合法:非空;「*」只能作为最后一段整段出现;不含空段
    static func isValid(_ pattern: String) -> Bool {
        let segments = pattern.split(separator: ".", omittingEmptySubsequences: false)
        guard !pattern.isEmpty, !segments.contains(where: \.isEmpty) else { return false }
        for (index, segment) in segments.enumerated() where segment.contains("*") {
            guard segment == "*", index == segments.count - 1, segments.count > 1 else { return false }
        }
        return true
    }

    static func matches(_ pattern: String, type: String) -> Bool {
        if let prefix = wildcardPrefix(pattern) { return type.hasPrefix(prefix) && type.count > prefix.count }
        return pattern == type
    }

    /// 两个模式能否命中同一个类型(有交集)
    static func overlaps(_ a: String, _ b: String) -> Bool {
        switch (wildcardPrefix(a), wildcardPrefix(b)) {
        case (nil, nil): return a == b
        case (let p?, nil): return matches(a, type: b) && b.hasPrefix(p)
        case (nil, _?): return matches(b, type: a)
        case (let p?, let q?): return p.hasPrefix(q) || q.hasPrefix(p)
        }
    }

    /// outer 能否吃下 inner 命中的全部类型(覆盖)
    static func covers(_ outer: String, _ inner: String) -> Bool {
        switch (wildcardPrefix(outer), wildcardPrefix(inner)) {
        case (nil, nil): return outer == inner
        case (nil, _?): return false
        case (_?, nil): return matches(outer, type: inner)
        case (let p?, let q?): return q.hasPrefix(p)
        }
    }
}
