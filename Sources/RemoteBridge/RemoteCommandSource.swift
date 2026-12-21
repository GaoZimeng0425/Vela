import RemoteBridgeProto

/// 命令服务的数据源(ADR-0036 第 3.1 节:RemoteBridge 不依赖任何 Vela 模块,具体实现由组装根适配)。
/// 每条命令一个函数,对应契约 `CommandService` 的一条 RPC;结果用这里的小枚举,由
/// ``RemoteCommandService`` 映射成契约的回复与状态码。能切回的旧对话与 skill 候选直接给契约的消息。
@MainActor
public protocol RemoteCommandSource: AnyObject {
    /// /new 重新开始:当前这场归档,另起一场
    func startOver() async -> RemoteStartOverOutcome

    /// /resume 的候选:能切回的旧对话(当前这场除外),最近用过的在前;
    /// `time_label` 用 Mac 写好的时刻文案
    func listResumable() async -> [Vela_Remote_V1_ResumableConversation]

    /// /resume 选中一段:切回它
    func resume(id: String) async -> RemoteResumeOutcome

    /// /compact 手动压缩一次
    func compact() async -> RemoteCompactOutcome

    /// /reload 重新加载配置,回给用户看的一句摘要(原样回给手机)
    func reload() async -> String

    /// 切权限档(取值已由服务验过,不会是 UNSPECIFIED)
    func setPermissionMode(_ mode: Vela_Remote_V1_PermissionMode) async

    /// 切思考强度(取值已由服务验过,不会是 UNSPECIFIED)
    func setEffort(_ effort: Vela_Remote_V1_Effort) async

    /// 「$」弹窗的 skill 候选;`loading` = 第一次读还没读完(此时候选为空,不代表没有)
    func listSkills() async -> RemoteSkillListing
}

/// /new 重新开始的结果(照 ``RemoteErrorReason`` 的表映射成回复 / 状态码)
public enum RemoteStartOverOutcome: Sendable, Equatable {
    /// 旧对话归档、另起一场
    case done
    /// 有运行在跑(或重新开始 / 压缩 / 切回还没做完):先停止再试
    case busy
    /// 当前这场对话没写完盘:什么都没换
    case notSaved
}

/// /resume 切回的结果
public enum RemoteResumeOutcome: Sendable, Equatable {
    /// 已切回
    case done
    /// 有运行在跑(或重新开始 / 压缩 / 上一次切回还没做完):先停止再试
    case busy
    /// 没有这场可切回的旧对话(id 不对、已清、就是当前这场),或读不回来
    case notFound
    /// 当前这场对话没写完盘:什么都没换
    case notSaved
}

/// /compact 手动压缩的结果
public enum RemoteCompactOutcome: Sendable, Equatable {
    /// 压完了
    case done
    /// 对话还短,没有可压缩的
    case nothingToCompact
    /// 压缩中被停止
    case cancelled
    /// 有运行在跑(或上一次手动压缩 / 重新开始还没做完):先停止再试
    case busy
    /// 摘要失败或没写进盘,带原因
    case failed(String)
}

/// 「$」弹窗的 skill 候选,一次读取的样子
public struct RemoteSkillListing: Sendable, Equatable {
    /// 读得出的候选(读不出的文件不列)
    public var candidates: [Vela_Remote_V1_SkillCandidate]
    /// true = 第一次读还没读完,候选为空不代表没有,稍后再取;false 且候选为空 = 确实一个都没有
    public var loading: Bool

    public init(candidates: [Vela_Remote_V1_SkillCandidate] = [], loading: Bool = false) {
        self.candidates = candidates
        self.loading = loading
    }
}

/// /compact 结果的三句共用文案(Mac 上 /compact 的浮窗提示与手机的回复同一处定义,
/// 一句话只写一份;``RemoteCommandService`` 据此填 `CompactReply.text`)
public enum RemoteCompactText {
    public static let done = "已压缩对话上下文"
    public static let nothingToCompact = "对话还短,没有可压缩的"
    public static let cancelled = "已取消压缩"
}
