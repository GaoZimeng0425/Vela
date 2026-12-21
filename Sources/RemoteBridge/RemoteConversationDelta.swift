import Foundation
import RemoteBridgeProto

/// 对话流的增量算法(纯函数):拿这条流「已下发」的账(``RemoteConversationLedger``)与新的整份
/// (``RemoteConversation``)对,给出这条流接下来要发什么。规则(ADR-0036 契约,conversation.proto 的 Open):
///
/// - 代变了(含从没接上对话变成接上)→ 整条流以 `conversation_switched` 收尾,客户端重开。
/// - 手里与新列表都有的行,相对顺序一变 → 改发一条整份(客户端整份替换),不拿插入与删除拼。
/// - 其余按产出先后发:删的行(`removed`)→ 改的行(`updated`,整行替换)→ 草稿(接字或重设)→
///   新行(`added`,`after_id` 是这一行在完整列表里前一行)→ 运行状态 → 权限档 → 思考强度。
///   落定的回复(新行到来 + 草稿清空)先发 `draft_reset` 再发 `added`,手机上同一句话不会既在行里又在草稿里。
/// - 草稿:编号相同且新文本以旧文本为前缀 → `draft_delta` 接多出来的那截;否则 `draft_reset`
/// - 比账里最老的一行还靠前的新行不发:手机没翻到那里,按契约会忽略,翻页时带回。账在广播之后按整份对齐,
///   所以账里会有手机没收下的行:插在快照页之前的中段行(如压缩的分隔行)不翻页就不补,翻页或整份替换时补齐。
///   (这次有草稿就带,没有就缺省 = 撤了)。
public enum RemoteConversationDelta {

    /// 对一次的结果
    public enum Outcome: Equatable, Sendable {
        /// 按序下发的事件(空 = 什么都没变)
        case events([Vela_Remote_V1_ConversationEvent])
        /// 改发整份(手里与新列表共有行的相对顺序变了)
        case replace(Vela_Remote_V1_ConversationSnapshot)
        /// 整条流收尾:换了一场对话(UNAVAILABLE,conversation_switched)
        case switched
    }

    /// 对一次:`ledger` 是这条流已下发的账,`current` 是此刻的整份
    public static func delta(from ledger: RemoteConversationLedger,
                             to current: RemoteConversation) -> Outcome {
        // 行号只在本代内有效,代一变(含从空变有值)整份替换,不拿旧行号拼
        guard ledger.generation == current.generation else { return .switched }

        let ledgerIDs = ledger.rows.map(\.id)
        let currentIDs = current.rows.map(\.id)
        let currentByID = Dictionary(current.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ledgerByID = Dictionary(ledger.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sharedInLedger = ledgerIDs.filter { currentByID[$0] != nil }

        // 手里与新列表都有的行:次序一致才好拿插入与删除拼;变了改发整份
        let sharedInCurrent = currentIDs.filter { ledgerByID[$0] != nil }
        guard sharedInCurrent == sharedInLedger else {
            return .replace(replacementSnapshot(from: current))
        }

        var removed: [Vela_Remote_V1_ConversationEvent] = []
        var updated: [Vela_Remote_V1_ConversationEvent] = []
        var added: [Vela_Remote_V1_ConversationEvent] = []
        for id in ledgerIDs where currentByID[id] == nil {
            removed.append(.with { $0.removed = id })
        }
        // 比账里最老的一行还靠前的新行不发(账里一行都没有就没有可比的,照发):手机没翻到那里,
        // 按契约会忽略(after_id 不在手里,或插在最前而 more 为真),翻页时带回。
        // 立论:比开流那一页更早的行不会从列表里消失(日志行不删,压缩只插分隔行;会删的本地行都排在末尾),
        // 所以「账里最老的幸存行」就是那一页的第一行。哪天有删行落在那一页之前,这里的边界要重算
        let oldestIndex =
            ledger.rows.map(\.id).first(where: { currentByID[$0] != nil }).flatMap { currentIDs.firstIndex(of: $0) } ?? 0
        for (index, id) in currentIDs.enumerated() {
            if let old = ledgerByID[id] {
                if old != currentByID[id] {
                    updated.append(.with { $0.updated = currentByID[id]! })
                }
            } else if index >= oldestIndex {
                // after_id 是这一行在完整列表里前一行;插在最前(前面没有行)时缺省
                let previous = index > 0 ? currentIDs[index - 1] : nil
                added.append(.with {
                    $0.added.row = currentByID[id]!
                    if let previous { $0.added.afterID = previous }
                })
            }
        }

        var draft: [Vela_Remote_V1_ConversationEvent] = []
        switch (ledger.draft, current.draft) {
        case (.none, .none):
            break
        case (.some(let old), .some(let new)) where old.id == new.id && new.text.hasPrefix(old.text):
            // 同一段接着写:接多出来的那截(一个字没多就不发)
            let suffix = String(new.text.dropFirst(old.text.count))
            if !suffix.isEmpty { draft.append(.with { $0.draftDelta.text = suffix; $0.draftDelta.id = new.id }) }
        case (_, let new):
            // 新起一段、换了编号、往回缩了、或撤了:整段重设(不带草稿 = 撤了)
            draft.append(.with {
                if let new { $0.draftReset.draft = new } else { $0.draftReset = Vela_Remote_V1_DraftReset() }
            })
        }

        var events = removed + updated + draft + added
        if ledger.running != current.running {
            events.append(.with { $0.running = current.running })
        }
        if ledger.permissionMode != current.permissionMode {
            events.append(.with { $0.permissionMode = current.permissionMode })
        }
        if ledger.effort != current.effort {
            events.append(.with { $0.effort = current.effort })
        }
        return .events(events)
    }

    /// 改发整份:完整的可见行一次带上(不按 limit 截;更多翻页的口径以首份为准)
    static func replacementSnapshot(from current: RemoteConversation) -> Vela_Remote_V1_ConversationSnapshot {
        var snapshot = Vela_Remote_V1_ConversationSnapshot()
        fill(&snapshot, from: current)
        snapshot.rows = current.rows
        snapshot.more = false
        return snapshot
    }

    /// 快照的公共字段(代、草稿、运行状态、权限档与思考强度,连同选项表)。草稿缺省不设:
    /// message 字段带上才算有,不带 = 没有正在写的回复
    static func fill(_ snapshot: inout Vela_Remote_V1_ConversationSnapshot, from current: RemoteConversation) {
        snapshot.generation = current.generation
        if let draft = current.draft { snapshot.draft = draft }
        snapshot.running = current.running
        snapshot.permissionMode = current.permissionMode
        snapshot.effort = current.effort
        snapshot.permissionModes = current.permissionOptions
        snapshot.efforts = current.effortOptions
    }
}
