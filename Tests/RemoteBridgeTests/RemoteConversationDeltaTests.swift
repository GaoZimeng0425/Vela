import Foundation
import RemoteBridge
import RemoteBridgeProto
import Testing

/// 对话流的增量算法(纯函数,RemoteConversationDelta):行增删改、共有行换序改发整份、草稿接字与重设、
/// 三项开关变了才发、代变了收尾、固定次序(落定回复先 draft_reset 再 added)
@Suite("Remote conversation delta", .timeLimit(.minutes(1)))
struct RemoteConversationDeltaTests {

    // MARK: - 造件

    /// 一行:给行号与种类(proto 值),分组缺省 LOOSE
    private static func row(_ id: Int64, user text: String = "问",
                            source: Vela_Remote_V1_Source = .text,
                            placement: Vela_Remote_V1_RowPlacement = .loose,
                            turnID: Int64 = 0, segmentID: Int64 = 0) -> Vela_Remote_V1_Row {
        .with {
            $0.id = id
            $0.user.text = text
            $0.user.source = source
            $0.grouping.placement = placement
            $0.grouping.turnID = turnID
            $0.grouping.segmentID = segmentID
        }
    }

    private static func tool(_ id: Int64, name: String, summary: String = "查一查",
                             turnID: Int64, segmentID: Int64,
                             group: Vela_Remote_V1_ToolGroup? = nil) -> Vela_Remote_V1_Row {
        .with {
            $0.id = id
            $0.tool.callID = "c\(id)"
            $0.tool.name = name
            $0.tool.summary = summary
            $0.tool.status = .ok
            $0.grouping.placement = .process
            $0.grouping.turnID = turnID
            $0.grouping.segmentID = segmentID
            if let group { $0.grouping.toolGroup = group }
        }
    }

    private static func generation(_ conversation: String = "s-1", boot: String = "boot-1") -> Vela_Remote_V1_Generation {
        .with { $0.conversationID = conversation; $0.bootID = boot }
    }

    private static func conversation(rows: [Vela_Remote_V1_Row], blockStarts: Set<Int64> = [],
                                     draft: Vela_Remote_V1_Draft? = nil, running: Bool = false,
                                     generation: Vela_Remote_V1_Generation? = nil,
                                     mode: Vela_Remote_V1_PermissionMode = .standard,
                                     effort: Vela_Remote_V1_Effort = .low) -> RemoteConversation {
        RemoteConversation(
            rows: rows, blockStarts: blockStarts, draft: draft, running: running,
            generation: generation ?? Self.generation(), permissionMode: mode, effort: effort)
    }

    private static func ledger(_ conversation: RemoteConversation) -> RemoteConversationLedger {
        RemoteConversationLedger(
            rows: conversation.rows, draft: conversation.draft, running: conversation.running,
            permissionMode: conversation.permissionMode, effort: conversation.effort,
            generation: conversation.generation)
    }

    /// 对一次:账从这份整份起
    private static func delta(from base: RemoteConversation, to next: RemoteConversation) -> RemoteConversationDelta.Outcome {
        RemoteConversationDelta.delta(from: ledger(base), to: next)
    }

    // MARK: - 行

    @Test("新行接在末尾:added 带 after_id = 完整列表里的前一行")
    func appendedRow() {
        let base = Self.conversation(rows: [Self.row(1), Self.row(2, user: "再问")])
        let next = Self.conversation(rows: [Self.row(1), Self.row(2, user: "再问"), Self.row(3, user: "第三句")])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        #expect(events.count == 1)
        guard case .added(let add) = events[0].kind else { Issue.record("应是 added"); return }
        #expect(add.row.id == 3 && add.afterID == 2)
    }

    @Test("压缩分隔行插在中间:added 的 after_id 指向前一行")
    func insertedRow() {
        let base = Self.conversation(rows: [Self.row(1), Self.row(2), Self.row(3)])
        let divider = Self.row(4, user: "以上内容已压缩成摘要")
        let next = Self.conversation(rows: [Self.row(1), Self.row(2), divider, Self.row(3)])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        guard case .added(let add) = events.first?.kind else { Issue.record("应是 added"); return }
        #expect(add.row.id == 4 && add.afterID == 2)
    }

    @Test("账里只有快照页时,页之前(手机没翻到)的行不发 added:手机按契约会忽略,翻页时带回")
    func rowsBeforeTheOldestKnownAreNotAnnounced() {
        // 首份快照只带了末尾 50–52;更早的 1、2 不在账里,手机也没有
        let base = Self.conversation(rows: [Self.row(50), Self.row(51), Self.row(52)])
        let next = Self.conversation(rows: [Self.row(1), Self.row(2), Self.row(50), Self.row(51), Self.row(52), Self.row(53)])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        let kinds = events.map(\.kind)
        guard kinds.count == 1, case .added(let add) = kinds[0] else {
            Issue.record("只应有一条 added(53),实际:\(kinds)"); return
        }
        #expect(add.row == Self.row(53) && add.afterID == 52)
    }

    @Test("账是空的(空列表上开的流):没有可比的最老一行,新行照发")
    func rowsAreAnnouncedWhenTheLedgerIsEmpty() {
        let base = Self.conversation(rows: [])
        let next = Self.conversation(rows: [Self.row(1), Self.row(2)])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        let kinds = events.map(\.kind)
        guard kinds.count == 2, case .added(let first) = kinds[0], case .added(let second) = kinds[1] else {
            Issue.record("应有两条 added(1、2),实际:\(kinds)"); return
        }
        #expect(first.row == Self.row(1) && first.hasAfterID == false)
        #expect(second.row == Self.row(2) && second.afterID == 1)
    }

    @Test("改一条:内容与分组变了都按整行替换(updated)")
    func changedRow() {
        let base = Self.conversation(rows: [Self.row(1), Self.row(2, user: "问")])
        let next = Self.conversation(rows: [Self.row(1), Self.row(2, user: "问了")])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        guard case .updated(let row) = events.first?.kind else { Issue.record("应是 updated"); return }
        #expect(row.id == 2 && row.user.text == "问了")
    }

    @Test("删一条:removed 带行号;手里没有的不发")
    func removedRow() {
        let base = Self.conversation(rows: [Self.row(1), Self.row(2), Self.row(3)])
        let next = Self.conversation(rows: [Self.row(1), Self.row(3)])
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        #expect(events.map(\.kind) == [.removed(2)])
    }

    @Test("共有行相对顺序变了:改发整份(replace),不拿插入与删除拼")
    func reorderedSharedRowsResendSnapshot() {
        let base = Self.conversation(rows: [Self.row(1), Self.row(2), Self.row(3)])
        // 2 挪到 1 前面(本地行插进日志行之间又换位,不该发生,发生了就整份替换)
        let next = Self.conversation(rows: [Self.row(2), Self.row(1), Self.row(3)])
        guard case .replace(let snapshot) = Self.delta(from: base, to: next) else {
            Issue.record("应是 replace"); return
        }
        #expect(snapshot.rows.map(\.id) == [2, 1, 3])
        #expect(!snapshot.more)
    }

    // MARK: - 草稿

    @Test("草稿接字:同一段且新文本以旧文本为前缀 → draft_delta 接多出来的那截")
    func draftAppends() {
        let base = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你" })
        let next = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你好" })
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        #expect(events.map(\.kind) == [.draftDelta(.with { $0.id = -5; $0.text = "好" })])
    }

    @Test("草稿重设:换了编号、往回缩了 → draft_reset 带新的一段;一个字没多不发")
    func draftResets() {
        let base = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你好" })
        // 换编号
        let renumbered = Self.conversation(rows: [], draft: .with { $0.id = -6; $0.text = "你好" })
        guard case .events(let events) = Self.delta(from: base, to: renumbered),
              case .draftReset(let reset) = events[0].kind else {
            Issue.record("换编号应是 draft_reset"); return
        }
        #expect(reset.hasDraft && reset.draft.id == -6)
        // 往回缩
        let shrunk = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你" })
        guard case .events(let events) = Self.delta(from: base, to: shrunk),
              case .draftReset(let reset) = events[0].kind else {
            Issue.record("往回缩应是 draft_reset"); return
        }
        #expect(reset.hasDraft && reset.draft.text == "你")
        // 原样不动:一个字没多,不发
        let same = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你好" })
        guard case .events(let events) = Self.delta(from: base, to: same) else {
            Issue.record("应是 events"); return
        }
        #expect(events.isEmpty)
    }

    @Test("草稿撤了:draft_reset 不带草稿(缺省 = 撤了)")
    func draftWithdrawn() {
        let base = Self.conversation(rows: [], draft: .with { $0.id = -5; $0.text = "你好" })
        let next = Self.conversation(rows: [])
        guard case .events(let events) = Self.delta(from: base, to: next),
              case .draftReset(let reset) = events[0].kind else {
            Issue.record("应是 draft_reset"); return
        }
        #expect(reset.hasDraft == false)
    }

    // MARK: - 三项开关与代

    @Test("running、permission_mode、effort 变了才发,各一条")
    func switchesChange() {
        let base = Self.conversation(rows: [])
        let next = Self.conversation(rows: [], running: true, mode: .autoApprove, effort: .high)
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        #expect(events.map(\.kind) == [.running(true), .permissionMode(.autoApprove), .effort(.high)])
        // 没变的不发
        guard case .events(let again) = Self.delta(from: next, to: next) else {
            Issue.record("应是 events"); return
        }
        #expect(again.isEmpty)
    }

    @Test("代变了结束流(conversation_switched);从没接上到接上也是")
    func generationChangeEndsStream() {
        let base = Self.conversation(rows: [], generation: Self.generation(""))
        let switched = Self.conversation(rows: [], generation: Self.generation("s-2"))
        #expect(Self.delta(from: base, to: switched) == .switched)
        #expect(Self.delta(from: switched, to: base) == .switched)
        // boot 变了(重启)同样收尾
        let rebooted = Self.conversation(rows: [], generation: Self.generation(boot: "boot-2"))
        #expect(Self.delta(from: base, to: rebooted) == .switched)
    }

    // MARK: - 固定次序

    @Test("落定的回复:新行到来 + 草稿清空 → 先 draft_reset 再 added")
    func landingReplyOrder() {
        let base = Self.conversation(
            rows: [Self.row(1, user: "问")],
            draft: .with { $0.id = -5; $0.text = "答" }, running: true)
        let next = Self.conversation(
            rows: [Self.row(1, user: "问"), Self.row(2, user: "答", placement: .shown, turnID: 1)],
            draft: nil, running: false)
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        let kinds = events.map(\.kind)
        #expect(kinds.count == 3)
        guard case .draftReset(let reset) = kinds[0], case .added = kinds[1],
              case .running(false) = kinds[2] else {
            Issue.record("次序不对:\(kinds)"); return
        }
        #expect(reset.hasDraft == false)
    }

    @Test("同一拍几样都变:按 removed → updated → 草稿 → added → running → permission_mode → effort 的固定次序")
    func fixedOrder() {
        let base = Self.conversation(
            rows: [Self.row(1), Self.row(2), Self.row(3), Self.row(4, user: "尾")],
            draft: .with { $0.id = -5; $0.text = "旧" }, running: false,
            mode: .standard, effort: .low)
        let next = Self.conversation(
            rows: [Self.row(1), Self.row(2, user: "改了"), Self.row(4, user: "尾"), Self.row(5, user: "新")],
            draft: .with { $0.id = -5; $0.text = "旧续" }, running: true,
            mode: .readOnly, effort: .max)
        guard case .events(let events) = Self.delta(from: base, to: next) else {
            Issue.record("应是 events"); return
        }
        let kinds = events.map(\.kind)
        #expect(kinds.count == 7)
        if case .removed(let id) = kinds[0] { #expect(id == 3) } else { Issue.record("第一笔应是 removed") }
        if case .updated(let row) = kinds[1] { #expect(row.id == 2) } else { Issue.record("第二笔应是 updated") }
        if case .draftDelta = kinds[2] {} else { Issue.record("第三笔应是 draft_delta") }
        if case .added(let add) = kinds[3] { #expect(add.row.id == 5) } else { Issue.record("第四笔应是 added") }
        if case .running(true) = kinds[4] {} else { Issue.record("第五笔应是 running") }
        if case .permissionMode(.readOnly) = kinds[5] {} else { Issue.record("第六笔应是 permission_mode") }
        if case .effort(.max) = kinds[6] {} else { Issue.record("第七笔应是 effort") }
    }
}
