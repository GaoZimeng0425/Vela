import GRPCCore
import GRPCProtobuf

/// 契约错误表的前缀(`proto/vela/remote/v1/common.proto` 文件头):status message 以前缀开头、
/// 冒号后是给人看的原因,同时 grpc-status-details-bin 里带一条 google.rpc.Status,
/// details 里一条 ErrorInfo{reason = 前缀, domain = "vela.remote.v1"}。客户端先读 reason、
/// 读不到再认 message 前缀。前缀常量放在这一处;三个服务的全在这一张表里。
enum RemoteErrorReason: String, Sendable {
    /// UNAUTHENTICATED:令牌缺失或不对(鉴权拦截器)
    case unauthorized
    /// PERMISSION_DENIED:来源地址不在准入网段(鉴权拦截器)
    case notAdmitted = "not_admitted"
    /// UNAVAILABLE:对话流收尾——换了一场对话(重新开始、切回、从没接上到接上),客户端重开
    case conversationSwitched = "conversation_switched"
    /// UNAVAILABLE:流因调用被取消收尾(客户端断开、服务端停机或「手机」页关掉监听);不以 OK 收尾
    case streamCancelled = "stream_cancelled"
    /// FAILED_PRECONDITION:翻页的游标认不得(代对不上或行号不在列表里),客户端重开对话流
    case cursorExpired = "cursor_expired"
    /// INVALID_ARGUMENT:参数不合法(空的话、空编号、同编号配不同文字)
    case badRequest = "bad_request"
    /// FAILED_PRECONDITION:主 Agent 正在进行(在跑,或重新开始 / 压缩 / 切回还没做完):先停止再试
    case busy
    /// INTERNAL:当前这场对话没写完盘,什么都没换(重新开始、切回)
    case notSaved = "not_saved"
    /// INTERNAL:手动压缩没成(摘要失败或没写进盘),原因在后
    case compactFailed = "compact_failed"
    /// NOT_FOUND:切回的对话不在(编号不对、已清、就是当前这场)或读不回来
    case conversationNotFound = "conversation_not_found"
    /// NOT_FOUND:没有这个任务号
    case noSuchTask = "no_such_task"
    /// FAILED_PRECONDITION:任务已结束(完成、失败、已停止),停止不了
    case taskFinished = "task_finished"
    /// FAILED_PRECONDITION:这一步取不到全文(没有调用号、会话记录读不出)
    case stepUnavailable = "step_unavailable"
    /// ABORTED:这次放行已结束(别处先答了、超时、运行被停)或请求编号不认识;无副作用
    case approvalResolved = "approval_resolved"
    /// FAILED_PRECONDITION:这次放行说不清范围,没有「始终允许」;请求仍挂着
    case alwaysNotOffered = "always_not_offered"
    /// FAILED_PRECONDITION:这张卡没有 conversation_scope,给不了「本次一直同意」;请求仍挂着
    case conversationNotOffered = "conversation_not_offered"
    /// FAILED_PRECONDITION:话里带的附件有用不了的(不认识、过期、换过配对、发出过);`ErrorInfo.metadata` 里点出是哪几个
    case attachmentUnavailable = "attachment_unavailable"
    /// INVALID_ARGUMENT:单个附件超过上限
    case attachmentTooLarge = "attachment_too_large"
    /// RESOURCE_EXHAUSTED:传好没发的太多(个数或总量)
    case attachmentSpaceFull = "attachment_space_full"
    /// RESOURCE_EXHAUSTED:同时在传的、同时在取的太多,等一会儿再来
    case tooManyRequests = "too_many_requests"
    /// UNAVAILABLE:上传太久没有新的一块,或总共传得太久
    case uploadStalled = "upload_stalled"
    /// ABORTED:同一个上传编号又开了一次,这一次作废
    case uploadSuperseded = "upload_superseded"
    /// NOT_FOUND:缩略图取不到(编号不在此刻的列表里、图不在了、太大不解码)
    case thumbnailUnavailable = "thumbnail_unavailable"
    /// INTERNAL:兜底,其余没料到的错,原因在后
    case `internal`

    /// 前缀对应的 gRPC 状态码,照 common.proto 文件头的全表
    var statusCode: RPCError.Code {
        switch self {
        case .unauthorized: .unauthenticated
        case .notAdmitted: .permissionDenied
        case .conversationSwitched: .unavailable
        case .streamCancelled: .unavailable
        case .cursorExpired: .failedPrecondition
        case .badRequest: .invalidArgument
        case .busy: .failedPrecondition
        case .notSaved: .internalError
        case .compactFailed: .internalError
        case .conversationNotFound: .notFound
        case .noSuchTask: .notFound
        case .taskFinished: .failedPrecondition
        case .stepUnavailable: .failedPrecondition
        case .approvalResolved: .aborted
        case .alwaysNotOffered: .failedPrecondition
        case .conversationNotOffered: .failedPrecondition
        case .attachmentUnavailable: .failedPrecondition
        case .attachmentTooLarge: .invalidArgument
        case .attachmentSpaceFull, .tooManyRequests: .resourceExhausted
        case .uploadStalled: .unavailable
        case .uploadSuperseded: .aborted
        case .thumbnailUnavailable: .notFound
        case .internal: .internalError
        }
    }
}

extension RemoteErrorReason {
    /// ErrorInfo 的 domain:契约自己的包名。与 `AppVersion.contract` 同一个串。
    static let domain = "vela.remote.v1"
}

/// 按契约构造拒人的错:`message = "<前缀>: <给人看的原因>"`,grpc-status-details-bin 里
/// 带一条 google.rpc.Status,details 里一条 ErrorInfo{reason = 前缀, domain = "vela.remote.v1"}。
/// 抛出这个就能被 gRPC 框架照 metadata 送回到手机上。`metadata`:这种错要多带的几项(契约的错误表里写明的)
func remoteRejection(_ reason: RemoteErrorReason, detail: String, metadata: [String: String] = [:]) -> RPCError {
    RPCError(
        GoogleRPCStatus(
            code: reason.statusCode,
            message: "\(reason.rawValue): \(detail)",
            details: .errorInfo(.init(reason: reason.rawValue, domain: RemoteErrorReason.domain, metadata: metadata))
        ))
}
