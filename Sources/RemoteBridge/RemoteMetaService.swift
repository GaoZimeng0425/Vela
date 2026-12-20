import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约里唯一与业务无关的服务:回应用版本(ADR-0036 第 6 节第 2 步只注册这一个)。
/// 响应 metadata 不带任何附加头(herdr 的版本回传头已删,版本走这个调用)。
struct RemoteMetaService: Vela_Remote_V1_MetaService.SimpleServiceProtocol {
    let version: AppVersion

    func getVersion(
        request: Vela_Remote_V1_GetVersionRequest,
        context: GRPCCore.ServerContext
    ) async throws -> Vela_Remote_V1_VersionReply {
        Vela_Remote_V1_VersionReply.with {
            $0.appVersion = version.version
            $0.build = version.build
            $0.contract = AppVersion.contract
            $0.contractRevision = Int32(AppVersion.contractRevision)
        }
    }
}
