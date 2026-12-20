import GRPCCore
import GRPCProtobuf

/// 契约错误表的前缀(`proto/vela/remote/v1/common.proto` 文件头):status message 以前缀开头、
/// 冒号后是给人看的原因,同时 grpc-status-details-bin 里带一条 google.rpc.Status,
/// details 里一条 ErrorInfo{reason = 前缀, domain = "vela.remote.v1"}。客户端先读 reason、
/// 读不到再认 message 前缀。前缀常量放在这一处;以后各步还会加 busy、not_saved 等,加在这里。
enum RemoteErrorReason: String, Sendable {
    /// UNAUTHENTICATED:令牌缺失或不对(鉴权拦截器)
    case unauthorized
    /// PERMISSION_DENIED:来源地址不在准入网段(鉴权拦截器)
    case notAdmitted = "not_admitted"
    // 以后各步:busy(FAILED_PRECONDITION)、not_saved(INTERNAL)…

    /// 前缀对应的 gRPC 状态码,照 common.proto 文件头的全表
    var statusCode: RPCError.Code {
        switch self {
        case .unauthorized: .unauthenticated
        case .notAdmitted: .permissionDenied
        }
    }
}

extension RemoteErrorReason {
    /// ErrorInfo 的 domain:契约自己的包名。与 `AppVersion.contract` 同一个串。
    static let domain = "vela.remote.v1"
}

/// 按契约构造拒人的错:`message = "<前缀>: <给人看的原因>"`,grpc-status-details-bin 里
/// 带一条 google.rpc.Status,details 里一条 ErrorInfo{reason = 前缀, domain = "vela.remote.v1"}。
/// 抛出这个就能被 gRPC 框架照 metadata 送回到手机上。
func remoteRejection(_ reason: RemoteErrorReason, detail: String) -> RPCError {
    RPCError(
        GoogleRPCStatus(
            code: reason.statusCode,
            message: "\(reason.rawValue): \(detail)",
            details: .errorInfo(.init(reason: reason.rawValue, domain: RemoteErrorReason.domain))
        ))
}
