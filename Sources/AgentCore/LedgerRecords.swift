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

/// 留底:被盖住哪些序号与摘要的来历。检查点经 `ModelViewMark.replace` 的 `summarySeq` 显式引用它。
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

/// 压缩结束(解锁)。摘要失败时只记开始与结束两条,结束带失败原因——即账上的警告。
public struct CompactionEnd: Sendable, Equatable, Codable {
    /// 失败原因;成功为 nil
    public let failure: String?

    public init(failure: String? = nil) {
        self.failure = failure
    }
}

/// 请求配置:系统提示词、工具清单、模型。模型回复的请求戳按序号引用它。
public struct RequestConfig: Sendable, Equatable, Codable {
    public let system: String
    public let tools: [ToolSpec]
    public let model: String?

    public init(system: String, tools: [ToolSpec], model: String?) {
        self.system = system
        self.tools = tools
        self.model = model
    }
}

/// 请求戳:挂在模型回复上,记下这次请求怎么从账上复原。
public struct RequestStamp: Sendable, Equatable, Codable {
    /// 回应的是哪一条请求配置(序号)
    public let requestSeq: Int
    /// 这次请求实际发出的条目序号(按发出顺序;有清单才核对得了折出来的对不对)
    public let sentSeqs: [Int]
    /// 当时尾部现画的状态块原文(不进历史,只记在这里)
    public let runtimeContext: String?

    public init(requestSeq: Int, sentSeqs: [Int], runtimeContext: String?) {
        self.requestSeq = requestSeq
        self.sentSeqs = sentSeqs
        self.runtimeContext = runtimeContext
    }
}
