import EventCore
import Foundation
import Session

/// 语音、打字两个入口(ADR-0023 第 9 节第 1 条):说的话、打的字各发成一条事件进 EventHub,由路由表投给主 Agent。
/// 两类 Agent 都接上之前不收(启动顺序的最后一步):这期间来的先上屏标「待发送」攒着,开了按先后发出;
/// 过了启动时限还没开,攒着的标「未处理」并提示重说。
/// 发往 hub 的都排在同一条队尾上(打字前切回原应用也排在里面),前一句没收下,后一句不会先到。
/// hub 收下才撤「待发送」;没收下(日志库写不进、被拒)的标「未处理」并提示。
@MainActor
final class InputEntries {
    private struct Outgoing {
        let event: SourceEvent
        let source: String
        let display: String
        let inputSource: ChatFeed.Source
        /// 交给 hub 之前先做的(打字:把焦点还给原来在用的应用)
        let before: (@MainActor () async -> Void)?
    }

    private let hub: EventHub
    private let feed: ChatFeed?
    /// 把焦点还给原来在用的应用;返回前台是否已不是 Vela(对话窗口发文字前做)
    private let returnFocus: @MainActor () async -> Bool
    private var isOpen = false
    private var held: [Outgoing] = []
    private var tail: Task<Void, Never>?
    /// 排上队尾、hub 还没收下的条数
    private var inFlight = 0
    /// 交完了的订阅方(见 `onDrained`),按登记先后
    private var drainedHandlers: [@MainActor () -> Void] = []

    init(hub: EventHub, feed: ChatFeed? = nil, returnFocus: @escaping @MainActor () async -> Bool = { true }) {
        self.hub = hub
        self.feed = feed
        self.returnFocus = returnFocus
    }

    /// 没有攒着的、也没有排着还没交给 hub 的
    var isDrained: Bool { held.isEmpty && inFlight == 0 }

    /// 订阅「攒着的和在途的都交完了」(指点据此判断这句话是否已交给主 Agent):多方各登记一个,
    /// 每次交完按登记先后同步调用;只是通知,不改入口的行为
    func onDrained(_ handler: @escaping @MainActor () -> Void) {
        drainedHandlers.append(handler)
    }

    private func notifyDrained() {
        drainedHandlers.forEach { $0() }
    }

    /// 按住 Agent 热键说的一句话 → input.utterance(选区单独一个字段)
    func utterance(_ captured: CapturedUtterance) {
        var body: [String: JSON] = ["transcript": .string(captured.transcript), "said": .string(captured.said)]
        if !captured.selection.isEmpty { body["selection"] = .string(captured.selection) }
        if captured.omittedSelectionLength > 0 { body["selectionOmitted"] = .number(Double(captured.omittedSelectionLength)) }
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.utterance",
                                         summary: String(captured.transcript.prefix(80)), body: .object(body)),
                      source: BuiltinRoutes.voiceEntry, display: captured.transcript, inputSource: .voice, before: nil))
    }

    /// 对话窗口打的字 → input.typed;`before` 在轮到它、交给 hub 之前做
    func typed(_ text: String, before: (@MainActor () async -> Void)? = nil) {
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.typed", summary: String(text.prefix(80)),
                                         body: .object(["text": .string(text)])),
                      source: BuiltinRoutes.keyboardEntry, display: text, inputSource: .text, before: before))
    }

    /// 对话窗口发来的文字(ADR-0024 4.4 / 4.10 第 2 条):轮到它时先把焦点还给原来在用的应用(Agent 的点击、按键发往前台,
    /// 窗口占着前台会落进窗口自己),再作为一条 input.typed 交给主 Agent——在跑就插队,否则开一轮。
    /// 切焦点排在同一条队尾上,连发几句不会乱序。切不回去(原应用已退、系统不批准)照发,只提示。
    func sendTyped(_ text: String) {
        let shown = Self.excerpt(text)
        typed(text) { [weak self] in
            guard let self, !(await returnFocus()) else { return }
            feed?.addNotice("没能切回原来的应用:「\(shown)」照常发出,前台仍是对话窗口")
        }
    }

    func open() {
        isOpen = true
        let pending = held
        held = []
        for outgoing in pending { enqueue(outgoing) }
        if pending.isEmpty { notifyDrained() }
    }

    /// 启动时限:过了 `timeout` 还没开,攒着的标「未处理」并提示重说(不再发);之后来的照旧先攒着
    func expireHeld(after timeout: Duration) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, !isOpen, !held.isEmpty else { return }
            let expired = held
            held = []
            for outgoing in expired { feed?.markUnsentUnprocessed(id: outgoing.event.id) }
            feed?.addNotice("启动还没就绪,攒着的 \(expired.count) 句没发出去,请稍后再说一次")
            if isDrained { notifyDrained() }
        }
    }

    private func send(_ outgoing: Outgoing) {
        guard isOpen else {
            held.append(outgoing)
            feed?.addUnsentInput(id: outgoing.event.id, text: outgoing.display, source: outgoing.inputSource)
            return
        }
        enqueue(outgoing)
    }

    private func enqueue(_ outgoing: Outgoing) {
        let hub = hub
        let previous = tail
        inFlight += 1
        tail = Task { @MainActor [weak self] in
            await previous?.value
            await outgoing.before?()
            let accepted = await hub.receive(outgoing.event, from: outgoing.source) != nil
            self?.delivered(outgoing, accepted: accepted)
        }
    }

    private func delivered(_ outgoing: Outgoing, accepted: Bool) {
        inFlight -= 1
        if accepted {
            feed?.removeUnsentInput(id: outgoing.event.id)
        } else {
            // 没收下:主 Agent 不会知道这句话。攒过的那条改标「未处理」,没攒过的补一条,再提示
            if feed?.markUnsentUnprocessed(id: outgoing.event.id) != true {
                feed?.addDiscardedInput(text: outgoing.display, source: outgoing.inputSource)
            }
            feed?.addNotice("「\(Self.excerpt(outgoing.display))」没发出去(事件日志没收下),请再说一次")
        }
        if isDrained { notifyDrained() }
    }

    /// 提示里只引开头
    static func excerpt(_ text: String) -> String {
        text.count > 20 ? String(text.prefix(20)) + "…" : text
    }
}
