import Foundation
import Observation

/// 问用户的一张卡(ADR-0063、ADR-0070):这个模块认不得问人中心,只收内容与回调。
/// 对话窗口与状态浮窗各拿一张:内容相同,草稿各是各的,交的那一处算数。两张相等 = 问的是同一件事(同一个请求编号)
public struct QuestionCard: Sendable, Equatable, Identifiable {
    public struct Option: Sendable {
        public let label: String
        public let note: String?

        public init(label: String, note: String? = nil) {
            self.label = label
            self.note = note
        }
    }

    public let id: String
    public let question: String
    public let detail: String?
    /// 小标题
    public let header: String?
    /// 空 = 让用户自己写
    public let options: [Option]
    public let multiple: Bool
    /// 推荐项在 `options` 里的下标
    public let recommended: Int?
    /// 选了哪几个(下标)、自己写了什么
    public let answer: @MainActor ([Int], String?) -> Void
    public let skip: @MainActor () -> Void
    /// 勾了的与写了一半的:跟着这张卡走,卡被别的状态盖住再回来还在
    let draft: QuestionDraft

    @MainActor
    public init(id: String, question: String, detail: String? = nil, header: String? = nil, options: [Option] = [],
                multiple: Bool = false, recommended: Int? = nil,
                answer: @escaping @MainActor ([Int], String?) -> Void, skip: @escaping @MainActor () -> Void) {
        self.init(id: id, question: question, detail: detail, header: header, options: options, multiple: multiple,
                  recommended: recommended, answer: answer, skip: skip, draft: QuestionDraft())
    }

    private init(id: String, question: String, detail: String?, header: String?, options: [Option], multiple: Bool, recommended: Int?,
                 answer: @escaping @MainActor ([Int], String?) -> Void, skip: @escaping @MainActor () -> Void, draft: QuestionDraft) {
        self.id = id
        self.question = question
        self.detail = detail
        self.header = header
        self.options = options
        self.multiple = multiple
        self.recommended = recommended
        self.answer = answer
        self.skip = skip
        self.draft = draft
    }

    public static func == (lhs: QuestionCard, rhs: QuestionCard) -> Bool { lhs.id == rhs.id }

    /// 卡头徽标上的字
    public var badge: String { options.isEmpty ? "等你答" : "等你选" }

    /// 同一张卡(草稿也是同一份),每次作答前先过一道 `gate`
    @MainActor
    func gated(_ gate: @escaping @MainActor (@MainActor () -> Void) -> Void) -> QuestionCard {
        let (answer, skip) = (answer, skip)
        return QuestionCard(id: id, question: question, detail: detail, header: header, options: options, multiple: multiple,
                            recommended: recommended,
                            answer: { picked, custom in gate { answer(picked, custom) } }, skip: { gate(skip) }, draft: draft)
    }

    /// 点了一个选项:单选当场交,多选打勾或去掉勾
    @MainActor
    func pick(_ index: Int) {
        guard multiple else { return answer([index], nil) }
        draft.picked.formSymmetricDifference([index])
    }

    @MainActor
    var canSubmit: Bool { !draft.picked.isEmpty || !draft.written.isEmpty }

    /// 交出勾了的与自己写的;什么都没有不交
    @MainActor
    func submit() {
        guard canSubmit else { return }
        answer(draft.picked.sorted(), draft.written.isEmpty ? nil : draft.written)
    }
}

/// 一张问卡上还没交的
@MainActor @Observable
final class QuestionDraft {
    var picked: Set<Int> = []
    var custom = ""

    var written: String { custom.trimmingCharacters(in: .whitespacesAndNewlines) }
}
