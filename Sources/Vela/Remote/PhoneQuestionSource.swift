import Foundation
import GRPCCore
import RemoteBridge
import RemoteBridgeProto
import Session

/// 手机答提问的数据源(ADR-0070):听问人中心的挂出与收场,折成契约的消息;回答按请求编号转给问人中心
/// (与 Mac 的对话窗口、状态浮窗先到者生效)。活在进程全程(组装根持有)
@MainActor
final class PhoneQuestionSource: RemoteQuestionSource {
    private let questions: QuestionCenter

    var onEvent: (@MainActor (Vela_Remote_V1_QuestionEvent.OneOf_Kind) -> Void)?

    init(questions: QuestionCenter) {
        self.questions = questions
        questions.observe { [weak self] event in
            switch event {
            case .asked(let card): self?.onEvent?(.pending(Self.question(card)))
            case .settled(let card, let outcome):
                self?.onEvent?(.resolved(.with {
                    $0.requestID = card.requestID
                    $0.text = Self.text(of: outcome)
                }))
            }
        }
    }

    // MARK: - RemoteQuestionSource

    var pending: Vela_Remote_V1_Question? { questions.pending.map(Self.question) }

    func answer(requestID: String, reply: RemoteQuestionReply) -> RemoteQuestionAnswerOutcome {
        guard let card = questions.pending, card.requestID == requestID else { return .notPending }
        switch reply {
        case .skip:
            return questions.skip(requestID: requestID, from: .phone) ? .answered : .notPending
        case .selection(let selected, let custom):
            guard selected.allSatisfy(card.asking.options.indices.contains), Set(selected).count == selected.count,
                  card.asking.multiple || selected.count <= 1,
                  // 编号刚对过、同一拍里没人插得进来:再不收就是什么都没选也没写
                  questions.answer(requestID: requestID, selected: selected, custom: custom, from: .phone)
            else { return .invalid }
            return .answered
        }
    }

    // MARK: - 折算

    private static func question(_ card: QuestionCenter.Pending) -> Vela_Remote_V1_Question {
        let asking = card.asking
        return .with {
            $0.requestID = card.requestID
            $0.question = asking.question
            $0.header = asking.header ?? ""
            $0.detail = asking.detail ?? ""
            $0.options = asking.options.map { option in
                .with {
                    $0.label = option.label
                    $0.note = option.description ?? ""
                }
            }
            $0.multiple = asking.multiple
            if let recommended = asking.recommended { $0.recommended = Int32(recommended) }
            $0.createdAtMs = milliseconds(card.createdAt)
            $0.deadlineMs = milliseconds(card.deadline)
        }
    }

    /// 结局的一句话(手机卡上直接显示)
    static func text(of outcome: QuestionCenter.Outcome) -> String {
        switch outcome {
        case .answered(from: .mac): "已在 Mac 上回答"
        case .answered(from: .phone): "已在手机上回答"
        case .skipped(from: .mac): "已在 Mac 上跳过"
        case .skipped(from: .phone): "已在手机上跳过"
        case .timedOut: "没人回答,它按自己的判断往下做"
        case .runStopped: "这一轮停了,不用答了"
        }
    }

    /// 时刻 → 毫秒(契约的时间字段统一毫秒)
    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    // MARK: - 组装根的装配

    /// 接线(同 `PhoneApprovalSource.wired`):数据源适配 + 提问服务,`services` 每次起服务端时算一遍、返回同一个服务实例
    static func wired(questions: QuestionCenter)
        -> (source: PhoneQuestionSource, service: RemoteQuestionService,
            services: @Sendable () -> [any RegistrableRPCService]) {
        let source = PhoneQuestionSource(questions: questions)
        let service = RemoteQuestionService(source: source)
        return (source, service, { [service] in [service] })
    }
}
