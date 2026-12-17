import Foundation

// 按账复原历史请求(ADR-0024 4.8 第 9、10 条):配置按序号取、条目按请求戳里的序号清单取、
// 尾部状态块取请求戳里的原文、记忆目录取请求配置里的原文——留存记录覆盖的时间内,任何一次请求都能从账上逐字复原。

/// 复原历史请求失败的原因。
public enum RequestRestoreError: Error, Equatable, CustomStringConvertible {
    /// 序号不在账上,或指向的不是模型回复
    case replyNotFound(Int)
    /// 这条回复没有请求戳(第 3 步之前入账的)
    case stampMissing(replySeq: Int)
    /// 请求戳引用的请求配置不在账上(随旧段清理了)
    case requestMissing(requestSeq: Int)
    /// 发出的条目不在账上(随旧段清理了)
    case itemMissing(seq: Int)

    public var description: String {
        switch self {
        case .replyNotFound(let seq): "#\(seq) 不是账上的模型回复"
        case .stampMissing(let seq): "回复 #\(seq) 没有请求戳"
        case .requestMissing(let seq): "请求配置 #\(seq) 已不在账上"
        case .itemMissing(let seq): "发出的条目 #\(seq) 已不在账上"
        }
    }
}

extension Conversation {
    /// 模型投影连同序号:折叠 replace,再套观察规则(与 `compactedForModel` 同一份)。
    func modelProjection(keepingLatestObservations keep: Int = 1) -> [(seq: Int, item: ConversationItem)] {
        let view = LedgerFolding.model(entries).view
        let kept = Set(LedgerFolding.keepingLatestObservations(view.map(\.seq), items: view.map(\.item), keep: keep))
        return view.filter { kept.contains($0.seq) }.map { ($0.seq, $0.item) }
    }

    /// 模型视图里的条目序号(折叠 replace 之后、套观察规则之前,按视图顺序):压缩挑被盖的、清理判一段还有没有在用的条目,都按它。
    public var modelViewSeqs: [Int] {
        LedgerFolding.model(entries).view.map(\.seq)
    }

    /// 模型视图要用到的最小序号:视图里各条的序号,以及替换条目引用的留底记录序号,取最小;账上没有视图条目为 nil。
    /// 序号小于它的条目都不影响模型视图——`droppingEntries(before:)` 丢掉它们,折叠出的视图逐条相同。
    public var viewFloorSeq: Int? {
        let view = LedgerFolding.model(entries).view
        let summaries = view.compactMap { slot -> Int? in
            guard case .item(_, .replace(_, _, _, let summarySeq))? = entry(at: slot.seq)?.kind else { return nil }
            return summarySeq
        }
        return (view.map(\.seq) + summaries).min()
    }

    /// 只留序号不小于 `seq` 的条目(前缀丢弃;内存里只留模型视图要用的那段,账本身仍在会话记录里)。
    /// 只该丢视图下界之前的(`seq` 不大于 `viewFloorSeq`);没有视图下界时什么都不该丢。
    public func droppingEntries(before seq: Int) -> Conversation {
        assert(viewFloorSeq.map { seq <= $0 } ?? entries.allSatisfy { $0.seq >= seq },
               "droppingEntries(before: \(seq)) 越过了视图下界 \(viewFloorSeq.map(String.init) ?? "无"),会改动模型视图")
        var copy = self
        copy.entries = entries.filter { $0.seq >= seq }
        return copy
    }

    /// 复原第 `replySeq` 条模型回复当时发出的请求。条目按序号原样取(观察的截图字节若已剥离,复原出的也没有)。
    public func restoredRequest(forReplySeq replySeq: Int) throws(RequestRestoreError) -> ModelRequest {
        guard let reply = entry(at: replySeq), case .item(.assistant, _) = reply.kind else { throw .replyNotFound(replySeq) }
        guard let stamp = reply.requestStamp else { throw .stampMissing(replySeq: replySeq) }
        guard let request = entry(at: stamp.requestSeq), case .request(let config) = request.kind else {
            throw .requestMissing(requestSeq: stamp.requestSeq)
        }
        var items: [ConversationItem] = []
        for seq in stamp.sentSeqs {
            guard let item = entry(at: seq)?.item else { throw .itemMissing(seq: seq) }
            items.append(item)
        }
        return ModelRequest(system: config.system, items: items, tools: config.tools,
                            runtimeContext: config.requestTail(runtimeContext: stamp.runtimeContext),
                            controls: config.controls ?? RequestControls())
    }

    /// 最近一条请求配置(序号与内容);没有为 nil。
    public var latestRequest: (seq: Int, config: RequestConfig)? {
        for entry in entries.reversed() {
            if case .request(let config) = entry.kind { return (entry.seq, config) }
        }
        return nil
    }

    /// 最近一次压缩成功(结束记录不带失败原因)的序号;没有为 nil。压缩之后的第一次请求要重记请求配置。
    var latestSuccessfulCompactionSeq: Int? {
        for entry in entries.reversed() {
            if case .compactionEnd(let end) = entry.kind, end.failure == nil { return entry.seq }
        }
        return nil
    }

    /// 最近一条压缩结束记录(成功或失败);没有为 nil。
    var latestCompactionEnd: (seq: Int, end: CompactionEnd)? {
        for entry in entries.reversed() {
            if case .compactionEnd(let end) = entry.kind { return (entry.seq, end) }
        }
        return nil
    }

    /// 按序号取账条目(序号严格递增,二分查找)。
    func entry(at seq: Int) -> LedgerEntry? {
        LedgerFolding.entry(seq, in: entries)
    }
}
