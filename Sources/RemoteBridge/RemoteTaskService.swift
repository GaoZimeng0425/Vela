import Foundation
import GRPCCore
import GRPCProtobuf
import RemoteBridgeProto

/// 契约的任务服务(ADR-0036 第 3.3 节):任务流(Watch)、已结束卡翻页(ListFinished)、整份(GetTask)、
/// 停止(StopTask)与一步全文(GetStepDetail)。数据源由组装根适配(``RemoteTaskSource``);
/// 首份与翻页的组成、流上卡的截法(步进与「走了一步」的经手各取尾部 20)都在这里,游标由本服务编解(本次启动的标识编进游标,
/// Vela 重启后认不得 → cursor_expired)。
/// 全机一份:每个监听地址各起一个服务端,注册的是同一个实例——流注册表不分会。
/// 停机经 ``RemoteServiceLifecycle``:先让在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,再关监听。
@MainActor
public final class RemoteTaskService: Vela_Remote_V1_TaskService.SimpleServiceProtocol, RemoteServiceLifecycle {
    /// limit 的缺省与上限(契约:0 = 默认 50,超过 500 按 500)
    public nonisolated static let defaultLimit = 50
    public nonisolated static let maxLimit = 500
    /// 流上的卡只带最近几步、几笔「走了一步」的经手(契约:20;GetTask 带全部)
    public nonisolated static let streamStepTail = 20

    private let source: any RemoteTaskSource
    /// 本次启动的标识(游标里带上;Vela 重启后游标作废):每个进程的组装根新建服务,各带各的
    private let bootID = UUID().uuidString
    /// 在途的流(多台手机各开各的):每条一份「已下发」的版本账,广播对账用;收尾通道给停机用
    private var streams: [OpenStream] = []
    private let closers = RemoteOpenStreams<Vela_Remote_V1_TaskEvent>()

    /// 一条在途的流:它的账(task_id → 已下发的 version)、事件流与续体、收尾的错
    private struct OpenStream {
        let id: UUID
        var known: [String: Int64]
        let events: AsyncStream<Vela_Remote_V1_TaskEvent>
        let continuation: AsyncStream<Vela_Remote_V1_TaskEvent>.Continuation
        let failure: RemoteStreamFailure
    }

    public init(source: any RemoteTaskSource) {
        self.source = source
    }

    // MARK: - Watch

    public func watch(
        request: Vela_Remote_V1_WatchTasksRequest,
        response: RPCWriter<Vela_Remote_V1_TaskEvent>,
        context: ServerContext
    ) async throws {
        let finishedLimit = Self.clampLimit(request.finishedLimit)
        // 整份在主线程上同步算完,算的这一刻与打开是同一拍:之后卡变了由 broadcast 对账、逐条推整份
        let current = source.cards()
        let page = Self.snapshotPage(current, finishedLimit: finishedLimit)
        var snapshot = Vela_Remote_V1_TaskSnapshot()
        snapshot.cards = page.cards.map(Self.streamCard)
        snapshot.moreFinished = page.moreFinished
        if page.moreFinished, let oldest = page.oldestKeptFinishedID {
            snapshot.nextCursor = cursor(oldest)
        }

        // 版本账从全部的卡起,不只首份带上的那些:更早的已结束卡这次没带,但没变就不推(契约:任一张卡有变才推)
        let stream = registerStream(known: Dictionary(
            current.map { ($0.taskID, $0.version) }, uniquingKeysWith: { first, _ in first }))
        defer { unregisterStream(id: stream.id) }

        try await relayRemoteStream(
            response, first: .with { $0.snapshot = snapshot }, events: stream.events,
            context: context, finish: { stream.continuation.finish() }, failure: stream.failure,
            unexpectedEnded: "任务流意外结束,请重开")
    }

    /// 首份之后的推送:算新的整份,每条流按自己的账对出变了的卡(以 version 为准),喂整份(截尾部 20 步)
    private func broadcast() {
        let current = source.cards()
        for index in streams.indices {
            var known = streams[index].known
            for card in current where known[card.taskID] != card.version {
                known[card.taskID] = card.version
                streams[index].continuation.yield(.with { $0.updated = Self.streamCard(card) })
            }
            streams[index].known = known
        }
    }

    // MARK: - ListFinished

    public func listFinished(
        request: Vela_Remote_V1_ListFinishedTasksRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_ListFinishedTasksReply {
        let limit = Self.clampLimit(request.limit)
        let boundary = try boundary(ofCursor: request.cursor)
        guard let page = Self.finishedPage(source.cards(), afterBoundary: boundary, limit: limit) else {
            throw remoteRejection(.cursorExpired, detail: "翻页的游标认不得(Vela 重启后作废),请重开任务流")
        }
        return .with {
            $0.cards = page.cards.map(Self.streamCard)
            $0.more = page.more
            if page.more, let oldest = page.oldestIncludedID { $0.nextCursor = self.cursor(oldest) }
        }
    }

    // MARK: - GetTask

    public func getTask(
        request: Vela_Remote_V1_GetTaskRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_GetTaskReply {
        try Self.checkTaskID(request.taskID)
        guard let card = source.cards().first(where: { $0.taskID == request.taskID }) else {
            throw remoteRejection(.noSuchTask, detail: "没有任务 \(request.taskID)")
        }
        return .with { $0.card = card } // 整份:全部步进,不截
    }

    // MARK: - StopTask

    public func stopTask(
        request: Vela_Remote_V1_StopTaskRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_StopTaskReply {
        try Self.checkTaskID(request.taskID)
        switch source.stop(taskID: request.taskID) {
        case .issued: return Vela_Remote_V1_StopTaskReply()
        case .noSuchTask: throw remoteRejection(.noSuchTask, detail: "没有任务 \(request.taskID)")
        case .finished: throw remoteRejection(.taskFinished, detail: "任务 \(request.taskID) 已结束,停止不了")
        case .notReady: throw remoteRejection(.internal, detail: "任务还没接上,稍后再试")
        }
    }

    // MARK: - GetStepDetail

    public func getStepDetail(
        request: Vela_Remote_V1_StepDetailRequest,
        context: ServerContext
    ) async throws -> Vela_Remote_V1_StepDetailReply {
        try Self.checkTaskID(request.taskID)
        guard !request.callID.isEmpty else {
            throw remoteRejection(.badRequest, detail: "调用号不能为空")
        }
        switch await source.stepDetail(taskID: request.taskID, callID: request.callID) {
        case .found(let text, let usage):
            return .with {
                $0.text = text
                if let usage { $0.usage = usage }
            }
        case .noSuchTask: throw remoteRejection(.noSuchTask, detail: "没有任务 \(request.taskID)")
        case .unavailable: throw remoteRejection(.stepUnavailable, detail: "这一步取不到全文")
        }
    }

    // MARK: - 停机与流的登记

    /// 停机:让所有在途的流以 `UNAVAILABLE`(stream_cancelled)收尾,客户端重开。
    /// 非隔离、同步(RemoteServer.stop() 逐个收尾后立刻关监听);续体与错都在锁保护的收尾通道里。幂等
    public nonisolated func shutdown() {
        closers.failAllAndFinish(remoteRejection(.streamCancelled, detail: "服务端停机,请重连"))
    }

    /// 登记一条流;这是第一条时订阅数据源
    private func registerStream(known: [String: Int64]) -> OpenStream {
        let (events, continuation) = AsyncStream.makeStream(of: Vela_Remote_V1_TaskEvent.self, bufferingPolicy: .unbounded)
        let stream = OpenStream(
            id: UUID(), known: known, events: events, continuation: continuation,
            failure: RemoteStreamFailure())
        closers.add(id: stream.id, continuation: continuation, failure: stream.failure)
        // 没流打开时不订阅数据源:没有手机连着时一次计算都不做
        if streams.isEmpty {
            source.onChange = { [weak self] in self?.broadcast() }
        }
        streams.append(stream)
        return stream
    }

    /// 注销一条流;最后一条走了就不再叫数据源
    private func unregisterStream(id: UUID) {
        streams.removeAll { $0.id == id }
        closers.remove(id: id)
        if streams.isEmpty { source.onChange = nil }
    }

    /// 在途的流还有没有(测试用)
    var hasOpenStreams: Bool { !closers.isEmpty }

    // MARK: - 纯函数:组成、截法、游标

    /// limit:0 = 默认 50,超过 500 按 500(纯函数,不占主线程)
    nonisolated static func clampLimit(_ limit: Int32) -> Int {
        limit <= 0 ? defaultLimit : min(Int(limit), maxLimit)
    }

    /// 卡结束了没有(完成、失败、已停止三列)
    nonisolated static func isFinished(_ column: Vela_Remote_V1_TaskColumn) -> Bool {
        switch column {
        case .completed, .failed, .stopped: true
        default: false
        }
    }

    /// 首条 snapshot 的组成:全部没结束的卡 + 建卡最近的已结束卡至多 `finishedLimit` 张,按建卡先后;
    /// `moreFinished` = 更早还有已结束的卡;`oldestKeptFinishedID` = 带上的已结束卡里建卡最早的那张的号
    /// (编 next_cursor 用,moreFinished 为假不给)
    nonisolated static func snapshotPage(
        _ cards: [Vela_Remote_V1_TaskCard], finishedLimit: Int
    ) -> (cards: [Vela_Remote_V1_TaskCard], moreFinished: Bool, oldestKeptFinishedID: String?) {
        let finishedIDs = cards.filter { isFinished($0.column) }.map(\.taskID)
        guard finishedIDs.count > finishedLimit else {
            return (cards, false, nil)
        }
        let kept = Set(finishedIDs.suffix(finishedLimit))
        return (cards.filter { !isFinished($0.column) || kept.contains($0.taskID) }, true, finishedIDs.suffix(finishedLimit).first)
    }

    /// ListFinished 的一页:`boundary`(某张已结束卡的号,exclusive)之前建卡的已结束卡里最近的 `limit` 张,旧 → 新;
    /// `more` = 更早还有;`oldestIncludedID` = 这页里建卡最早的那张的号(编 next_cursor 用)。
    /// boundary 给了却不在已结束的卡里(认不得)→ nil
    nonisolated static func finishedPage(
        _ cards: [Vela_Remote_V1_TaskCard], afterBoundary boundary: String?, limit: Int
    ) -> (cards: [Vela_Remote_V1_TaskCard], more: Bool, oldestIncludedID: String?)? {
        // 游标指着的那件可能已经接着做、不在已结束里了:按它在全部卡里的位置截
        var older = cards[...]
        if let boundary {
            guard let index = cards.firstIndex(where: { $0.taskID == boundary }) else { return nil }
            older = cards[..<index]
        }
        let finished = older.filter { isFinished($0.column) }
        let window = finished.suffix(limit)
        return (Array(window), finished.count - window.count > 0, window.first?.taskID)
    }

    /// 流上的卡:步进只带最近 20 步(尾部),step_count 仍是总数;经手里「走了一步」也只带最近 20 笔,其余全带;整份(GetTask)不截。
    /// 步数没有上限:每变一次都重发全部经手的话,总推送量按步数平方涨
    nonisolated static func streamCard(_ card: Vela_Remote_V1_TaskCard) -> Vela_Remote_V1_TaskCard {
        var trimmed = card
        if card.steps.count > streamStepTail {
            trimmed.steps = Array(card.steps.suffix(streamStepTail))
        }
        trimmed.handlings = trimmedHandlings(card.handlings)
        return trimmed
    }

    /// 去掉最早的那些「走了一步」,留最近 `streamStepTail` 笔;原有次序(seq 升序)不动
    private nonisolated static func trimmedHandlings(_ handlings: [Vela_Remote_V1_TaskHandling]) -> [Vela_Remote_V1_TaskHandling] {
        var excess = handlings.count { $0.action == .stepped } - streamStepTail
        guard excess > 0 else { return handlings }
        return handlings.filter { handling in
            guard handling.action == .stepped, excess > 0 else { return true }
            excess -= 1
            return false
        }
    }

    // MARK: - 游标(不透明:客户端只原样交回)

    /// 编一个游标:本次启动的标识 + 边界任务号(这一页已结束卡里最早的那张);Vela 重启后标识对不上
    /// (不私有:测试要照真编法造一个「别次启动」的游标)
    func cursor(_ boundaryTaskID: String) -> String {
        "finished|\(bootID)|\(boundaryTaskID)"
    }

    /// 解一个游标:认不得(写法不对、不是本次启动的)抛 cursor_expired;认得出交回边界任务号
    private func boundary(ofCursor cursor: String) throws -> String? {
        guard !cursor.isEmpty else { return nil } // 缺省 = 第一页
        let parts = cursor.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "finished", parts[1] == bootID else {
            throw remoteRejection(.cursorExpired, detail: "翻页的游标认不得(Vela 重启后作废),请重开任务流")
        }
        return String(parts[2])
    }

    /// 任务号的格式(契约全系统一处定:ASCII 字母、数字、连字符、下划线,1–64 个)不对 → bad_request。
    /// RemoteBridge 依赖不到 Session 的 `TaskDispatchReceipt.isWellFormedTaskID`,这里自带一份,两边由测试对账
    nonisolated static func checkTaskID(_ taskID: String) throws {
        let wellFormed = (1...64).contains(taskID.count)
            && taskID.allSatisfy { $0 == "-" || $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        guard wellFormed else {
            throw remoteRejection(.badRequest, detail: "任务号的写法不对(ASCII 字母、数字、连字符、下划线,1–64 个)")
        }
    }
}
