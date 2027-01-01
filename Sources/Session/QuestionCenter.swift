import Combine
import Foundation
import StatusSurface

/// 问人中心(ADR-0063):主 Agent 拿不准时停下来让用户选。形状照放行中心(`TaskCardApprover`):
/// 一次只挂一张卡,盖在对话窗口的输入卡片上(与审批卡同一个位置,先审批后问卡),同时出在状态浮窗上(ADR-0070),手机连着时手机上也出,先答的那处算数;按请求编号寻址;
/// 等一个时限(取放行的默认值 30 分钟),到点按「没答」收,不算同意;运行被停止时立即收,不白挂。
/// 卡只能按掉(ADR-0060 同一条规矩):答卡只有卡上的按钮与选项,卡挂着时来的话攒着、答完才读。
/// 用户跳过与到点没答都如实回给模型,让它按自己的假设往下做并说明
@MainActor
public final class QuestionCenter: ObservableObject {
    /// 问用户的一个选项:标签,与一句说明(可不给)
    public struct Option: Sendable, Equatable, Identifiable {
        public let label: String
        public let description: String?
        public var id: String { label }

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    /// 要问的一件事:问的话、选项(空 = 让用户自己写)、多不多选、小标题与说明、推荐第几个
    public struct Asking: Sendable, Equatable {
        public let question: String
        public let options: [Option]
        public let multiple: Bool
        public let header: String?
        public let detail: String?
        /// 推荐项在 `options` 里的下标(模型在标签末尾标了「(推荐)」的那一个)
        public let recommended: Int?

        public init(question: String, options: [Option], multiple: Bool = false, header: String? = nil, detail: String? = nil,
                    recommended: Int? = nil) {
            self.question = question
            self.options = options
            self.multiple = multiple
            self.header = header
            self.detail = detail
            self.recommended = recommended
        }
    }

    /// 挂出去的那张问卡;`id` 是请求编号
    public struct Pending: Sendable, Equatable, Identifiable {
        public let requestID: String
        public let asking: Asking
        public let createdAt: Date
        /// 到这一刻没人答就按「没答」收
        public let deadline: Date
        public var id: String { requestID }
    }

    /// 用户怎么答的
    public enum Answer: Sendable, Equatable {
        /// 选了哪几个(下标,按点的先后)、自己写了什么
        case selected([Int], custom: String?)
        /// 点了「跳过」
        case skipped
        /// 到点没人答(不算同意)
        case timedOut
    }

    /// 挂出去的那张;nil = 没有在等的
    @Published public private(set) var pending: Pending?

    /// 一张卡怎么收的场
    public enum Outcome: Sendable, Equatable {
        case answered(from: TaskCardApprover.AnswerOrigin)
        case skipped(from: TaskCardApprover.AnswerOrigin)
        case timedOut
        case runStopped
    }

    /// 推给外面的事:挂出一张,或一张收了场(每张恰好一次)
    public enum Event: Sendable, Equatable {
        case asked(Pending)
        case settled(Pending, Outcome)
    }

    private var observers: [@MainActor (Event) -> Void] = []

    /// 加一处来听(主线程,按加的先后叫)。只加不摘:听的几处都活在进程全程
    public func observe(_ observer: @escaping @MainActor (Event) -> Void) {
        observers.append(observer)
    }

    private func notify(_ event: Event) {
        for observer in observers { observer(event) }
    }

    /// 默认等多久没人答就收
    public let timeout: Duration
    private let status: (any StatusPresenting)?
    private let now: @Sendable () -> Date
    private let makeRequestID: () -> String
    /// 等过时限(单测换成由测试说到点)
    private let sleep: @Sendable (Duration) async throws -> Void
    private var waiter: (Pending, CheckedContinuation<Answer, any Error>)?
    private var timer: Task<Void, Never>?

    /// timeout:默认等多久。status:给了就让浮窗也出这张卡。now:现在几点。makeRequestID:编号怎么生成(缺省 UUID 小写)。sleep:怎么等过时限(单测不看墙钟)
    public init(timeout: Duration = .seconds(1_800), status: (any StatusPresenting)? = nil,
                now: @escaping @Sendable () -> Date = { Date() },
                makeRequestID: @escaping @MainActor () -> String = { UUID().uuidString.lowercased() },
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.timeout = timeout
        self.status = status
        self.now = now
        self.makeRequestID = makeRequestID
        self.sleep = sleep
    }

    /// 等了多久(写回给模型的话用)
    public static func describe(_ limit: Duration) -> String {
        let seconds = Int(limit.components.seconds)
        return seconds >= 60 ? "\(seconds / 60) 分钟" : "\(seconds) 秒"
    }

    /// 挂出一张卡并等回答。运行被停止(调用方取消)时抛 `CancellationError`,卡当场收走。
    /// `timeout` 不给用默认的
    public func ask(_ asking: Asking, timeout override: Duration? = nil) async throws -> Answer {
        let limit = override ?? timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Answer, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard waiter == nil else {
                    continuation.resume(returning: .timedOut) // 已有一张在等(不该发生):不挂第二张,按没答返回
                    return
                }
                let card = Pending(requestID: makeRequestID(), asking: asking, createdAt: now(),
                                   deadline: now().addingTimeInterval(limit / .seconds(1)))
                waiter = (card, continuation)
                pending = card
                status?.show(.awaitingAnswer(self.card(for: card)))
                let token = card.requestID
                timer = Task { [weak self, sleep] in
                    try? await sleep(limit)
                    guard !Task.isCancelled, let self, self.waiter?.0.requestID == token else { return }
                    self.settle(.timedOut, .timedOut)
                }
                notify(.asked(card))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.settle(nil, .runStopped) }
        }
    }

    /// 给界面画的那张:每次给的草稿是新的一份,一处拿一张
    public func card(for pending: Pending) -> QuestionCard {
        let (id, asking) = (pending.requestID, pending.asking)
        return QuestionCard(id: id, question: asking.question, detail: asking.detail, header: asking.header,
                            options: asking.options.map { .init(label: $0.label, note: $0.description) },
                            multiple: asking.multiple, recommended: asking.recommended,
                            answer: { [weak self] in self?.answer(requestID: id, selected: $0, custom: $1) },
                            skip: { [weak self] in self?.skip(requestID: id) })
    }

    /// 答了(Mac 的卡与手机上的卡都走这一个口,先到者生效):编号不认识或已结束、什么都没选也没写返回 false
    @discardableResult
    public func answer(requestID: String, selected: [Int], custom: String?, from origin: TaskCardApprover.AnswerOrigin = .mac) -> Bool {
        guard let card = waiter?.0, card.requestID == requestID else { return false }
        let picks = selected.filter { card.asking.options.indices.contains($0) }
        let written = custom?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !picks.isEmpty || (written?.isEmpty == false) else { return false }
        settle(.selected(picks, custom: written?.isEmpty == false ? written : nil), .answered(from: origin))
        return true
    }

    /// 跳过:不答,让模型按自己的假设往下做
    @discardableResult
    public func skip(requestID: String, from origin: TaskCardApprover.AnswerOrigin = .mac) -> Bool {
        guard waiter?.0.requestID == requestID else { return false }
        settle(.skipped, .skipped(from: origin))
        return true
    }

    /// 这张卡收场:`answer` 为 nil 是运行被停止(调用方拿到的是错)
    private func settle(_ answer: Answer?, _ outcome: Outcome) {
        guard let (card, continuation) = waiter else { return }
        waiter = nil
        pending = nil
        status?.show(.idle)
        timer?.cancel()
        timer = nil
        if let answer {
            continuation.resume(returning: answer)
        } else {
            continuation.resume(throwing: CancellationError())
        }
        notify(.settled(card, outcome))
    }
}
