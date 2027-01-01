import RemoteBridgeProto

/// 手机交回来的:选了哪几个、自己写了什么,或者跳过
public enum RemoteQuestionReply: Sendable, Equatable {
    case selection([Int], custom: String)
    case skip
}

/// 按请求编号答一次的结果(语义照契约 `Answer` 的几种收场)
public enum RemoteQuestionAnswerOutcome: Sendable, Equatable {
    case answered
    /// 已结束(别处先答了、超时、运行被停)或编号不认识:不生效
    case notPending
    /// 什么都没选也没写、下标越界、单选给了不止一个;卡仍挂着
    case invalid
}

/// 提问服务的数据源(ADR-0070:RemoteBridge 不依赖任何 Vela 模块,具体实现由组装根适配)。
/// 同一时刻最多一张在等,所以首条只问 `pending`,之后的经 `onEvent` 逐条推;
/// 「取首条」与「登记这条流」在主线程的同一拍里做完,中间不会漏也不会重
@MainActor
public protocol RemoteQuestionSource: AnyObject {
    /// 此刻在等的那张
    var pending: Vela_Remote_V1_Question? { get }

    /// 挂出(pending)或结束(resolved)时叫一次。没有流打开时服务不订阅,不叫
    var onEvent: (@MainActor (Vela_Remote_V1_QuestionEvent.OneOf_Kind) -> Void)? { get set }

    /// 按请求编号答一次(先到者生效;这是手机那一侧的口)
    func answer(requestID: String, reply: RemoteQuestionReply) -> RemoteQuestionAnswerOutcome
}
