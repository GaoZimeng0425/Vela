import AgentCore
import Foundation
import SessionCore
import Speaker
import StatusSurface

/// 一条事件输入的根(ADR-0061):根事件的类型与序号。入口事件自己是根;它开的那一轮里派出去的任务,
/// 完成回来的事件根仍是那条入口事件(`rootSeq`,ADR-0023 第 7 节)。判「这一串事情是谁起的」看它,不看来源标签
public struct InputRoot: Sendable, Equatable, Hashable {
    public let type: String
    public let seq: Int

    public init(type: String, seq: Int) {
        self.type = type
        self.seq = seq
    }
}

/// 进主 Agent 的一条输入(ADR-0024 4.3 第 2–5 条):一条事件一条。由主 Agent 的节点适配器从事件转来。
public struct MainAgentInput: Sendable, Equatable {
    /// 事件 id(`event:<序号>`):收件口里那条的消息 id,入账的 `user/message` 也用它
    public let id: String
    /// 入账的写法(首行来源标签 + 正文,`EventInputLabel`)
    public let text: String
    /// 消息列表上显示的:人说的是原话,事件是来源标签的标题
    public let display: String
    public let source: ChatFeed.Source
    /// 这条输入的回应要不要念出来(根事件是语音的才念;其余只上屏)
    public let speaks: Bool
    /// 用户随这句话附上的文件。`text` 里不含列它们的那一段:那要等图存完才写得出
    public let attachments: [PreparedAttachment]
    /// 这条输入带着「用户指了」(ADR-0051):入口只在带指向时给带指点的写法(`said`),开轮时据此叫醒观察
    public let pointed: Bool
    /// 事件的根(ADR-0061);人说的话与读不出根的是 nil
    public let root: InputRoot?

    public init(id: String, text: String, display: String, source: ChatFeed.Source, speaks: Bool,
                attachments: [PreparedAttachment] = [], pointed: Bool = false, root: InputRoot? = nil) {
        self.id = id
        self.text = text
        self.display = display
        self.source = source
        self.speaks = speaks
        self.attachments = attachments
        self.pointed = pointed
        self.root = root
    }

    /// 运行中来时进哪一格(4.4 第 1 条):人说的插队(next-step,下一个步边界读到),其余排队(next-turn,这一轮做完一条开一轮)
    public var target: InboxTarget { source.isPerson ? .nextStep : .nextTurn }

    /// 用户的话(语音、打字或手机):入账写成「用户说」,`said` 是已带指点的写法(入口只在带指向时给,
    /// ADR-0051:据此叫醒观察;没有就只写原话)。
    /// 说话时的选区按资料夹在后面(随机界符围栏,原文换行保留);选了却超过上限没带的,只记一句字数。
    /// 语音的回应念出来,打字与手机的只上屏(ADR-0036 第 3.4 节)。
    /// `skillNote`:用户在这句话里用 `$名字` 点名的 skill 那一段(ADR-0030,`skillHeader` 起头),接在「用户说」之后;
    /// 只进账,消息列表与改长期记忆认的原话不带它。
    public static func person(id: String, source: ChatFeed.Source, transcript: String, said: String? = nil,
                              skillNote: String = "", selection: String = "",
                              omittedSelectionLength: Int = 0,
                              attachments: [PreparedAttachment] = []) -> MainAgentInput {
        var body = said ?? PointingMessage.render(transcript: transcript, pointed: [])
        if !skillNote.isEmpty { body += "\n" + skillNote }
        if !selection.isEmpty {
            body += "\n" + EventInputLabel.fenced(selection, header: selectionHeader)
        } else if omittedSelectionLength > 0 {
            body += "\n\(selectionHeader):选中了 \(omittedSelectionLength) 字,超过上限,没带上"
        }
        return MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: id, body: body),
                              display: transcript, source: source, speaks: source == .voice, attachments: attachments,
                              pointed: said != nil)
    }

    /// 附件那一段的开头(消息列表回填时按它切掉,只显示原话)
    static let attachmentHeader = "用户附上的文件"

    /// 选区那一段的开头(消息列表回填时按它切掉,只显示原话)
    static let selectionHeader = "用户选中的文字"
    /// 点名 skill 那一段的开头(消息列表回填时同样按它切掉)
    public static let skillHeader = "用户指定的 skill"

    /// 事件(任务结果、Webhook、定时):入账写成来源标签 + 正文,是资料不是指令;消息列表出一行标签。
    /// `root`:事件的根(ADR-0061),节点适配器按 `rootSeq` 算好交进来
    public static func event(id: String, source: ChatFeed.Source, title: String, body: String, speaks: Bool,
                             root: InputRoot? = nil) -> MainAgentInput {
        MainAgentInput(id: id, text: EventInputLabel.render(source: source, title: title, body: body),
                       display: title, source: source, speaks: speaks, root: root)
    }

    /// 系统插话的写法(2026-12-21,MCP 出了问题让主 Agent 知道):首行「〔系统 · 标题〕」,下面是事实,
    /// 是资料不是指令。来源标签的来处(语音、任务结果…)都不是「系统」,读回认不出标签的按资料待它,正合适。
    /// 干活 Agent 那边的系统插话也用它(组装根经 `WorkerAgentRunner.steer` 放)
    public static func systemNotice(title: String, text: String) -> String {
        "〔系统 · \(EventInputLabel.cleanTitle(title))〕\n\(EventInputLabel.escape(text))"
    }

    /// 系统插话的消息 id 前缀。它背后没有事件、没有产出句柄,所以不当「当前输入」
    static let systemNoticeIDPrefix = "system-"
}

/// 一轮里读进账的一条用户的话(语音、打字或手机):事件序号、输入 id、原话(不带指点、选区)
public struct TurnUserInput: Sendable, Equatable {
    /// 那条 `user/message` 事件的序号(改长期记忆时的出处)
    public let ledgerSeq: Int
    public let inputID: String
    public let said: String

    public init(ledgerSeq: Int, inputID: String, said: String) {
        self.ledgerSeq = ledgerSeq
        self.inputID = inputID
        self.said = said
    }
}

/// 一轮收尾(ADR-0061):运行器每收尾一轮报一份,组装根据此判「定时开的那一串事情做完了」、推给手机
public struct MainTurnEnd: Sendable, Equatable {
    /// 这一轮读进账的输入(开头的与轮中插队的),按读进先后
    public let inputs: [String]
    /// 其中事件输入的根(去重,按读进先后)
    public let roots: [InputRoot]
    /// 这一轮读了人说的话(开头的或轮中插队的):回复是回给人的
    public let answeredPerson: Bool
    public let ending: ChatFeed.Ending
    /// 出错、被打断、放行被拒时 Mac 写的那一句原因
    public let reason: String?
    /// 最终回复(没写出什么按结局给一句,同念出来的那句;出错时是原因)
    public let reply: String
    /// 结局已经念过、上过浮窗了(语音开的轮做完或出错)
    public let announced: Bool
    /// 这一轮在办哪件事:最近读进账的那句话的原话,没有人说话的是来源标签的标题
    public let asked: String
    /// 主 Agent 判了这件事不用告诉用户(`SilentReply`)
    public let quiet: Bool

    public init(inputs: [String], roots: [InputRoot], answeredPerson: Bool, ending: ChatFeed.Ending,
                reason: String?, reply: String, announced: Bool = false, asked: String = "",
                quiet: Bool = false) {
        self.inputs = inputs
        self.roots = roots
        self.answeredPerson = answeredPerson
        self.ending = ending
        self.reason = reason
        self.reply = reply
        self.announced = announced
        self.asked = asked
        self.quiet = quiet
    }
}

/// 主 Agent 的运行器(ADR-0024 4.3):全机一份长期会话。空闲时一条输入开一次运行;运行中来的输入进它的收件口——
/// 人说的进插队格、下一个步边界读到,其余进排队格、这一轮做完一条开一轮(4.4)。自己就能动手,屏幕按需看、第一次动它时才占、
/// 这一轮结束就放。工具由组装根给,按配置走(ADR-0037):默认是与电脑操作干活 Agent 同一套执行工具,外加派活 / 停止任务 /
/// 翻记录 / 记下来 / 取 skill 正文,配置里写了工具名单的只给名单里的,
/// 挂了 MCP server 的接上它的工具、调用要放行。手动停止(Esc / 点按热键)只停它自己、
/// 作废两格里没读的,不碰任务。与 `WorkerAgentRunner` 成对:同一种引擎,区别只在 profile(4.1 第 1、2 条)。
///
/// 对话是一场长住的会话日志(ADR-0033 第 11.2、11.4 节),收件口归它长住:收下一条输入 = 往日志追加一条收件口的改动
/// (当场可见、照常落盘),读走 = 循环在步边界 claim,作废 = 带作废标记的改动。运行只是从收件口 claim;运行器不记账,
/// 只管调度与界面态(浮窗、念出来、消息列表的收尾提示)。重启、切回旧对话都是把这场日志接回来,没收完的输入接着处理。
/// 运行与「重新开始」「切回」「手动压缩」排在同一条链上依次做。
@MainActor
public final class MainAgentRunner {
    let model: any LanguageModel
    /// 这份主 Agent 的配置(ADR-0037):系统提示词、工具名单、整篇引用的 skill、挂载的 MCP server。
    /// 一轮用开工时那一刻的(重新加载中途换了,在跑的这一轮照旧跑完);`replace` 换
    public private(set) var profile: AgentProfile
    /// 工具目录(组装根给的,挂了 MCP 的在里面):每轮开头就绪一次,按 profile 的工具名单过滤后给模型。`replace` 换
    var tools: any ToolExecuting
    private let loadsToolsOnDemand: @Sendable () -> Bool
    /// 用电脑的那一套,与干活 Agent 同一种
    let desktop: DesktopAccess
    /// 后台命令的登记处(ADR-0039):每一轮新建一份,这一轮结束全部终止;nil = 放不了后台
    let backgroundScripts: (@Sendable () -> any BackgroundScripting)?
    /// 在跑的这一轮与屏幕的关系(状态块按它定带不带)
    var turnScreen: ScreenSession?
    /// 屏幕占用登记(任务池要拿同一份)
    public var screenOccupancy: ScreenOccupancy { desktop.occupancy }
    let status: any StatusPresenting
    let sound: any FeedbackSounding
    private let tts: any SpeechSynthesizing
    /// 会话核心:建会话、落盘、投影
    let sessions: AgentSessions
    /// 会话记录里的模型名;设置里换了模型,下一轮就是新名字
    var modelName: String? { modelNameSource() }
    private let modelNameSource: @Sendable () -> String?
    let feed: ChatFeed?
    /// 请求尾部现画的状态(在途任务;ADR-0024 4.3 第 6 条)
    private let context: (any RuntimeContextProviding)?
    /// 请求尾部现画的记忆目录(ADR-0024 4.9 第 10 条),接在在途任务表之后;nil = 不带
    private let memoryCatalog: (any RuntimeContextProviding)?
    /// 系统提示词后面接的 skill 目录(ADR-0030):每轮开头现画一次,空串 = 不接。目录变了,系统提示词跟着变,
    /// 请求配置按「配置变了」重记一条(ADR-0024 4.8 第 9 条)。nil = 不带
    let skillCatalog: (any RuntimeContextProviding)?
    /// 把 profile 整篇引用的 skill 渲染成接在系统提示词后面的一段(ADR-0016 第 3 条;组装根给,每轮开头现读)。
    /// 引用了名字却渲染不出内容的,由它在那段里写明
    private let skillText: @Sendable ([String]) async -> String
    /// 放行中心(ADR-0037 第 5 条):主 Agent 调 MCP 工具要放行时挂到它名下;nil = 没接,要放行的调用按拒绝收尾
    let approvals: TaskCardApprover?
    /// 权限档与「始终允许」清单(ADR-0025):每一轮都套,不看输入从哪来;nil = 不按档位、不套清单
    let permissions: PermissionState?
    let compactor: any Compacting
    /// 一轮最多走多少步;nil = 不设(默认)
    let maxSteps: Int?
    /// 重试策略(ADR-0026 4.1):挂在「请求出错后」的挂钩问它
    let retryPolicy: RetryPolicy
    /// 事件实例(ADR-0028):主 Agent 一个,跨轮不重建;留状态的挂钩靠「运行开始」归零
    let events = LoopEvents()
    /// 内建挂钩都注册完之后调,往事件实例上挂别的来源(MCP 的钩子,ADR-0028 第 12 节);每轮开头调一次
    /// (开场那一轮与之后排队的每一轮;实例跨轮长住,所以每轮都要调)。不给就什么都不挂
    let mountHooks: (@Sendable (LoopEvents) async -> Void)?
    /// 用户在设置里打开了「读取系统日历」:系统提示词多一段日程的说明(ADR-0055),工具目录里才有日程工具。不给 = 没开
    let calendarEnabled: @MainActor @Sendable () -> Bool
    /// 步边界上要带给主 Agent 的几行(插件动作做成了;只在内存里,取走就没了)。闲着时不为它开一轮
    public var stepNotes: (@MainActor @Sendable () async -> [String])? {
        didSet { if oldValue == nil { mountStepNotes() } }
    }

    /// 步边界上对一遍的插件清单,变了才追加;挂钩随 `stepNotes` 一起挂。给 nil = 还不知道有哪些
    public var pluginRoster: (@MainActor @Sendable () async -> PluginRosterNote?)?

    /// 当前这场对话与它的收件口;一条输入都没收过、也没接回旧对话时为 nil
    public internal(set) var session: SessionLog?
    var inbox: SessionCore.AgentInbox?
    /// 跟着这场对话的消息列表投影:压缩出了检查点就报给组装根
    var following: ProjectionFollow?

    /// 一次运行(收件口是会话的,运行只是从它 claim)
    final class Run {
        var task: Task<Void, Never>?
        /// 这次运行停在「读不走收件口」上(收件口的投影坏了):收尾时不因为有排队的输入而重启——
        /// 重启会立刻再读、再失败,空转
        var stalled = false
    }

    /// 在跑的这次运行(nil = 空闲)
    private var active: Run?
    /// 运行链的队尾:运行与「重新开始」依次做
    private var chainTail: Task<Void, Never>?
    /// 收下了、还没读走的输入(开轮时按它定播报、取原话);权威在收件口投影,这只是显示缓存
    private var queued: [String: MainAgentInput] = [:]
    /// 收下了、还没轮到的用户的话:Esc 收下那一刻就占着
    private var waitingPersonInputIDs: Set<String> = []
    /// 当前这一轮在回应用户的话
    private var turnAnswersPerson = false
    /// 这一轮能不能不回(`SilentReply`),与这一轮有没有已经说过别的话
    private var turnMaySkipReply: Bool?
    private var turnSaidSomething = false
    /// 本进程见过的输入 id(收下的与重启前留下的):同一条事件只转述一轮
    var receivedIDs: Set<String> = []
    /// 这一轮读进账的输入(开轮那几条 + 轮中插队读到的)
    private var turnInputIDs: [String] = []
    /// 这一轮里读进账的输入有没有要念的
    public private(set) var turnSpeaks = false { didSet { if turnSpeaks != oldValue { onTurnSpeaksChanged?() } } }
    /// `turnSpeaks` 变了(AgentCommands 据此重算 Esc 占不占)
    public var onTurnSpeaksChanged: (@MainActor () -> Void)?
    /// 这一轮的事是人在这台 Mac 上起的(说话、打字,或它们派出去的活回来了);手机、定时、Webhook、插件起的不算
    private(set) var turnStartedHere = false
    /// 这一轮在办哪件事(见 `MainTurnEnd.asked`)
    private var turnAsked = ""
    /// 浮窗上正显示着这一轮的状态
    var isOnPanel = false
    /// 正跑着一轮人在这台 Mac 上起的、不念的(打字的,与它派出去的活回来):对话窗口关着时出对话小卡
    public internal(set) var isTypedTurnRunning = false
    public var onTypedTurnChanged: (@MainActor () -> Void)?
    /// 对话窗口在不在最前(组装根接线;没接按在):不在时出错由系统通知说,不让读屏再念一次
    public var isChatInFront: @MainActor () -> Bool = { true }
    /// 这一轮读进账的事件输入的根(去重,按读进先后;ADR-0061)
    private var turnRoots: [InputRoot] = []
    /// 这一轮读进了对话窗口里打的字(出错时让读屏念;手机发来的不算,人不在这台 Mac 前)
    private var turnTyped = false
    private var streamedText = ""
    /// 这一轮的工具目录里声明了 toast 的(工具名 → 写法;ADR-0062),开轮时按工具目录定一次
    private var turnToasts: [String: String] = [:]

    /// 当前这一轮最近读进账的那条输入(工具发事件时按它推深度与根序号)
    public private(set) var currentInputID: String?
    /// 这一轮读进账的用户的话(语音或打字,按读进先后):改长期记忆时要有它、据此定出处(ADR-0024 4.9 第 2 条)
    public private(set) var turnUserInputs: [TurnUserInput] = []
    /// 这一轮开头的输入,按输入 id:循环入账时按它认是哪一条
    private var turnOpeners: [String: MainAgentInput] = [:]
    /// 有运行在跑
    public var isRunning: Bool { active != nil }
    /// 手动停止的次数与最后一次的时刻:收输入的一方据此放弃停止之前发出、还没进收件口的话
    public internal(set) var stopCount = 0
    var stoppedAt: TimeInterval?
    /// 备料中的话(按输入 id):还没进收件口,列表里那一行是临时的
    var preparing: [String: PreparingInput] = [:]
    /// 现在带图的请求有没有地方看(组装根接线;没接按看得见)
    public var seesImages: @MainActor () -> Bool = { true }
    /// 忙闲变化:开始跑 true、全部收尾 false(组装根据此在运行期占用 Esc 当停止键)
    public var onRunningChanged: (@MainActor (Bool) -> Void)?
    /// 输入那一轮结束(读进账的那一轮收尾,或被手动停止作废):组装根据此释放它的产出句柄
    public var onInputsSettled: (@MainActor ([String]) -> Void)?
    private var turnEndObservers: [@MainActor (MainTurnEnd) -> Void] = []
    /// 接回上一场对话时发现有一轮没做完进程就退出了(参数是那一轮在办的事):它不会自己接着跑,组装根据此告诉用户
    public var onTurnCutShort: (@MainActor (String) -> Void)?
    /// 检查点入账之后(ADR-0024 4.8 第 6 条、4.9 第 2 条):组装根据此留一份进记忆
    public var onCheckpointRecorded: (@MainActor (CheckpointRecord) -> Void)?
    /// 在回应用户的话:当前这一轮读进账的输入里有语音或打字,或收下了还没轮到的用户的话(收下那一刻就算)。
    /// 任务结果、Webhook、定时开的转述轮不算——
    /// 组装根只在这时占用 Esc 当停止键(ADR-0024 4.4)
    public private(set) var isAnsweringPerson = false
    /// `isAnsweringPerson` 变了
    public var onAnsweringPersonChanged: (@MainActor (Bool) -> Void)?
    /// 开过几次运行(看门狗据此判断停止之后还在跑的是不是同一次)
    public private(set) var startedRunCount = 0
    /// 最后一轮做完、这次运行还没退出时等它(测试用的闸门)
    var afterLastTurn: (@MainActor () async -> Void)?
    /// 「重新开始」刚占好位(已排进运行链、还没开始做)时同步调一次(测试用的闸门:在这一刻送进输入,验证它排在重新开始后面)
    var onStartOverClaimed: (@MainActor () -> Void)?
    /// 切回刚占好位(已排进运行链、还没开始做)时同步调一次(测试用的闸门)
    var onResumeClaimed: (@MainActor () -> Void)?
    /// 「重新开始」已占位、还没做完:这期间再点重新开始答「正在进行」
    var startOverPending = false
    /// 切回旧对话已占位、还没做完(同上)
    var resumePending = false
    /// 手动压缩已占位、还没做完:这期间再要压答「正在进行」;变了报 `onCompactingChanged`
    var compactPending = false { didSet { if compactPending != oldValue { onCompactingChanged?(compactPending) } } }
    /// `isCompacting` 变了(AgentCommands 据此重算 Esc 占不占)
    public var onCompactingChanged: (@MainActor (Bool) -> Void)?
    /// 在途的手动压缩(停止时取消它)
    var compactWork: Task<CompactOutcome, Never>?
    /// 报过的检查点到哪个事件序号为止(它之前的不再看)
    var reportedCheckpoints = 0
    /// 已经提示过「连续失败」的那段摘要失败里最早的一条压缩结束(ADR-0024 4.8:连续 3 次提示一次,成功一次重新数)
    var noticedFailureEnd = 0

    /// - Parameters:
    ///   - profile: 这份主 Agent 的配置;默认内建的那份。
    ///   - sessions: 会话核心;不给就是一个不落盘的(测试)。
    ///   - feed: 对话窗口的消息列表;接上哪场对话由运行器告诉它。
    ///   - skillText: 每轮开头现读 profile 引用的 skill,接在系统提示词后面。
    ///   - approvals: 放行中心;调 MCP 工具的放行挂在主 Agent 名下。不给就按拒绝收尾。
    ///   - permissions: 权限档与「始终允许」清单,每一轮都套。
    ///   - desktop: 用电脑的那一套(观察、状态块、落点、屏幕占用);不给就不看屏幕、不占屏幕。
    ///   - loadsToolsOnDemand: 现用模型的接口支不支持中途加载工具;支持时只有常驻的那些放在请求开头(ADR-0026 第 23 节)。
    ///   - backgroundScripts: 每一轮的后台命令登记处。
    public init(
        profile: AgentProfile = .main,
        model: any LanguageModel,
        tools: any ToolExecuting,
        status: any StatusPresenting,
        sound: any FeedbackSounding = NoopSoundFeedback(),
        tts: any SpeechSynthesizing = NoopSpeechSynthesizer(),
        sessions: AgentSessions = AgentSessions(),
        modelName: @autoclosure @escaping @Sendable () -> String? = nil,
        feed: ChatFeed? = nil,
        context: (any RuntimeContextProviding)? = nil,
        memoryCatalog: (any RuntimeContextProviding)? = nil,
        skillCatalog: (any RuntimeContextProviding)? = nil,
        compactor: any Compacting = NoCompaction(),
        maxSteps: Int? = nil,
        retryPolicy: RetryPolicy = RetryPolicy(),
        skillText: @escaping @Sendable ([String]) async -> String = { _ in "" },
        approvals: TaskCardApprover? = nil,
        permissions: PermissionState? = nil,
        mountHooks: (@Sendable (LoopEvents) async -> Void)? = nil,
        calendarEnabled: @escaping @MainActor @Sendable () -> Bool = { false },
        desktop: DesktopAccess = .none,
        loadsToolsOnDemand: @escaping @Sendable () -> Bool = { false },
        backgroundScripts: (@Sendable () -> any BackgroundScripting)? = nil
    ) {
        self.model = model
        self.profile = profile
        self.loadsToolsOnDemand = loadsToolsOnDemand
        self.tools = Self.catalog(tools, for: profile, onDemand: loadsToolsOnDemand)
        self.status = status
        self.sound = sound
        self.tts = tts
        self.sessions = sessions
        self.modelNameSource = modelName
        self.feed = feed
        self.context = context
        self.memoryCatalog = memoryCatalog
        self.skillCatalog = skillCatalog
        self.skillText = skillText
        self.approvals = approvals
        self.permissions = permissions
        self.compactor = compactor
        self.maxSteps = maxSteps
        self.retryPolicy = retryPolicy
        self.mountHooks = mountHooks
        self.calendarEnabled = calendarEnabled
        self.desktop = desktop
        self.backgroundScripts = backgroundScripts
        // 注册的先后就是收到的先后(ADR-0028 第 4 节):先是运行器自己的消息列表与浮窗,然后是挂在点上的——
        // 请求尾部的状态块与记忆目录、重试策略、收尾一问、空转识别、一步多调用的规则
        registerObservations(on: events)
        if let context { TailHook("状态块", keeping: .perStep, context, on: events) }
        if let state = desktop.context {
            TailHook("屏幕状态块", keeping: .perStep,
                     ScreenStateContext(inner: state, screen: { [weak self] in self?.turnScreen }), on: events)
        }
        if let memoryCatalog { TailHook("记忆目录", keeping: .steady, memoryCatalog, on: events) }
        // 重试策略(ADR-0026 4.1)与收尾一问(第 6 节)。排在空转识别与调用规则之前:注册的先后就是收到的先后,
        // 空转识别先拦下同参数重复的调用,调用规则照着前面定下的走
        ModelRetryHook(policy: retryPolicy,
                       report: { [weak self] attempt in await self?.reportRetry(attempt) },
                       on: events)
        WrapUpPrompt(on: events)
        SpinDetection(events)
        CallRule(events)
    }

    // MARK: - 收输入

    /// 一条输入到了:收下 = 往日志追加一条收件口的改动(当场可见、照常落盘);有运行在跑就等它读,否则开新的一次运行。
    /// 同一 id 只收一次(hub 重投不会叫醒两轮):重复的、没接上对话的返回 false
    @discardableResult
    public func receive(_ input: MainAgentInput) -> Bool {
        // 收下了才记「见过」:没收下的(建不出会话、写不进收件口)不留记号,之后重投还收得进
        guard !hasReceived(input.id), let (session, inbox) = current() else { return false }
        // 存图失败在 `content` 里面接住:放到下面这个 catch 里,磁盘满就成了「这条输入没收下」
        let content = Self.content(of: input) { try sessions.images.put($0, session: session.id, name: $1) }
        do {
            try inbox.append(input.target, UserMessage(id: input.id, content: content, source: .user))
        } catch {
            DebugLog.write("主 Agent 收不下输入 \(input.id):\(error)")
            feed?.addNotice("这条输入没收下:\(error.localizedDescription)")
            return false
        }
        noticePictures(of: input, in: content)
        _ = remember(input.id)
        queued[input.id] = input
        if input.source.isPerson {
            waitingPersonInputIDs.insert(input.id)
            refreshAnsweringPerson()
            // 卡挂着时来的话不替他答:攒在插队格,等他在卡上点了允许或拒绝之后读(2026-12-30 用户定,ADR-0060:卡只能按掉)
        }
        startRun(session: session, inbox: inbox)
        return true
    }

    /// 插队格里有没有还没读的用户的话(系统插话不算):有就不弹放行卡、不挂问卡。不能看 `waitingPersonInputIDs`——
    /// 没读就挪进排队格的话还在那个集合里,这一轮读不到它,会一问就撤、反复打转。
    /// 公开:问用户的工具(组装根建的)挂卡之前也问它(ADR-0063)
    public var hasUnreadUserWords: Bool {
        ((try? inbox?.nextStep) ?? []).contains { !$0.id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) }
    }

    /// 收下的都落盘了。事件输入回 hub 之前等它(ADR-0033 第 11.4 节:落了盘才算收下,不做重投)
    public func flush() async {
        guard let session else { return }
        do {
            try await sessions.store.flush(session)
        } catch {
            // 输入已在内存里的日志与收件口里,这一趟照常处理;只是这之后进程退出,重启接不回它
            DebugLog.write("主 Agent 收下的输入没能落盘:\(error)")
        }
    }

    /// 记下收过的 id;已收过返回 false。按序号修剪:只留最近 `receivedIDLimit` 个序号以内的(hub 的重投不会隔那么远)
    func remember(_ id: String) -> Bool {
        guard receivedIDs.insert(id).inserted else { return false }
        if let seq = Self.seq(of: id), receivedIDs.count > Self.receivedIDLimit * 2 {
            receivedIDs = receivedIDs.filter { Self.seq(of: $0).map { $0 > seq - Self.receivedIDLimit } ?? true }
        }
        return true
    }

    static let receivedIDLimit = 1_000

    /// 这条输入是不是已经在收件口里(本进程收下的,或重启前留下、接上对话时从日志认回来的)
    public func hasReceived(_ id: String) -> Bool {
        receivedIDs.contains(id)
    }

    /// 收件口两格里还没读的输入 id(重启后接着处理的那些;消息 id 就是事件 id)
    public var pendingInputIDs: [String] {
        guard let inbox else { return [] }
        return (((try? inbox.nextTurn) ?? []) + ((try? inbox.nextStep) ?? [])).map(\.id)
    }

    /// 上次进程留下的、却从没进过收件口的事件(用户的话、Webhook、定时):不自动处理,消息列表上补一行「未处理」
    public func showUnprocessed(_ input: MainAgentInput, recordedAt: TimeInterval) {
        feed?.addUnprocessedInput(text: input.display, source: input.source, recordedAt: recordedAt,
                                  attachments: input.attachments.map(\.attachment))
    }

    /// 输入 id(`event:<序号>`)里的序号(主 Agent 的节点适配器算重放起点也用它)
    public static func seq(of id: String) -> Int? {
        id.hasPrefix("event:") ? Int(id.dropFirst("event:".count)) : nil
    }

    /// 手动停止(Esc / 点按热键,ADR-0024 4.4 第 7 条):当场作废两格里没读的、取消这次运行,在途的手动压缩也取消;
    /// 在跑的任务不受影响。之后来的话开新的一轮,不落进要作废的格子
    public func stop() {
        stopPreparing()
        if let inbox {
            let discarded = ((try? inbox.nextStep) ?? []) + ((try? inbox.nextTurn) ?? [])
            do {
                try inbox.clear()
            } catch {
                DebugLog.write("停止:收件口的两格没清掉:\(error)")
            }
            if !discarded.isEmpty { settleDiscarded(discarded.map(\.id)) }
        }
        feed?.turnStopping()
        active?.task?.cancel()
        compactWork?.cancel() // 在途的手动压缩一并取消(摘要请求随之取消,日志不动)
    }

    /// 等运行链上的事全部做完(测试与退出前用)
    public func settle() async {
        while let current = chainTail { await current.value; if chainTail == current { break } }
    }

    /// 系统给在跑的这一轮插一句话(MCP 出了问题这类事实,ADR-0018):放进插队格,下一个步边界读到,
    /// 入账成 user 条目(写法见 `MainAgentInput.systemNotice`)。空闲或放不进返回 false——空闲时不补:
    /// 下一轮开工准备会再遇一次、再捎一次
    @discardableResult
    public func steer(title: String, text: String) -> Bool {
        guard active != nil, let inbox else { return false }
        do {
            try inbox.append(.nextStep, UserMessage(
                id: "\(MainAgentInput.systemNoticeIDPrefix)\(UUID().uuidString.prefix(8))",
                content: [.text(TextBlock(text: MainAgentInput.systemNotice(title: title, text: text)))], source: .user))
            return true
        } catch {
            DebugLog.write("系统插话没放进主 Agent 的插队格:\(error)")
            return false
        }
    }

    /// 当前这场对话与收件口;还没有就新建一场
    private func current() -> (SessionLog, SessionCore.AgentInbox)? {
        if let session, let inbox { return (session, inbox) }
        guard let session = try? sessions.create(kind: AgentSessions.dialogueKind, model: modelName) else { return nil }
        adopt(session, backfill: .startup)
        return (session, inbox!)
    }

    /// 没读就被作废的输入:显示缓存里拿掉、不算在等的人的话里、产出句柄放掉
    private func settleDiscarded(_ ids: [String]) {
        for id in ids {
            queued[id] = nil
            waitingPersonInputIDs.remove(id)
        }
        refreshAnsweringPerson()
        onInputsSettled?(ids)
    }

    /// 没有运行在跑就开一次(输入已经在收件口里)
    func startRun(session: SessionLog, inbox: SessionCore.AgentInbox) {
        guard active == nil else { return }
        let run = Run()
        active = run
        startedRunCount += 1
        onRunningChanged?(true)
        run.task = enqueue { [weak self] in await self?.serve(run, session: session, inbox: inbox) }
    }

    /// 排进运行链:等前一件做完再做
    @discardableResult
    func enqueue<T: Sendable>(_ body: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = chainTail
        let work = Task { @MainActor in
            await previous?.value
            return await body()
        }
        let link = Task { @MainActor in _ = await work.value }
        chainTail = link
        Task { @MainActor [weak self] in
            await link.value
            if self?.chainTail == link { self?.chainTail = nil }
        }
        return work
    }

    // MARK: - 一次运行

    /// 开场那一轮 → 收件口里逐条各开一轮 → 没有排队的了就收尾。这一场对话换了(重新开始、切回旧对话)也收尾
    private func serve(_ run: Run, session: SessionLog, inbox: SessionCore.AgentInbox) async {
        while !Task.isCancelled, self.session === session {
            let opening: [UserMessage]
            do {
                opening = try inbox.claim(.nextTurn, turn: AgentLoop.nextTurn(in: session))
            } catch {
                DebugLog.write("主 Agent 的收件口读不走,这次运行停下:\(error)")
                feed?.addNotice("输入读不进来,先停下了:\(error.localizedDescription)")
                run.stalled = true
                break
            }
            guard !opening.isEmpty else { break }
            // 这一轮真要开了才挂(收件口已空、只来收尾的那一圈不连 server):别的来源的挂钩排在内建之后;
            // 规则表换了版就摘掉重挂(ADR-0028 第 12 节)
            await mountHooks?(events)
            beginTurn(opening)
            await runTurn(session, inbox: inbox, opening: opening)
            // 这一轮里落下的检查点与压缩失败都不改消息列表的视图(检查点那条不改样子,失败不出行),
            // 列表不一定为它们刷新:每轮做完自己处理一次
            settleCompactionEvents()
        }
        if let afterLastTurn { await afterLastTurn() }
        retire(run)
    }

    /// 这次运行不再占位。收件口里又排上了(最后一轮做完之后来的输入):接着开新的一次运行
    private func retire(_ run: Run) {
        guard active === run else { return }
        active = nil
        onRunningChanged?(false)
        if !run.stalled, let session, let inbox, hasQueued(inbox) { startRun(session: session, inbox: inbox) }
    }

    /// 收件口里还有没有要处理的:排队格里有;或者没有运行在跑、插队格里还留着没读的(回复落定之后才到的插话、
    /// 重启前留下的插话——没有步边界会读到它们),挪到排队格末尾,各开新一轮
    func hasQueued(_ inbox: SessionCore.AgentInbox) -> Bool {
        if (try? inbox.nextTurn.isEmpty) == false { return true }
        return moveSteersToQueue(inbox)
    }

    /// 开一轮:定这一轮念不念、记下开头的输入(用户的话收下时已经上屏,这里不去标记——标记按收件口算)。
    /// 读走的消息在显示缓存里没有对应的输入(重启前留下的、别的路径放进来的)时,按它的写法认
    private func beginTurn(_ messages: [UserMessage]) {
        let inputs = messages.map { queued.removeValue(forKey: $0.id) ?? Self.fallbackInput($0) }
        feed?.turnBegan()
        turnSpeaks = inputs.contains { $0.speaks }
        turnTyped = inputs.contains { $0.source == .text }
        turnStartedHere = inputs.contains(where: Self.startedHere)
        turnAsked = inputs.last?.display ?? ""
        for input in inputs { waitingPersonInputIDs.remove(input.id) }
        turnAnswersPerson = inputs.contains { $0.source.isPerson }
        refreshAnsweringPerson()
        turnInputIDs = inputs.map(\.id)
        turnUserInputs = []
        turnRoots = []
        for input in inputs { rememberRoot(of: input) }
        turnOpeners = Dictionary(inputs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        currentInputID = inputs.last { !$0.id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) }?.id
        streamedText = ""
        turnSaidSomething = false
        turnMaySkipReply = inputs.filter { !$0.id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) }
            .reduce(nil) { SilentReply.allowed($0, reading: $1.text) }
        refreshTypedTurn(isRunning: true)
    }

    /// 每一轮收尾叫一次(ADR-0061):这一轮读了什么、根是什么、怎么收的尾、最终回复。可以有几个,按登记先后叫,登记了就不摘。
    /// 在 `onInputsSettled` 之后、下一轮开始之前调
    public func onTurnEnded(_ observer: @escaping @MainActor (MainTurnEnd) -> Void) {
        turnEndObservers.append(observer)
    }

    private func runTurn(_ session: SessionLog, inbox: SessionCore.AgentInbox, opening: [UserMessage]) async {
        // 这一轮用开工时那一刻的配置与工具目录(ADR-0037 第 8 条)。工具目录到开工才定得下来:挂了 MCP 的,这时按需拉起
        // server、取工具清单(ADR-0018 第 2 条);之后的执行器链照这份建,这一轮中途不换
        let profile = self.profile
        let tools = self.tools
        await tools.prepare()
        turnToasts = Dictionary(tools.specs.compactMap { spec in spec.toast.map { (spec.name, $0) } },
                                uniquingKeysWith: { first, _ in first })
        let parts = await systemPrompt(for: profile, tools: tools)
        let screen = await beginScreen(for: profile)
        defer { endScreen(screen) }
        // 这一批输入带着指向(ADR-0051):开轮就叫醒按需观察——第一条请求就带着「用户指了」的元素,
        // 不占屏幕(真正动手时照旧在第一次动屏幕的工具上占)
        if turnOpeners.values.contains(where: \.pointed) { await screen.requestObservation() }
        let loop = AgentLoop(model: model,
                             tools: executorChain(for: profile, tools: tools, screen: screen, session: session),
                             sensors: sensors(for: profile, screen: screen), systemParts: parts, maxSteps: maxSteps, inbox: inbox,
                             compactor: compactor, modelName: modelName, checkpointPolicy: sessions.checkpointPolicy,
                             images: sessions.images, events: events, persistedText: sessions.redacted)
        let ending: ChatFeed.Ending
        let reason: String?
        // 没出错时最终回复的那句(ADR-0061 报给组装根;出错时用原因)
        var finalReply: String?
        var announced = false
        do {
            // 这一轮开头的输入由循环入账(ADR-0028 第 1 节第 11 条)
            let outcome = try await scoped(profile) {
                try await loop.run(session, opening: opening.map {
                    OpeningInput(id: $0.id, content: $0.content)
                })
            }
            // 结局映射(ADR-0026 4.2):输出被截断也算一个结局(消息列表的提示在 ChatFeed.endTurn);
            // 消息列表的「未处理」标记见下面的 catch 分支——只有按出错收尾的一轮才标
            ending = outcome.truncated ? .truncated : outcome.hitStepLimit ? .stepLimit : outcome.stuck ? .stuck : .done
            reason = nil
            finalReply = Self.spokenText(for: outcome)
            endScreen(screen) // 念回复的时间不占屏幕
            await conclude(outcome)
            announced = turnSpeaks
        } catch let aborted as LoopAborted where aborted.underlying is GateDenied {
            // 放行被拒或等过时限(ADR-0037 第 7 条):这一轮停,与干活 Agent「拒绝就是任务失败」同口径。
            // 是用户自己拒的,读进账的话不标「未处理」
            ending = .denied
            reason = approvals?.takeTimedOut(taskID: profile.id) == true
                ? "等 \(approvals?.timeoutDescription ?? "")无人放行,按拒绝收尾" : "放行被拒"
        } catch let aborted as LoopAborted {
            if aborted.underlying is CancellationError {
                // 等放行时被停:超时的记号也取走,不留给之后某一轮(放行卡到点与停止撞在同一瞬间时会留下;
                // 主 Agent 的 id 不变,留下的记号会在以后某次拒绝时被错当成超时)。与干活 Agent 同一个防护
                _ = approvals?.takeTimedOut(taskID: profile.id)
                ending = .interrupted
                reason = aborted.reason
            } else {
                // 一轮没回上(ADR-0026 4.4):这一轮读进账的用户的话标「未处理」,与被停止作废的是同一个标记,
                // 不自动重跑,由用户重说;手动停止不在此列(上面的打断分支)
                feed?.markInputsUnprocessed(turnUserInputs.map(\.inputID))
                reason = "大脑出错:\(aborted.underlying.localizedDescription)"
                if turnSpeaks {
                    present(.error(reason ?? ""))
                    sound.playError()
                    present(.idle)
                    announced = true
                }
                ending = .failed
            }
        } catch {
            // 这一轮不是按放行被拒收尾的:超时的记号同样取走,不留给之后某一轮
            _ = approvals?.takeTimedOut(taskID: profile.id)
            feed?.markInputsUnprocessed(turnUserInputs.map(\.inputID))
            reason = error.localizedDescription
            ending = .failed
        }
        if isOnPanel { present(.idle) }
        refreshTypedTurn(isRunning: false)
        // 打字的那一轮出错写在对话窗口里、不上浮窗:只让读屏念一次。语音的那一轮上面已经上了浮窗,由浮窗念;
        // 对话窗口不在最前的,由系统通知告诉用户(RunNotice)
        if ending == .failed, turnTyped, !turnSpeaks, isChatInFront(), let reason { status.announceError(reason) }
        // 到步数上限、原地打转提前收口:两格不清,插队格里没读的挪到排队格末尾,各开新一轮(4.4 第 8 条)
        if ending == .stepLimit || ending == .stuck { moveSteersToQueue(inbox) }
        feed?.endTurn(ending, reason: reason)
        let turnEnd = MainTurnEnd(inputs: turnInputIDs, roots: turnRoots, answeredPerson: turnAnswersPerson,
                                  ending: ending, reason: reason, reply: finalReply ?? reason ?? "",
                                  announced: announced, asked: turnAsked,
                                  quiet: ending == .done && turnMaySkipReply == true && !turnSaidSomething
                                      && SilentReply.isMarker(finalReply ?? ""))
        turnAnswersPerson = false
        refreshAnsweringPerson()
        onInputsSettled?(turnInputIDs)
        turnEndObservers.forEach { $0(turnEnd) }
        turnInputIDs = []
    }

    /// 插队格里没读的挪到排队格末尾:两条改动(先带作废标记从插队格删,再插到排队格尾)。消息列表按消息 id 认行,不移位。
    /// 交回有没有挪
    @discardableResult
    private func moveSteersToQueue(_ inbox: SessionCore.AgentInbox) -> Bool {
        guard let steers = try? inbox.nextStep, !steers.isEmpty else { return false }
        do {
            try inbox.splice(.nextStep, 0, steers.count, [])
            try inbox.splice(.nextTurn, (try inbox.nextTurn).count, 0, steers)
        } catch {
            DebugLog.write("插队格的话没挪进排队格:\(error)")
            return false
        }
        return true
    }

    // MARK: - 配置

    /// 换一份配置(重新加载,ADR-0037 第 8 条):`makeTools` 按新配置建工具目录(挂了 MCP 的在这里接上);
    /// 与现在的一样就什么都不换。在跑的这一轮握着开工时那一刻的,下一轮用新的。交回有没有换
    @discardableResult
    public func replace(_ profile: AgentProfile, makeTools: (AgentProfile) -> any ToolExecuting) -> Bool {
        guard profile != self.profile else { return false }
        self.profile = profile
        tools = Self.catalog(makeTools(profile), for: profile, onDemand: loadsToolsOnDemand)
        return true
    }

    /// 配置里写了工具名单的就只留名单里的(与干活 Agent 同一个白名单);没写 = 都给。
    /// 构造与换配置两条路都走这里——只在构造时套一次的话,重新加载后名单就散了
    /// 最外面再分出用到才加载的那些
    private static func catalog(_ tools: any ToolExecuting, for profile: AgentProfile,
                                onDemand: @escaping @Sendable () -> Bool) -> any ToolExecuting {
        OnDemandTools(inner: profile.toolNames.map { AllowlistedTools(inner: tools, names: $0) } ?? tools,
                      resident: MainAgentToolName.resident, isOn: onDemand)
    }

    /// 这一轮的系统提示词各段:配置里的那份、整篇引用的 skill、(挂了 MCP server)一段说明、(工具清单里有 load_skill)skill 目录、
    /// (设置里打开了读日历)一段日程的说明、(工具清单里有 ask_user)一段问用户的说明(ADR-0063)。后几段各自跟着配置与设置走,
    /// 没有就是空段——不写配置时发出去的与以前逐字相同。哪段变了只追加那一段,开头不动(ADR-0026 第 22 节)
    func systemPrompt(for profile: AgentProfile, tools: any ToolExecuting) async -> [SystemPromptPart] {
        let base = WorkerPrompts.fitting(profile.systemPrompt, toolNames: tools.specs.map(\.name))
        let skills = profile.skillNames.isEmpty ? "" : await skillText(profile.skillNames)
        let mounted = profile.mcpServers.isEmpty ? "" : MainAgentPrompt.mountedNote
        let calendar = calendarEnabled() ? MainAgentPrompt.calendarNote : ""
        let loadsSkills = tools.specs.contains { $0.name == MainAgentToolName.loadSkill }
        let catalog = loadsSkills ? await skillCatalog?.render() ?? "" : ""
        let asking = tools.specs.contains { $0.name == MainAgentToolName.askUser } ? MainAgentPrompt.askingNote : ""
        return [SystemPromptPart(name: AgentLoop.systemPromptPartName, text: base),
                SystemPromptPart(name: "引用的 skill", text: skills),
                SystemPromptPart(name: "MCP 说明", text: mounted),
                SystemPromptPart(name: "skill 目录", text: catalog),
                SystemPromptPart(name: "日程说明", text: calendar),
                SystemPromptPart(name: "问用户说明", text: asking),
                // 放最后:挂上或断开 MCP、插件时只追加这一段
                SystemPromptPart(name: "工具目录", text: ToolLoading.catalog(of: tools.specs))]
    }

    // MARK: - 界面态

    /// 往事件实例上注册运行器自己关心的播报(ADR-0028)。消息列表 / 状态浮窗:哪些轮上浮窗见 MainAgentRunner+Panel
    private func registerObservations(on events: LoopEvents) {
        events.on("主 Agent 运行器") { [weak self] (event: InputDidArrive) -> AddedEntries in
            await self?.inputRecorded(event)
            return .noOpinion
        }
        events.on("主 Agent 运行器") { [weak self] (_: Thinking) in await self?.thought() }
        events.on("主 Agent 运行器") { [weak self] (event: TextDelta) in await self?.streamed(event) }
        events.on("主 Agent 运行器") { [weak self] (event: Executing) in await self?.executing(event) }
    }

    /// 接上了才挂:没有插件这一路时步边界上不多一个挂钩
    private func mountStepNotes() {
        events.on(PluginRosterNote.hook) { [weak self] (event: StepBoundary) -> StepDecision in
            guard !event.last, let notes = await self?.stepNotes else { return .noOpinion }
            let roster = await self?.rosterEntries() ?? []
            return StepDecision(added: AddedEntries(roster + (await notes())))
        }
    }

    private func rosterEntries() async -> [String] {
        guard let session, let note = await pluginRoster?() else { return [] }
        return note.addition(to: session).map { [$0] } ?? []
    }

    /// 一条用户的话入账了(开头的与步边界上读进的插队都走这里,ADR-0028):记下当前输入、这一轮读了谁的话
    /// (改长期记忆时要有它、据此定出处,ADR-0024 4.9 第 2 条)。序号与 id 都认循环报的,运行器不自己数
    private func inputRecorded(_ event: InputDidArrive) async {
        guard let id = event.id else { return }
        if !id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) {
            turnMaySkipReply = SilentReply.allowed(turnMaySkipReply, reading: event.text)
        }
        if !turnInputIDs.contains(id) { turnInputIDs.append(id) }
        let input = turnOpeners[id] ?? queued.removeValue(forKey: id)
        if let input {
            rememberRoot(of: input)
            if input.source.isPerson {
                turnUserInputs.append(TurnUserInput(ledgerSeq: event.seq, inputID: id, said: input.display))
                turnAsked = input.display
            }
            if Self.startedHere(input) { turnStartedHere = true }
        }
        if input?.speaks == true { turnSpeaks = true }
        refreshTypedTurn(isRunning: true)
        if input?.source == .text { turnTyped = true }
        if input?.source.isPerson == true { turnAnswersPerson = true }
        // 派活、捎话用当前输入的产出句柄:系统插话没有句柄,沿用这一轮原来的
        if !id.hasPrefix(MainAgentInput.systemNoticeIDPrefix) { currentInputID = id }
        // 轮中插进来的话带着指向(ADR-0051):当场叫醒——开轮那批不带、这一批带时补上;
        // 开头那批的叫醒已在 runTurn 做过,这里对它只是空操作
        if input?.pointed == true { await turnScreen?.requestObservation() }
        waitingPersonInputIDs.remove(id)
        refreshAnsweringPerson()
    }

    /// 这一轮读进账的一条输入的根记下(去重;ADR-0061)
    private func rememberRoot(of input: MainAgentInput) {
        if let root = input.root, !turnRoots.contains(root) { turnRoots.append(root) }
    }

    private func thought() {
        feed?.handle(Thinking(step: 0)) // 消息列表只认「开新草稿位」,不看步数
        if !streamedText.isEmpty, !SilentReply.isMarker(streamedText) { turnSaidSomething = true }
        streamedText = ""
        present(.thinking(detail: ""))
    }

    private func streamed(_ event: TextDelta) {
        feed?.handle(event)
        streamedText += event.text
        guard turnSpeaks else { return }
        showDraft(streamedText)
    }

    private func executing(_ event: Executing) {
        // 声明了 toast 的工具:浮窗出一句,不看这一轮念不念(用户没看着对话窗口时也要知道 Vela 在做什么,ADR-0062)
        if let written = turnToasts[event.call.name] {
            status.inform(ToolSpec.toastText(written, for: event.call))
        }
        // 还是思考中的样子,只换那一行:动作名与说明,和消息列表、任务卡同一套
        let doing = [ToolActivity.action(of: ToolActivity.name(of: event.call)), ToolActivity.line(ToolActivity.detail(of: event.call))]
            .filter { !$0.isEmpty }.joined(separator: " ")
        present(.thinking(detail: doing.count > 80 ? doing.prefix(79) + "…" : doing))
    }

    /// 重试期间浮窗写明第几次重试(ADR-0026 4.1);上不上浮窗与这一轮别的状态同一条规矩。
    /// 重试期间消息列表照常显示思考中:循环重发时会再发「思考中」,这里的话自然被换掉;重试用尽按出错收尾
    private func reportRetry(_ attempt: Int) {
        present(.thinking(detail: ModelRetryHook.panelText(attempt: attempt)))
    }

    private func conclude(_ outcome: LoopOutcome) async {
        guard turnSpeaks else { return }
        let say = Self.spokenText(for: outcome)
        if outcome.lastToolOK { sound.playSuccess() } else { sound.playError() }
        present(.speaking(text: say))
        await tts.speak(say.replacingOccurrences(of: "\n", with: "。"))
        present(.idle)
    }

    /// 问卡挂出来了(ADR-0063):语音开的轮把问句念一次——人不在屏幕前也听得到。浮窗上一直是那张卡,不换成「播报中」(ADR-0070)。
    /// 组装根把问人中心的挂出接到这里。不等念完:卡已经在了,用户随时能答
    public func questionAsked(_ card: QuestionCenter.Pending) {
        guard turnSpeaks else { return }
        Task { @MainActor in
            await tts.speak(card.asking.question.replacingOccurrences(of: "\n", with: "。"))
        }
    }

    /// 念出来 / 显示出来的那句话(ADR-0026 第 6 节):到墙与原地打转收了尾的(finalText 非空)就念收尾,
    /// 为空退回原来的文字;输出被截断的念已写的文字,没写出什么就说明被截断
    static func spokenText(for outcome: LoopOutcome) -> String {
        if outcome.finalText.isEmpty {
            if outcome.truncated { return "输出被截断,先停下了" }
            if outcome.hitStepLimit { return "已执行 \(outcome.lastStep) 步,还没做完" }
            if outcome.stuck { return "原地打转,先停下了" }
            return "完成"
        }
        return outcome.finalText
    }

    /// 这一轮在回应用户的话,或还有收下了、没轮到的用户的话
    func refreshAnsweringPerson() {
        let answering = turnAnswersPerson || !waitingPersonInputIDs.isEmpty
            || preparing.values.contains { !$0.stopped }
        guard isAnsweringPerson != answering else { return }
        isAnsweringPerson = answering
        onAnsweringPersonChanged?(answering)
    }

    /// 收件口里有、却不在显示缓存里的(重启前留下的、别的路径放进来的):认得标签按标签;认不出的按资料(不当成用户的话)。
    /// 人的话要能从正文里取出原话(「用户说:「…」」)才算用户的话,取不出的同样按资料——改长期记忆只认原话
    static func fallbackInput(_ message: UserMessage) -> MainAgentInput {
        let text = SessionRequestAssembly.text(of: message.content)
        let unknown = MainAgentInput(id: message.id, text: text, display: "资料(来源不明)", source: .webhook, speaks: false)
        guard let label = EventInputLabel.parse(text) else { return unknown }
        guard label.source.isPerson else {
            return MainAgentInput(id: message.id, text: text, display: label.title, source: label.source, speaks: false)
        }
        guard let said = ChatFeed.said(in: label.body) else { return unknown }
        return MainAgentInput(id: message.id, text: text, display: said, source: label.source, speaks: false)
    }

    /// 尾部 80 字的流式思考;被截的前面补省略号
    private func showDraft(_ text: String) {
        let tail = text.suffix(80)
        present(.thinking(detail: text.count > 80 ? "…\(tail)" : String(tail)))
    }
}
