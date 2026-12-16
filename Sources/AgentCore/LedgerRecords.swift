import Foundation

// 账上不进任何投影的几类记录(ADR-0024 4.8 第 6、9 条):压缩的四条里除检查点以外的三条、请求配置,
// 以及模型回复上顺带记下的请求戳。

/// 压缩开始(锁)。崩溃后读到有开始没结束:那是上次没做完的锁,不再挡路。
public struct CompactionStart: Sendable, Equatable, Codable {
    /// 为什么压:步边界例行 / 接口报上下文超长
    public let reason: CompactionReason

    public init(reason: CompactionReason) {
        self.reason = reason
    }
}

/// 留底:被盖住哪些序号与摘要的来历——由 `SummaryProvenance`(tokensBefore、model、draft)加上被盖清单 `covered` 组成,
/// 落盘是这四个字段平铺。检查点经 `ModelViewMark.replace` 的 `summarySeq` 显式引用它。
public struct CompactionSummary: Sendable, Equatable, Codable {
    /// 被盖序号(完整清单,按模型视图顺序)
    public let covered: [Int]
    /// 盖住前那段的估算 token
    public let tokensBefore: Int?
    /// 做摘要用的模型
    public let model: String?
    /// 摘要原稿(模型原样输出)
    public let draft: String?

    public init(covered: [Int], tokensBefore: Int? = nil, model: String? = nil, draft: String? = nil) {
        self.covered = covered
        self.tokensBefore = tokensBefore
        self.model = model
        self.draft = draft
    }
}

/// 摘要的来历(追加检查点时交给 `Conversation.appendReplacement`,与被盖清单一起记进留底)。
public struct SummaryProvenance: Sendable, Equatable {
    /// 盖住前那段的估算 token
    public let tokensBefore: Int?
    /// 做摘要用的模型
    public let model: String?
    /// 摘要原稿(模型原样输出)
    public let draft: String?

    public init(tokensBefore: Int? = nil, model: String? = nil, draft: String? = nil) {
        self.tokensBefore = tokensBefore
        self.model = model
        self.draft = draft
    }
}

/// 压缩结束。摘要失败时只记开始与结束两条,结束带失败原因——即账上的警告。
public struct CompactionEnd: Sendable, Equatable, Codable {
    /// 失败原因;成功为 nil
    public let failure: String?
    /// 成功时:这次压缩之后模型视图要用到的最小序号(`Conversation.viewFloorSeq`)。之后视图只会再盖掉条目,
    /// 这个下界只升不降——重启拼账从含它的那段读起就够,更早的段按需再读
    public let viewFloorSeq: Int?

    public init(failure: String? = nil, viewFloorSeq: Int? = nil) {
        self.failure = failure
        self.viewFloorSeq = viewFloorSeq
    }
}

/// 请求配置:系统提示词、工具清单、模型,以及这次用的记忆目录与控制项。模型回复的请求戳按序号引用它。
public struct RequestConfig: Sendable, Equatable, Codable {
    public let system: String
    public let tools: [ToolSpec]
    public let model: String?
    /// 记忆目录原文(ADR-0024 4.9 第 10 条):每次请求现画、放在请求尾部,不进历史。目录变了就随「配置变了」重记一条,
    /// 回复的请求戳经 `requestSeq` 指向它——每一版目录在账上留一份原文,按账复原时拼回尾部。nil = 这次没带(没有记忆,
    /// 或不是主 Agent);落盘时不写这个字段,与早先的记录同一个样子
    public let memoryCatalog: String?
    /// 请求尾部不常变的那一段里、记忆目录之后的部分(ADR-0028 第 4 节):挂在步边界上的挂钩加的、选了「记进请求配置」的那种话,
    /// 各段换行接起来。没有为 nil,落盘时不写这个字段
    public let steadyTail: String?
    /// 「请求发出前」的挂钩给的控制项(ADR-0028);一项都没动为 nil,落盘时不写。变了就随配置重记一条
    public let controls: RequestControls?

    public init(system: String, tools: [ToolSpec], model: String?, memoryCatalog: String? = nil, steadyTail: String? = nil,
                controls: RequestControls? = nil) {
        self.system = system
        self.tools = tools
        self.model = model
        self.memoryCatalog = memoryCatalog
        self.steadyTail = steadyTail
        self.controls = controls?.isEmpty == true ? nil : controls
    }

    /// 请求尾部(`ModelRequest.runtimeContext`):每步都会变的那一段在前(状态块,另加挂钩加的同类的话),
    /// 然后记忆目录、再是挂钩加的不常变的话,中间都是换一行;都没有为 nil。
    /// 发请求与按账复原都经这一处拼,两边逐字相同
    func requestTail(runtimeContext: String?) -> String? {
        Self.requestTail(runtimeContext: runtimeContext, memoryCatalog: memoryCatalog, steadyTail: steadyTail)
    }

    static func requestTail(runtimeContext: String?, memoryCatalog: String?, steadyTail: String? = nil) -> String? {
        let parts = [runtimeContext, memoryCatalog, steadyTail].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

/// 请求戳:挂在模型回复上,记下这次请求怎么从账上复原。
public struct RequestStamp: Sendable, Equatable, Codable {
    /// 回应的是哪一条请求配置(序号)
    public let requestSeq: Int
    /// 这次请求实际发出的条目序号(按发出顺序;有清单才核对得了折出来的对不对)
    public let sentSeqs: [Int]
    /// 当时尾部每步都会变的那一段原文(不进历史,只记在这里):状态块在前,挂在步边界上的挂钩加的同类的话(ADR-0028)在后,
    /// 中间换行;没有挂钩加话时就只有状态块,与早先的记录逐字相同。
    /// 记忆目录不在这里,在引用的请求配置里
    public let runtimeContext: String?

    public init(requestSeq: Int, sentSeqs: [Int], runtimeContext: String?) {
        self.requestSeq = requestSeq
        self.sentSeqs = sentSeqs
        self.runtimeContext = runtimeContext
    }

    private enum CodingKeys: String, CodingKey {
        case requestSeq, sentSeqs, runtimeContext
    }

    /// 发出的序号清单落盘压成区间串(「1-40,43,45-60」):长期会话每条回复都带整份清单,逐个写会随账长线性变大。
    /// 读的时候两种都认(早先写的是整数数组)。
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        requestSeq = try container.decode(Int.self, forKey: .requestSeq)
        runtimeContext = try container.decodeIfPresent(String.self, forKey: .runtimeContext)
        if let ranges = try? container.decode(String.self, forKey: .sentSeqs) {
            guard let seqs = Self.expand(ranges) else {
                throw DecodingError.dataCorruptedError(forKey: .sentSeqs, in: container, debugDescription: "区间串坏了:\(ranges)")
            }
            sentSeqs = seqs
        } else {
            sentSeqs = try container.decode([Int].self, forKey: .sentSeqs)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(requestSeq, forKey: .requestSeq)
        try container.encode(Self.compress(sentSeqs), forKey: .sentSeqs)
        try container.encodeIfPresent(runtimeContext, forKey: .runtimeContext)
    }

    /// 按顺序把连续递增 1 的一串并成「首-尾」;顺序原样保留(不排序、不去重)。
    static func compress(_ seqs: [Int]) -> String {
        var parts: [String] = []
        var index = seqs.startIndex
        while index < seqs.endIndex {
            var end = index
            while end + 1 < seqs.endIndex, seqs[end + 1] == seqs[end] + 1 { end += 1 }
            parts.append(end == index ? "\(seqs[index])" : "\(seqs[index])-\(seqs[end])")
            index = end + 1
        }
        return parts.joined(separator: ",")
    }

    /// 展开后的清单最多多少条。账序号连续、清单里的序号各不相同,合法的清单不会比账长;解码时不知道账多长,
    /// 用这个远大于实际账长的数兜住坏数据(如「1-9999999999」)撑爆内存。
    static let maxExpandedCount = 1 << 20

    /// `compress` 的逆;格式不对、或展开后超过 `maxExpandedCount` 条,返回 nil。
    static func expand(_ text: String) -> [Int]? {
        guard !text.isEmpty else { return [] }
        var seqs: [Int] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let bounds = part.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
            switch bounds.count {
            case 1:
                guard let seq = bounds[0], seqs.count < maxExpandedCount else { return nil }
                seqs.append(seq)
            case 2:
                guard let low = bounds[0], let high = bounds[1], low <= high,
                      high - low < maxExpandedCount - seqs.count else { return nil }
                seqs.append(contentsOf: low...high)
            default:
                return nil
            }
        }
        return seqs
    }
}
