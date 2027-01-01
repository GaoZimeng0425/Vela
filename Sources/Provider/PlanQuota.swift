import Foundation

/// 智谱 Coding Plan 的额度(ADR-0041 第 7 条):每个窗口用了百分之几、什么时候重置。
/// 有几个窗口看套餐:旧版个人套餐只有 5 小时这一个,新版另有每周的
public struct PlanQuota: Sendable, Equatable {
    public enum Span: String, Sendable {
        case fiveHours, week
    }

    public struct Window: Sendable, Equatable {
        public let span: Span
        /// 已用的百分比,0 – 100
        public let usedPercent: Int
        /// nil = 接口没说(5 小时那个从第一次用起算,还没用就没有)
        public let resetsAt: Date?

        public var isUsedUp: Bool { usedPercent >= 100 }

        public init(span: Span, usedPercent: Int, resetsAt: Date?) {
            self.span = span
            self.usedPercent = usedPercent
            self.resetsAt = resetsAt
        }
    }

    /// 联网工具(搜索、读网页……)这个月用了几次。和模型的额度是两回事,用完了不拦对话
    public struct Tools: Sendable, Equatable {
        public let used: Int
        public let limit: Int
        public let resetsAt: Date?

        public init(used: Int, limit: Int, resetsAt: Date?) {
            self.used = used
            self.limit = limit
            self.resetsAt = resetsAt
        }
    }

    public let windows: [Window]
    public let tools: Tools?
    /// 哪一档套餐,接口的原文(`pro`)
    public let level: String?

    public init(windows: [Window], tools: Tools? = nil, level: String? = nil) {
        self.windows = windows
        self.tools = tools
        self.level = level
    }
}

extension ModelEndpoint {
    /// 查额度的地址;不是 Coding Plan 的接口没有
    var planQuotaURL: URL? {
        guard isGLM, requestURL.path().hasPrefix("/api/coding/") else { return nil }
        return URL(string: origin + "/api/monitor/usage/quota/limit")
    }

    public var isCodingPlan: Bool { planQuotaURL != nil }
}

/// 查额度的接口。智谱的接口文档里没有它,是它自己的用量插件(zai-org/zai-coding-plugins)在用的那一个,哪天变了就当查不到
extension PlanQuota {
    /// 查不到(连不上、key 不对、没有套餐、回的认不出)一律是 nil
    public static func fetch(endpoint: ModelEndpoint, apiKey: String,
                             using fetching: @escaping ModelList.Fetching = {
                                 try await ModelList.urlSessionFetch($0, limit: 100_000)
                             }) async -> PlanQuota? {
        guard let url = endpoint.planQuotaURL else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: ModelList.timeout)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let sent = request
        guard let (data, status) = try? await ModelList.withDeadline({ try await fetching(sent) }), status == 200 else { return nil }
        return parse(data)
    }

    /// 出错时接口也回 200,靠 `success` 分。窗口只认 `unit`:`type` 改过名(旧套餐 TOKENS_LIMIT、积分套餐 CREDIT_LIMIT),
    /// unit 5 是联网工具的月额度:`usage` 是总数,`currentValue` 才是已用
    static func parse(_ data: Data) -> PlanQuota? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["success"] as? Bool == true,
              let data = object["data"] as? [String: Any], let limits = data["limits"] as? [[String: Any]] else { return nil }
        func limit(_ unit: Int) -> [String: Any]? { limits.first { ($0["unit"] as? NSNumber)?.intValue == unit } }
        let windows = [(3, Span.fiveHours), (6, .week)].compactMap { unit, span -> Window? in
            guard let limit = limit(unit), let percent = (limit["percentage"] as? NSNumber)?.doubleValue, percent.isFinite else { return nil }
            return Window(span: span, usedPercent: Int(min(max(percent, 0), 100)), resetsAt: resetTime(limit))
        }
        return windows.isEmpty ? nil : PlanQuota(windows: windows, tools: limit(5).flatMap(tools), level: data["level"] as? String)
    }

    private static func tools(_ limit: [String: Any]) -> Tools? {
        guard let total = (limit["usage"] as? NSNumber)?.intValue, total > 0,
              let used = (limit["currentValue"] as? NSNumber)?.intValue, used >= 0 else { return nil }
        return Tools(used: used, limit: total, resetsAt: resetTime(limit))
    }

    private static func resetTime(_ limit: [String: Any]) -> Date? {
        let reset = (limit["nextResetTime"] as? NSNumber)?.doubleValue ?? 0
        return reset > 0 ? Date(timeIntervalSince1970: reset / 1_000) : nil
    }
}
