import Foundation

// 工具用到才加载(ADR-0026 第 23 节)。工具清单在请求的最前面,变一个字整段前缀缓存就断;
// 所以开头只放常驻的,其余只在系统提示词的「工具目录」里列名字,模型要用时先调 `find_tools`,定义跟着那条结果进历史。
// 做法照 ZCode 的 ToolSearch:加载过哪些只从历史里认,不另存状态。

public enum ToolLoading {
    public static let toolName = "find_tools"

    /// 一次加载几个:要的是一件事用得上的,不是全搬进来
    static let limit = 8
    static let separators = CharacterSet(charactersIn: ",;、\u{FF0C}\u{FF1B}").union(.whitespacesAndNewlines)
    private static let loadedPrefix = "已加载,下一步可以直接调用:"

    public static let spec = ToolSpec(name: toolName, description: """
    加载还没加载的工具。系统提示词的「工具目录」里列着的工具只有名字和一句说明,要用先在这里加载,下一步就能像别的工具一样直接调用。\
    一次把这件事用得上的都写上;同一场对话里加载过的不用再加载。
    """, parameters: [
        ToolParam(type: "string", name: "names", description: "工具名,逗号隔开(照目录里的写);不确定名字就写关键词"),
    ], needsFreshObservation: false, runsConcurrently: true)

    /// 历史里加载过的工具名,按先后、不重复
    public static func loaded(in items: [ConversationItem]) -> [String] {
        var seen: Set<String> = []
        return items.flatMap { item -> [String] in
            guard case .toolResult(_, toolName, let result) = item else { return [] }
            return names(in: result)
        }.filter { seen.insert($0).inserted }
    }

    /// 一条 `find_tools` 结果加载了哪几个
    public static func names(in result: ToolResult) -> [String] {
        guard result.ok, let line = result.detail.split(separator: "\n").first(where: { $0.hasPrefix(loadedPrefix) }) else { return [] }
        return line.dropFirst(loadedPrefix.count).split(separator: "、").map(String.init)
    }

    /// 这次请求带哪些工具:常驻的照原来的次序,加载过的按加载先后接在后面——前面一个字都不动
    public static func sent(_ specs: [ToolSpec], in items: [ConversationItem]) -> [ToolSpec] {
        specs.filter { !$0.deferred } + loaded(in: items).compactMap { name in specs.first { $0.deferred && $0.name == name } }
    }

    /// 系统提示词的「工具目录」一段;没有要按需加载的为空
    public static func catalog(of specs: [ToolSpec]) -> String {
        let deferred = specs.filter(\.deferred)
        guard !deferred.isEmpty else { return "" }
        let lines = deferred.map { "- \($0.name):\(summary(of: $0))" }
        return (["", "", "<tool_catalog>", "下面这些工具也能用,但还没加载,先调 \(toolName) 加载再调用。用户要的事对得上哪个,就直接加载去做,不要说做不到:"]
            + lines + ["</tool_catalog>"]).joined(separator: "\n")
    }

    /// 说明的第一句,压成一行
    private static func summary(of spec: ToolSpec) -> String {
        let flat = spec.description.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let first = flat.prefix { !"。;\u{FF1B}".contains($0) }
        return first.count > 60 ? first.prefix(59) + "…" : String(first)
    }

    /// 按名字找,对不上的当关键词在名字与说明里找
    static func search(_ query: String, in specs: [ToolSpec]) -> (found: [ToolSpec], left: [ToolSpec], missing: [String]) {
        var found: [ToolSpec] = []
        var missing: [String] = []
        for term in query.components(separatedBy: separators) where !term.isEmpty {
            let exact = specs.filter { $0.name == term }
            let hits = exact.isEmpty
                ? specs.filter { $0.name.localizedCaseInsensitiveContains(term) || $0.description.localizedCaseInsensitiveContains(term) }
                : exact
            if hits.isEmpty { missing.append(term) }
            found += hits.filter { hit in !found.contains { $0.name == hit.name } }
        }
        return (Array(found.prefix(limit)), Array(found.dropFirst(limit)), missing)
    }

    static func result(for query: String, in specs: [ToolSpec]) -> ToolResult {
        let (found, left, missing) = search(query, in: specs)
        let fresh = found.filter(\.deferred).map(\.name)
        let resident = found.filter { !$0.deferred }.map(\.name)
        let lines = [
            fresh.isEmpty ? nil : loadedPrefix + fresh.joined(separator: "、"),
            resident.isEmpty ? nil : "本来就在,直接调用:" + resident.joined(separator: "、"),
            left.isEmpty ? nil : "一次最多加载 \(limit) 个,这些还没加载:" + left.map(\.name).joined(separator: "、"),
            missing.isEmpty ? nil : "没有找到:" + missing.joined(separator: "、"),
        ].compactMap(\.self)
        guard !found.isEmpty else { return .failure(lines.first ?? "要填 names:工具名,逗号隔开") }
        return .success(lines.joined(separator: "\n"))
    }
}

/// 把一份工具目录分成常驻的与用到才加载的。`isOn` 为假时原样透传(接口不支持中途加载,目录就一次给全)
public struct OnDemandTools: ToolExecuting {
    private let inner: any ToolExecuting
    private let resident: Set<String>
    private let isOn: @Sendable () -> Bool

    public init(inner: any ToolExecuting, resident: Set<String>, isOn: @escaping @Sendable () -> Bool) {
        self.inner = inner
        self.resident = resident
        self.isOn = isOn
    }

    public var specs: [ToolSpec] {
        let all = inner.specs
        guard isOn(), all.contains(where: { !resident.contains($0.name) }) else { return all }
        return [ToolLoading.spec] + all.map { resident.contains($0.name) ? $0 : $0.loadedOnDemand }
    }

    public func prepare() async { await inner.prepare() }

    public func refusalBeforeGate(_ call: ToolCall) async -> ToolResult? { await inner.refusalBeforeGate(call) }

    /// 没加载就直接调用的照样执行:加载只管模型看不看得到定义,不是放行
    public func execute(_ call: ToolCall) async throws -> ToolResult {
        guard call.name == ToolLoading.toolName else { return try await inner.execute(call) }
        return ToolLoading.result(for: call.string("names") ?? "", in: specs.filter { $0.name != ToolLoading.toolName })
    }
}
