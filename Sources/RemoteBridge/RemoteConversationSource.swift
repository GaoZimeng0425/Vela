import Foundation
import RemoteBridgeProto

/// 对话服务的数据源(ADR-0036 第 3.1 节:RemoteBridge 不依赖任何 Vela 模块,具体实现由组装根适配)。
/// 给出此刻的整份(行、草稿、运行状态、权限档、思考强度、代),收发与停止;变化经 ``onChange`` 通知。
/// 变化通知已合并到下一拍:同一拍里的几次改动只叫一次;读行之前适配器自己先把轮的计时 track 好,
/// 读到的组头起跑时刻才是 track 之后的值。
@MainActor
public protocol RemoteConversationSource: AnyObject {
    /// 此刻的整份(完整可见行,旧 → 新,分组已算好;草稿单列)
    func snapshot() -> RemoteConversation

    /// 整份里有什么变了(行、草稿、运行状态、权限档、思考强度、代)时叫一次。没流打开时服务不订阅,不叫
    var onChange: (@MainActor () -> Void)? { get set }

    /// 发一句话(同对话窗口打字;来源由适配器定为「手机」)。只带附件时 `text` 为空;抛了就是没收下,附件都还在原处
    func send(text: String, attachments: [RemoteStoredAttachment]) throws

    /// 停止(同 Mac 上按 Esc;没在跑也无妨)
    func stop()
}

/// 此刻的整份对话(模块内的纯值;适配器从消息列表折出来,行的分组按 Mac 窗口同一份逻辑算好)。
/// 行是契约的 ``Vela_Remote_V1_Row``:日志行行号非负、一场对话内递增不变,本地行(提示行、「待发送」)
/// 为负,只在本代内有效
public struct RemoteConversation: Sendable, Equatable {
    /// 完整的可见行,旧 → 新;不含草稿(草稿单列,行里不会出现它)
    public var rows: [Vela_Remote_V1_Row]
    /// 每一块第一行的行号(一轮的轮首行,或一段散行的第一行):快照截取与翻页按块对齐,不把一轮切成两半。
    /// 散行也按块的首行记(窗口的 ``ChatTurns`` 把连续的散行归成一块)
    public var blockStarts: Set<Int64>
    /// 正在流式写的回复草稿(nil = 没有)
    public var draft: Vela_Remote_V1_Draft?
    /// 有一轮正在进行
    public var running: Bool
    /// 代:对话编号 + 本次启动编号。conversation_id 为空 = 还没接上对话
    public var generation: Vela_Remote_V1_Generation
    /// 当前权限档与选择器的全部选项(按 Mac 的次序)
    public var permissionMode: Vela_Remote_V1_PermissionMode
    public var permissionOptions: [Vela_Remote_V1_PermissionModeOption]
    /// 当前思考强度与全部档(按 Mac 的次序)
    public var effort: Vela_Remote_V1_Effort
    public var effortOptions: [Vela_Remote_V1_EffortOption]

    public init(
        rows: [Vela_Remote_V1_Row] = [],
        blockStarts: Set<Int64> = [],
        draft: Vela_Remote_V1_Draft? = nil,
        running: Bool = false,
        generation: Vela_Remote_V1_Generation,
        permissionMode: Vela_Remote_V1_PermissionMode = .standard,
        permissionOptions: [Vela_Remote_V1_PermissionModeOption] = [],
        effort: Vela_Remote_V1_Effort = .low,
        effortOptions: [Vela_Remote_V1_EffortOption] = []
    ) {
        self.rows = rows
        self.blockStarts = blockStarts
        self.draft = draft
        self.running = running
        self.generation = generation
        self.permissionMode = permissionMode
        self.permissionOptions = permissionOptions
        self.effort = effort
        self.effortOptions = effortOptions
    }
}

/// 一条流「已下发」的状态(多台手机各开各的):这条流手里的行(含经 History 翻出去的,旧 → 新)、
/// 草稿与运行状态、权限档、思考强度,以及这些行所属的代。增量算法拿它与新的整份对
public struct RemoteConversationLedger: Sendable, Equatable {
    /// 已下发给这条流的行,旧 → 新
    public var rows: [Vela_Remote_V1_Row]
    public var draft: Vela_Remote_V1_Draft?
    public var running: Bool
    public var permissionMode: Vela_Remote_V1_PermissionMode
    public var effort: Vela_Remote_V1_Effort
    public var generation: Vela_Remote_V1_Generation

    /// 从首份快照起账:手里只有快照带上的那些行
    public init(rows: [Vela_Remote_V1_Row], draft: Vela_Remote_V1_Draft?, running: Bool,
                permissionMode: Vela_Remote_V1_PermissionMode, effort: Vela_Remote_V1_Effort,
                generation: Vela_Remote_V1_Generation) {
        self.rows = rows
        self.draft = draft
        self.running = running
        self.permissionMode = permissionMode
        self.effort = effort
        self.generation = generation
    }

    /// 与整份对齐(改发整份之后):手里换成完整可见行
    mutating func adopt(_ conversation: RemoteConversation) {
        rows = conversation.rows
        draft = conversation.draft
        running = conversation.running
        permissionMode = conversation.permissionMode
        effort = conversation.effort
        generation = conversation.generation
    }

    /// 翻页翻出去的行记进手里(比手里的都旧,插在最前;已在手里的不重记)
    mutating func recordHistory(_ older: [Vela_Remote_V1_Row]) {
        let known = Set(rows.map(\.id))
        rows.insert(contentsOf: older.filter { !known.contains($0.id) }, at: 0)
    }
}
