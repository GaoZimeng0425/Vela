import Foundation
import AgentCore
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import Session

/// 手机端命令的数据源(ADR-0036 第 6 节第 7 步):把 Mac 上的命令入口接成 ``RemoteBridge``
/// 认的形状——主 Agent 运行器的四个命令(重新开始、切回、压缩与候选列表)、重读配置、权限档、
/// 思考强度与 skill 候选。不另写一版命令逻辑:四个命令直接调运行器(Mac 的浮窗提示层不在这里,
/// 手机的「做成没做成」经 gRPC 状态码回);结果枚举由 ``RemoteCommandService`` 映射成回复与状态码。
@MainActor
final class PhoneCommandSource: RemoteCommandSource {
    /// 四个命令的入口(`MainAgentRunner` 的同一批方法;闭包注入是为了测试用假件)
    private let startOverWork: @MainActor () async -> MainAgentRunner.StartOverOutcome
    private let resumeWork: @MainActor (String) async -> MainAgentRunner.ResumeOutcome
    private let compactWork: @MainActor () async -> MainAgentRunner.CompactOutcome
    private let resumables: @MainActor () async -> [ResumableConversation]
    /// /reload 的入口(AppEnvironment.reloadConfiguration 同一处)
    private let reloadConfig: @MainActor () async -> String
    /// 权限档(全机一份;切档经 ``PermissionState/setMode(_:)``)
    private let permissions: PermissionState
    /// skill 库的一次读取(与 Mac 输入 $ 同一个入口,`SkillLibrary.load(from:)`)
    private let loadSkills: @Sendable () async -> SkillLibrary.Loaded
    /// 思考强度的写入口(设置页同一处:写 `ModelPreferences.effortKey`)
    private let writeEffort: @MainActor (String) -> Void

    /// 上一次读到的 skill 候选(nil = 第一次读还没读完,或 /reload 之后待重读):
    /// 与 Mac 输入 $ 同一个口径,读完记下不再重读;Mac 的弹窗每次现读,手机这边由 /reload 作废重读
    private var skillCache: [Vela_Remote_V1_SkillCandidate]?
    /// 正在读的那一趟(同一时间只读一遍;测试等它读完)
    private var skillLoad: Task<Void, Never>?

    /// 读完了没有(测试看)
    var skillsLoaded: Bool { skillCache != nil }

    init(
        startOver: @escaping @MainActor () async -> MainAgentRunner.StartOverOutcome,
        resume: @escaping @MainActor (String) async -> MainAgentRunner.ResumeOutcome,
        compact: @escaping @MainActor () async -> MainAgentRunner.CompactOutcome,
        resumableConversations: @escaping @MainActor () async -> [ResumableConversation],
        reload: @escaping @MainActor () async -> String,
        permissions: PermissionState,
        loadSkills: @escaping @Sendable () async -> SkillLibrary.Loaded,
        setEffort: @escaping @MainActor (String) -> Void
    ) {
        self.startOverWork = startOver
        self.resumeWork = resume
        self.compactWork = compact
        self.resumables = resumableConversations
        self.reloadConfig = reload
        self.permissions = permissions
        self.loadSkills = loadSkills
        self.writeEffort = setEffort
    }

    // MARK: - RemoteCommandSource

    func startOver() async -> RemoteStartOverOutcome {
        switch await startOverWork() {
        case .done: .done
        case .busy: .busy
        case .notSaved: .notSaved
        }
    }

    func listResumable() async -> [Vela_Remote_V1_ResumableConversation] {
        await resumables().map(Self.proto)
    }

    func resume(id: String) async -> RemoteResumeOutcome {
        switch await resumeWork(id) {
        case .done: .done
        case .busy: .busy
        case .notFound: .notFound
        case .notSaved: .notSaved
        }
    }

    func compact() async -> RemoteCompactOutcome {
        switch await compactWork() {
        case .done: .done
        case .nothingToCompact: .nothingToCompact
        case .cancelled: .cancelled
        case .busy: .busy
        case .failed(let why): .failed(why)
        }
    }

    func reload() async -> String {
        let summary = await reloadConfig()
        forgetSkills()
        return summary
    }

    /// 配置在 Mac 上被重读(对话窗口的 /reload、「Agent 配置」页保存之后,组装根调):/reload 在 Mac 上连 skill
    /// 一起重扫,候选随之作废,下一次 ListSkills 现读(同「弹窗列出的是最新的」)
    func forgetSkills() {
        skillCache = nil
        skillLoad?.cancel()
        skillLoad = nil
    }

    func setPermissionMode(_ mode: Vela_Remote_V1_PermissionMode) async {
        permissions.setMode(PhoneOptionMapping.mac(mode))
    }

    func setEffort(_ effort: Vela_Remote_V1_Effort) async {
        writeEffort(PhoneOptionMapping.mac(effort))
    }

    /// 第一次调用触发读(照 Mac 上输入 $ 那样:后台读、读的时候答「还在读」),读完记下;
    /// 没读完时同一时间只有一趟在读,谁都不重读
    func listSkills() async -> RemoteSkillListing {
        if let skillCache { return RemoteSkillListing(candidates: skillCache, loading: false) }
        triggerSkillLoad()
        return RemoteSkillListing(candidates: [], loading: true)
    }

    // MARK: - skill 候选

    private func triggerSkillLoad() {
        guard skillLoad == nil else { return }  // 已经在读:不另起一趟
        let load = loadSkills
        skillLoad = Task { [weak self] in
            let loaded = await load()
            guard let self, !Task.isCancelled else { return }
            skillCache = loaded.skills.map { skill in
                Vela_Remote_V1_SkillCandidate.with {
                    $0.name = skill.name
                    $0.description_p = skill.description
                }
            }
            skillLoad = nil
        }
    }

    // MARK: - 折行

    /// 一场旧对话 → 契约的消息:第一句原话原样给(可多行,显示取第一行),时刻文案用 Mac 写好的那份
    private static func proto(_ conversation: ResumableConversation) -> Vela_Remote_V1_ResumableConversation {
        .with {
            $0.id = conversation.id
            $0.lastAtMs = Int64((conversation.lastAt.timeIntervalSince1970 * 1000).rounded())
            $0.timeLabel = MainAgentRunner.resumeTime(conversation.lastAt)
            $0.firstSaid = conversation.firstSaid ?? ""
            $0.messageCount = Int32(conversation.messageCount)
        }
    }

    // MARK: - 组装根的装配

    /// 接线(ADR-0036 第 3.1 节):数据源适配 + 命令服务,`services` 每次起服务端时算一遍、
    /// 返回同一个服务实例——每个监听地址各起一个服务端,注册的是同一份。
    /// 单独成函数,接线测试从这里核对(AppEnvironment 在单测里建不起来,测试直接调它)。
    /// `reload` 是 /reload 的完整动作:重读并回摘要,摘要照 Mac 一样作提示行进消息列表
    /// (AppEnvironment.reloadConfiguration 之后再 addChatNotice,同 ComposerCommandActions 的接法)
    @MainActor
    static func wired(
        main: MainAgentRunner, permissions: PermissionState,
        reload: @escaping @MainActor () async -> String,
        loadSkills: @escaping @Sendable () async -> SkillLibrary.Loaded = { SkillLibrary.load(from: VelaHome.url("skills")) },
        setEffort: @escaping @MainActor (String) -> Void = { UserDefaults.standard.set($0, forKey: ModelPreferences.effortKey) }
    ) -> (source: PhoneCommandSource, service: RemoteCommandService,
          services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhoneCommandSource(
            startOver: { await main.startOver() },
            resume: { await main.resume($0) },
            compact: { await main.compact() },
            resumableConversations: { await main.resumableConversations() },
            reload: reload, permissions: permissions, loadSkills: loadSkills, setEffort: setEffort)
        let service = RemoteCommandService(source: source)
        return (source, service, { [service] in [service] })
    }
}
