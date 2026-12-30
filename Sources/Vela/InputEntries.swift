import EventCore
import Foundation
import Session

/// 语音、打字两个入口(ADR-0023 第 9 节第 1 条):说的话、打的字各发成一条事件进 EventHub,由路由表投给主 Agent。
/// 手机来的话(ADR-0036 第 3.4 节)也走打字入口,事件体里带 `via` 自报来路,来源章仍是打字入口的。
/// 两类 Agent 都接上之前不收(启动顺序的最后一步):这期间来的先上屏标「待发送」攒着,开了按先后发出;
/// 过了启动时限还没开,攒着的标「未处理」并提示重说。
/// 发往 hub 的都排在同一条队尾上,前一句没收下,后一句不会先到。
/// hub 收下才撤「待发送」;没收下(日志库写不进、被拒)的标「未处理」并提示。
@MainActor
final class InputEntries {
    private struct Outgoing {
        let event: SourceEvent
        let source: String
        let display: String
        let inputSource: ChatFeed.Source
        /// 消息列表那一行的正文与附件;`display` 是提示里引用的写法
        var text: String?
        var attachments: [InputAttachment] = []
    }

    /// 没打字只附了文件时,用附件名当这句话的样子(事件摘要、提示里引用)
    static func display(_ text: String, _ attachments: [InputAttachment]) -> String {
        text.isEmpty && !attachments.isEmpty ? "附件:" + attachments.map(\.name).joined(separator: "、") : text
    }

    /// 手机来路在事件体里的写法(`via` 字段的取值;ADR-0036 第 3.4 节)
    static let phoneVia = "phone"

    private let hub: EventHub
    private let feed: ChatFeed?
    private var isOpen = false
    private var held: [Outgoing] = []
    private var tail: Task<Void, Never>?
    /// 排上队尾、hub 还没收下的条数
    private var inFlight = 0
    /// 交完了的订阅方(见 `onDrained`),按登记先后
    private var drainedHandlers: [@MainActor () -> Void] = []

    init(hub: EventHub, feed: ChatFeed? = nil) {
        self.hub = hub
        self.feed = feed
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

    /// 按住 Agent 热键说的一句话 → input.utterance(选区单独一个字段)。
    /// `said` 只在带指向时写(ADR-0051:主 Agent 据此叫醒观察;不带的与打字那路一样,正文由「用户说」单独成篇)
    func utterance(_ captured: CapturedUtterance) {
        var body: [String: JSON] = ["transcript": .string(captured.transcript)]
        if captured.pointedCount > 0 { body["said"] = .string(captured.said) }
        if !captured.selection.isEmpty { body["selection"] = .string(captured.selection) }
        if captured.omittedSelectionLength > 0 { body["selectionOmitted"] = .number(Double(captured.omittedSelectionLength)) }
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.utterance",
                                         summary: String(captured.transcript.prefix(80)), body: .object(body)),
                      source: BuiltinRoutes.voiceEntry, display: captured.transcript, inputSource: .voice))
    }

    /// 对话窗口打的字 → input.typed;`via` 是发话方自报的来路(ADR-0036 第 3.4 节):`phone` = 手机来的。
    /// 它只决定来源标签与「待发送」行的来源显示,不参与信任与路由判断(来源章照旧是打字入口,
    /// hub 按章认它是用户的话;ADR-0023 第 7、8 条)。不带 `via` 的(窗口自己发的)行为不变。
    /// `said` 是带指点的正文(ADR-0049:「用户说」+「用户指了」);有才写进事件体,列表里仍显示原话
    func typed(_ text: String, via: String? = nil, attachments: [InputAttachment] = [], said: String? = nil) {
        var body: [String: JSON] = ["text": .string(text)]
        if let via { body["via"] = .string(via) }
        if let said { body["said"] = .string(said) }
        if !attachments.isEmpty {
            body["attachments"] = .array(attachments.map {
                var entry: [String: JSON] = [
                    "path": .string($0.path), "name": .string($0.name), "kind": .string($0.kind.rawValue),
                ]
                if let origin = $0.origin { entry["origin"] = .string(origin) } // 指向的图自报来路(旧记录没有这个字段)
                return .object(entry)
            })
        }
        let display = Self.display(text, attachments)
        send(Outgoing(event: SourceEvent(id: UUID().uuidString, type: "input.typed", summary: String(display.prefix(80)),
                                         body: .object(body)),
                      source: BuiltinRoutes.keyboardEntry, display: display, inputSource: via == Self.phoneVia ? .phone : .text,
                      text: text, attachments: attachments))
    }

    /// 对话窗口与手机(带 `via`)发来的文字(ADR-0024 4.4 / 4.10 第 2 条):作为一条 input.typed 交给主 Agent——在跑就插队,否则开一轮。
    /// 不交还焦点,对话窗口留在前面(2026-12-14 改正):干活 Agent 发往前台的动作执行前
    /// 自己把目标应用切过去(CommonTools 的 ForegroundGuard)。
    ///
    /// 附件发出前把路径换干净(`AttachmentStore.cleanedForSending`)。就在这里同步做:只有路径像密钥的那一件要建
    /// 一个目录和一条链接,放到后台反而要另外保住前后两句的次序
    func sendTyped(_ text: String, via: String? = nil, attachments: [InputAttachment] = [], said: String? = nil,
                   store: AttachmentStore = .standard, altered: (String) -> Bool = { _ in false }) {
        let ready = store.cleanedForSending(attachments, altered: altered)
        ready.notices.forEach { feed?.addNotice($0) }
        // 只带了附件、又一件都没能带上:没有话可发
        if ready.attachments.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        typed(text, via: via, attachments: ready.attachments, said: said)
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
            feed?.addUnsentInput(id: outgoing.event.id, text: outgoing.text ?? outgoing.display, source: outgoing.inputSource,
                                 attachments: outgoing.attachments)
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
                feed?.addUnprocessedInput(text: outgoing.text ?? outgoing.display, source: outgoing.inputSource,
                                          recordedAt: outgoing.event.occurredAt, attachments: outgoing.attachments)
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
