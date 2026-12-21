import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的命令服务(ADR-0036 第 6 节第 7 步):重新开始、切回旧对话、手动压缩、重读配置、
/// 切权限档、切思考强度与 skill 候选。数据源由组装根适配(``RemoteCommandSource``),
/// 这里只做三件事:参数校验(空编号、UNSPECIFIED)、把结果枚举映射成契约的回复与状态码、
/// 把共用文案填进回复。全是一元调用,没有在途的流,不需要停机口。
@MainActor
public final class RemoteCommandService: Vela_Remote_V1_CommandService.SimpleServiceProtocol {
    /// busy 的给人看的原因(三条命令共用一句)
    static let busyDetail = "正在进行,先停止再试"

    private let source: any RemoteCommandSource

    public init(source: any RemoteCommandSource) {
        self.source = source
    }

    // MARK: - StartOver

    public func startOver(
        request: Vela_Remote_V1_StartOverRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_StartOverReply {
        switch await source.startOver() {
        case .done:
            return Vela_Remote_V1_StartOverReply()
        case .busy:
            throw remoteRejection(.busy, detail: Self.busyDetail)
        case .notSaved:
            throw remoteRejection(.notSaved, detail: "当前这场对话没写完盘,没有重新开始")
        }
    }

    // MARK: - ListResumable

    public func listResumable(
        request: Vela_Remote_V1_ListResumableRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_ListResumableReply {
        let conversations = await source.listResumable()
        return .with { $0.conversations = conversations }
    }

    // MARK: - Resume

    public func resume(
        request: Vela_Remote_V1_ResumeRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_ResumeReply {
        guard !request.id.isEmpty else {
            throw remoteRejection(.badRequest, detail: "编号为空,不知道要切回哪一场")
        }
        switch await source.resume(id: request.id) {
        case .done:
            return Vela_Remote_V1_ResumeReply()
        case .busy:
            throw remoteRejection(.busy, detail: Self.busyDetail)
        case .notFound:
            throw remoteRejection(.conversationNotFound, detail: "没有这场对话,或读不回来")
        case .notSaved:
            throw remoteRejection(.notSaved, detail: "当前这场对话没写完盘,没有切回")
        }
    }

    // MARK: - Compact

    public func compact(
        request: Vela_Remote_V1_CompactRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_CompactReply {
        switch await source.compact() {
        case .done:
            return .with { $0.result = .done; $0.text = RemoteCompactText.done }
        case .nothingToCompact:
            return .with { $0.result = .nothingToCompact; $0.text = RemoteCompactText.nothingToCompact }
        case .cancelled:
            return .with { $0.result = .cancelled; $0.text = RemoteCompactText.cancelled }
        case .busy:
            throw remoteRejection(.busy, detail: Self.busyDetail)
        case .failed(let why):
            throw remoteRejection(.compactFailed, detail: why)
        }
    }

    // MARK: - Reload

    public func reload(
        request: Vela_Remote_V1_ReloadRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_ReloadReply {
        let summary = await source.reload()
        return .with { $0.summary = summary }
    }

    // MARK: - SetPermissionMode

    public func setPermissionMode(
        request: Vela_Remote_V1_SetPermissionModeRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_SetPermissionModeReply {
        // 认不得的值(比这台 Mac 新的契约加的档)同拒:不然会被当成某一档写进去(同 Answer 的做法)
        switch request.mode {
        case .standard, .autoApprove, .readOnly: break
        case .unspecified, .UNRECOGNIZED:
            throw remoteRejection(.badRequest, detail: "权限档没有给(UNSPECIFIED)或这台 Mac 不认得")
        }
        await source.setPermissionMode(request.mode)
        return Vela_Remote_V1_SetPermissionModeReply()
    }

    // MARK: - SetEffort

    public func setEffort(
        request: Vela_Remote_V1_SetEffortRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_SetEffortReply {
        switch request.effort {
        case .low, .high, .max: break
        case .unspecified, .UNRECOGNIZED:
            throw remoteRejection(.badRequest, detail: "思考强度没有给(UNSPECIFIED)或这台 Mac 不认得")
        }
        await source.setEffort(request.effort)
        return Vela_Remote_V1_SetEffortReply()
    }

    // MARK: - ListSkills

    public func listSkills(
        request: Vela_Remote_V1_ListSkillsRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_ListSkillsReply {
        let listing = await source.listSkills()
        return .with {
            $0.skills = listing.candidates
            $0.loading = listing.loading
        }
    }
}
