import AgentCore
import AppKit
import Provider
import Session
import SessionCore
import StatusSurface
import Transcriber

/// 「界面预览」页的样例数据:每打开一次这一页建一份,离开就跟着释放。
/// 喂给真视图的都是它们平时要的那些对象,只是哪儿都不通:没接协调器与真的转写器、设置只读不写、放行中心里挂的是假请求
@MainActor
final class PreviewSamples: ObservableObject {
    nonisolated static let approvalReason = "执行命令?\ngit commit -m \"整理好上周的会议纪要\""
    nonisolated static let approvalScope = "普通命令"

    /// 这一页此刻看得见:看不见时样例的循环动画停下
    @Published var isOnScreen = false
    /// 一小段对话:用户的话、三次工具调用(成功、失败、还在做)、回复
    let conversation: [ChatFeed.Message]
    let tasks: ChatFeed
    let taskPanel = TaskPanelSettings(defaults: ReadOnlyDefaults.shared)
    /// 任务卡上的停止要接了才出按钮;步骤全文读不出
    let taskActions = ChatTaskActions(approvals: nil, stop: { _ in }, stepDetail: { _, _ in nil })
    let approvals = TaskCardApprover(timeout: .seconds(86_400 * 365)) // 样例不过期
    let questions = QuestionCenter(timeout: .seconds(86_400 * 365))
    let input = ChatInputModel()
    let voice: ChatVoiceInput
    /// 「录音中」的样例:自己的草稿,语音源直接摆在录音中(不占真麦克风、不留挂着的任务)
    let recordingInput = ChatInputModel()
    let recordingVoice = SampleVoiceInput(phase: .recording)
    /// 不落盘
    let permissions = PermissionOptions(state: PermissionState())
    let modelInfo = ComposerModelInfo(defaults: ReadOnlyDefaults.shared)
    /// 底排的模型:一个智谱的,写得出思考强度
    static let models = ModelConfig(providers: [
        ModelProvider(id: "preview", name: "智谱", address: ModelEndpoint.defaultText, models: [
            ModelEntry(id: ModelPreferences.defaultBrain, seesImages: true, contextWindow: ModelPreferences.defaultContextWindow,
                       maxOutputTokens: ModelPreferences.defaultMaxOutputTokens),
        ]),
    ], decision: ModelRef(provider: "preview", model: ModelPreferences.defaultBrain))
    let commandMenu: ComposerMenuModel
    let pointing = PointingToolbarModel()

    init() {
        conversation = (try? Self.makeConversation()) ?? []
        tasks = ChatFeed()
        Self.taskEntries.forEach(tasks.updateTask)
        voice = ChatVoiceInput(transcriber: NoopTranscriber(), coordinator: SessionCoordinator(dictation: IdleMode(), agent: IdleMode()),
                               onText: { _ in }, onError: { _ in })
        commandMenu = Self.makeCommandMenu()
        modelInfo.update(Self.models)
        input.draft = "把昨天那份周报的要点整理出来,发到群里之前先给我看一眼"
        recordingInput.draft = "把昨天那份周报的要点整理出来"
        pointing.loaded = .selector
    }

    /// 合成的麦克风电平,给「录音中」的样例:按当前时间算,像说话一样一阵一阵,两阵之间回到 0;
    /// 确定性,同一时刻读几次都一样
    nonisolated static func speakingLevel(at date: Date) -> Float {
        let period = 3.0, burst = 1.3
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        guard phase < burst else { return 0 }
        let ramp = Float(min(phase / 0.08, 1)) // 出声起头很快到满
        let wobble = 0.55 + 0.45 * sin(2 * .pi * phase * 4.3) // 一阵里再起伏几次
        return ramp * Float(wobble)
    }

    /// 在放行中心挂两件(同一件任务的,一前一后),一直挂到这一页没了
    func askForApproval() async {
        let approver = approvals.approver(for: Self.awaitingTask.taskID)
        let request = ApprovalRequest(reason: Self.approvalReason, alwaysScope: Self.approvalScope)
        async let first = approver.approve(request)
        async let second = approver.approve(request)
        _ = await (first, second)
    }

    /// 浮窗上的问卡(单选,带推荐项);点了没反应
    static var question: QuestionCard {
        QuestionCard(id: "preview-question", question: "发给哪个张伟?", header: "收件人", options: [
            .init(label: "张伟(设计)", note: "上周和你开过会"), .init(label: "张伟(财务)"),
        ], recommended: 0, answer: { _, _ in }, skip: {})
    }

    /// 在问人中心挂一张多选的问卡(带推荐项),一直挂到这一页没了或点了
    func askQuestion() async {
        _ = try? await questions.ask(.init(
            question: "周报发之前,要我先做哪几件?", options: [
                .init(label: "整理本周的日程", description: "从日历里按天列出会议"),
                .init(label: "汇总待办", description: "勾掉的和到期的各几条"),
                .init(label: "只写草稿", description: "不碰别的"),
            ], multiple: true, header: "周报", detail: "可以多选;不选就跳过", recommended: 0))
    }

    // MARK: - 任务

    static let runningTask = ChatFeed.TaskEntry(
        taskID: "preview-running", kind: "desktop", instruction: "把上个月的截图按日期归档", stage: .running, worker: "desktop",
        steps: [
            .init(tool: "run_script", note: "", callID: "s1", detail: "列出下载目录里的图片", state: .ok),
            .init(tool: "run_script", note: "退出码 1:mv: 截图-3.png: Permission denied", callID: "s2", detail: "把截图移进归档文件夹", state: .failed),
            .init(tool: "open_app", note: "", callID: "s3", detail: "访达", state: .ok),
            .init(tool: "type_text", note: "", callID: "s4", detail: "2026-11 截图", state: .running),
        ], journalID: "preview") // 真任务一开工就有会话记录;没有的话步骤画成点不开的灰字
    static let awaitingTask = ChatFeed.TaskEntry(
        taskID: "preview-awaiting", kind: "desktop", instruction: "把会议纪要提交到仓库", stage: .awaitingApproval, worker: "desktop")
    static let taskEntries: [ChatFeed.TaskEntry] = [
        runningTask,
        awaitingTask,
        .init(taskID: "preview-spawned", kind: "desktop", instruction: "查三家竞品的定价", stage: .running, worker: "desktop",
              dispatchedBy: "preview-running"),
        .init(taskID: "preview-completed", kind: "desktop", instruction: "把选中的那段话改写得更正式一点", stage: .completed,
              conclusion: "改好了,已经替换了原文。"),
        .init(taskID: "preview-failed", kind: "desktop", instruction: "看看官网通不通", stage: .failed, failure: "连不上网"),
    ]

    // MARK: - 工具卡

    static let saidOnCards: Set<String> = ["取消「评审」"]
    static let toolCards: [ToolCard] = [
        ToolCard(title: "明天 · 7 件日程", rows: [
            .init(lead: "10:00", text: "站会", note: "会议室 A", button: .init(title: "取消", action: .say(text: "取消「站会」"))),
            .init(lead: "13:30", text: "评审", button: .init(title: "取消", action: .say(text: "取消「评审」"))),
            .init(lead: "15:00", text: "和设计对一遍新版的对话窗口与任务面板", note: "线上"),
            .init(lead: "16:00", text: "一对一"), .init(lead: "17:00", text: "周会"), .init(lead: "18:30", text: "取快递"), .init(lead: "全天", text: "妈妈生日"),
        ], footer: .init(title: "在日历中打开", action: .openCalendar)),
        ToolCard(title: "已记下待办", rows: [
            .init(text: "买牛奶", note: "今天到期", button: .init(title: "勾掉", action: .say(text: "勾掉「买牛奶」"))),
            .init(text: "回房东的消息", note: "明天 18:00到期 · 优先级高", button: .init(title: "勾掉", action: .say(text: "勾掉「回房东的消息」"))),
        ]),
    ].compactMap(\.self)

    // MARK: - 对话

    /// 走真的会话日志与消息列表投影折出来,只在内存里
    private static func makeConversation() throws -> [ChatFeed.Message] {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let inbox = try registry.register(InboxProjection())
        let chat = try registry.register(ChatProjection())
        let session = try store.create("preview")

        let said = EventInputLabel.render(source: .voice, title: "preview", body: "把上周会议的结论记下来,整理截图那件不用做了")
        try session.append(.userMessage(UserMessage(id: "u1", content: [.text(TextBlock(text: said))], source: .user)), surfaceOp: .append)

        func reply(_ id: String, _ content: [ContentBlock]) throws {
            let message = SessionCore.AssistantMessage(id: id, content: content, source: ModelMessageSource(provider: "preview", model: "preview"))
            try session.append(.assistantMessage(AssistantMessageData(turn: 1, step: 1, message: message, stream: [])), surfaceOp: .append)
        }
        func result(_ callID: String, _ text: String, failed: Bool = false) throws {
            let message = ToolResultMessage(id: "r-\(callID)", content: [.text(TextBlock(text: text))], source: ToolMessageSource(callId: callID),
                                            toolCallId: callID, isError: failed ? true : nil)
            try session.append(.toolResult(ToolResultData(turn: 1, step: 1, message: message)), surfaceOp: .append)
        }
        try reply("a1", [
            .toolCall(ToolCallBlock(id: "c1", name: MainAgentTools.searchToolName, arguments: #"{"query": "上周会议的结论"}"#)),
            .toolCall(ToolCallBlock(id: "c2", name: MainAgentTools.stopToolName, arguments: #"{"task_id": "整理截图"}"#)),
            .toolCall(ToolCallBlock(id: "c3", name: MainAgentTools.memoryToolName, arguments: #"{"line": "先修稳定性,再加新功能"}"#)),
        ])
        try result("c1", "找到 3 条")
        try result("c2", "这件已经做完了", failed: true)
        try reply("a2", [.text(TextBlock(text: """
        记下了,上周会议的结论有两条:

        1. **先修稳定性**,再加新功能
        2. 周五之前把周报发出来

        整理截图那件已经做完了,不用停。
        """))])

        let feed = ChatFeed()
        try feed.follow(session, chat: chat, inbox: inbox, registry: registry)
        return feed.messages
    }

    // MARK: - 命令弹窗

    /// 打了「/s」时弹出的那一张。文件与目录都不去开,也不占会话期的 Esc
    private static func makeCommandMenu() -> ComposerMenuModel {
        let skill = Skill(name: "summary", description: "把一段文字压成三句话", body: "", file: URL(fileURLWithPath: "/dev/null"))
        let menu = ComposerMenuModel(defaults: ReadOnlyDefaults.shared, loadSkills: { SkillLibrary.Loaded(skills: [skill]) },
                                     yieldEscape: { _ in }, isShiftDown: { false }, announce: { _ in })
        menu.openMCPConfig = {}
        menu.openSkillsFolder = {}
        let field = NSTextView()
        field.string = "/s"
        field.setSelectedRange(NSRange(location: 2, length: 0))
        menu.textChanged(in: field)
        return menu
    }
}

/// 什么都不做的会话:样例的语音按钮不接真的收音
private final class IdleMode: SessionMode {
    func run(until release: ReleaseSignal) async {}
}

/// 预览专用的语音输入:直接摆在给定的相位,点了不动(界面预览的「录音中」样例用)
@MainActor
final class SampleVoiceInput: VoiceInputSource {
    @Published private(set) var phase: ChatVoiceInput.Phase

    init(phase: ChatVoiceInput.Phase) {
        self.phase = phase
    }

    func toggle() {}
}

/// 读得到、写不进的设置:样例里就算有哪个开关真被拨动了,也不改用户的设置
final class ReadOnlyDefaults: UserDefaults, @unchecked Sendable {
    /// 限在主线程:`-c release` 不认上面那句 `@unchecked Sendable`,不限就编译不过(调试编译认,测试发现不了)
    @MainActor static let shared = ReadOnlyDefaults(suiteName: nil) ?? ReadOnlyDefaults()

    override func set(_ value: Any?, forKey defaultName: String) {}
    override func set(_ value: Bool, forKey defaultName: String) {}
    override func set(_ value: Int, forKey defaultName: String) {}
    override func set(_ value: Float, forKey defaultName: String) {}
    override func set(_ value: Double, forKey defaultName: String) {}
    override func set(_ url: URL?, forKey defaultName: String) {}
    override func removeObject(forKey defaultName: String) {}
}
