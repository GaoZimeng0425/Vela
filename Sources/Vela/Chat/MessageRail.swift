import AppKit
import Observation
import Session
import StatusSurface
import SwiftUI

// 对话窗口左侧的用户消息指示条(docs/design/chat-window.md「消息指示条」)的数据与判定:哪些话各算一条、
// 可视范围顶上那一行归哪一句、太多时露哪一段。画法在 MessageRailView

enum MessageRail {
    /// 一句话一格:常规的高、压缩到的下限、点得到的宽
    static let pitch = DesignTokens.Spacing.md
    static let minPitch = DesignTokens.Spacing.xs + thickness
    /// 线的粗细(没有对应的令牌)
    static let thickness: CGFloat = 2
    /// 只露一段时,没露全的那头靠边这么多条越往外越淡
    static let fadeSteps = 4
    /// 正文从离左边 18 起:热区只压进去 2
    static let width = DesignTokens.Spacing.xl
    /// 整列最多占可视范围的几成
    static let heightShare: CGFloat = 0.6
    /// 开头那句话最多留几个字(浮层里只摆两行,读屏也念它)
    static let summaryLength = 60

    struct Mark: Equatable, Identifiable {
        /// 那句话的行号,也是它那一轮的号
        let id: Int
        let summary: String
    }

    /// 指示条上的全部,连同「哪一轮归哪一条」
    struct Marks: Equatable {
        let items: [Mark]
        /// 按轮首(每一句输入)的行号记:它归到哪一句人话
        private let owners: [Int: Int]

        init(_ messages: [ChatFeed.Message] = []) {
            var items: [Mark] = []
            var owners: [Int: Int] = [:]
            for message in messages {
                switch message.kind {
                case .user(let text, let source) where source.isPerson:
                    let names = message.attachments.map(\.file.name)
                    items.append(Mark(id: message.id, summary: summary(text: text, attachmentNames: names)))
                    owners[message.id] = message.id
                case .user, .eventLabel:
                    owners[message.id] = items.last?.id
                case .assistant, .tool, .task, .notice:
                    break
                }
            }
            self.items = items
            self.owners = owners
        }

        /// 首行是 `turn` 的那一轮归哪一条;第一句人话之前的归第一条
        func owner(of turn: Int?) -> Int? {
            turn.flatMap { owners[$0] } ?? items.first?.id
        }
    }

    static func summary(text: String, attachmentNames: [String]) -> String {
        // 只看开头一截:贴进来的长文不整篇过一遍(流式回复时每个增量都走到这儿)
        let words = text.prefix(summaryLength * 4).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let shown = words.isEmpty && !attachmentNames.isEmpty ? "附件:" + attachmentNames.joined(separator: "、") : words
        return String(shown.prefix(summaryLength))
    }

    /// 这一列怎么摆:放得下就按常规间距,放不下先压缩,压到下限还放不下就只露当前那条附近的一段
    struct Layout: Equatable {
        let pitch: CGFloat
        /// 露出哪几条
        let range: Range<Int>
        let fadesTop: Bool
        let fadesBottom: Bool

        var height: CGFloat { pitch * CGFloat(range.count) }

        /// 第 `index` 条有多实
        func opacity(at index: Int) -> Double {
            let fromTop = fadesTop ? index - range.lowerBound + 1 : MessageRail.fadeSteps
            let fromBottom = fadesBottom ? range.upperBound - index : MessageRail.fadeSteps
            return Double(min(fromTop, fromBottom, MessageRail.fadeSteps)) / Double(MessageRail.fadeSteps)
        }

        init(count: Int, current: Int, maxHeight: CGFloat) {
            let fitting = max(0, Int(maxHeight / MessageRail.minPitch))
            let shown = count < 2 || fitting < 2 ? 0 : min(count, fitting)
            pitch = shown == 0 ? MessageRail.pitch : min(MessageRail.pitch, max(MessageRail.minPitch, maxHeight / CGFloat(shown)))
            let start = max(0, min(current - shown / 2, count - shown))
            range = start..<(start + shown)
            fadesTop = shown > 0 && start > 0
            fadesBottom = shown > 0 && start + shown < count
        }
    }
}

/// 当前是哪一条。单放一个可观察对象:滚动每一拍都在算,变了也只有指示条自己重画,消息列表不跟着重算。
/// 位置从各轮底下垫着的占位视图现读——看得见的那一轮一定排出来了,不用逼着按需排版的列表把别的行排出来
@MainActor
@Observable
final class MessageRailModel {
    private(set) var currentID: Int?
    /// 鼠标停在第几条上
    var hovered: Int?
    @ObservationIgnored private(set) var marks = MessageRail.Marks()
    @ObservationIgnored private let anchors = NSHashTable<MessageRailAnchorView>.weakObjects()
    /// 列表停在底(「回到最新」不该出的那个判定):亮最后一条。内容不满一屏、点了停不到顶上的最后一轮都靠它
    @ObservationIgnored private var isAtLatest = true
    @ObservationIgnored private var updatePending = false

    func setMarks(_ marks: MessageRail.Marks) {
        self.marks = marks
        setNeedsUpdate()
    }

    func register(_ anchor: MessageRailAnchorView) { anchors.add(anchor) }

    /// 这一轮的顶在滚动内容里的位置;没排出来是 nil
    func top(of turn: Int, in list: NSScrollView) -> CGFloat? {
        anchors.allObjects.first { $0.turn == turn && $0.isLaidOut(in: list) }?.top(in: list)
    }

    /// 正跳向哪一句:路上只认它,不管经过了谁;停下(`nil`)之后照停在底、顶上那一行认
    @ObservationIgnored var destination: Int? {
        didSet {
            if let destination { show(destination) } else { setNeedsUpdate() }
        }
    }

    func setAtLatest(_ value: Bool) {
        guard isAtLatest != value else { return }
        isAtLatest = value
        setNeedsUpdate()
    }

    /// 列表或排版动了:下一拍再读(这一拍 AppKit 那边的位置可能还没跟上)。攒着的只读一次
    func setNeedsUpdate() {
        guard !updatePending else { return }
        updatePending = true
        Task { @MainActor [weak self] in
            self?.updatePending = false
            self?.update()
        }
    }

    private func update() {
        if let destination { return show(destination) }
        guard !isAtLatest else { return show(marks.items.last?.id) }
        guard let list = anchors.allObjects.lazy.compactMap(\.enclosingScrollView).first else { return }
        // 可视范围顶上那一行;差半个点到一个点也算停在那儿
        let line = list.contentView.bounds.minY + list.contentInsets.top + 2
        let above = anchors.allObjects.filter { $0.isLaidOut(in: list) }.map { (turn: $0.turn, top: $0.top(in: list)) }
            .filter { $0.top <= line }
        show(marks.owner(of: above.max { $0.top < $1.top }?.turn))
    }

    private func show(_ id: Int?) {
        if currentID != id { currentID = id }
    }
}

/// 垫在一轮底下的占位:不画东西、不接点击,只报这一轮排在哪儿
final class MessageRailAnchorView: NSView {
    let model: MessageRailModel
    var turn = 0

    init(model: MessageRailModel) {
        self.model = model
        super.init(frame: .zero)
        model.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("不从归档里建") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        model.setNeedsUpdate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        model.setNeedsUpdate()
    }

    /// 按需排版的列表收起来的行还挂着,位置是旧的,不认
    func isLaidOut(in list: NSScrollView) -> Bool {
        enclosingScrollView === list && window != nil && !isHiddenOrHasHiddenAncestor && bounds.height > 0
    }

    func top(in list: NSScrollView) -> CGFloat {
        guard let document = list.documentView else { return 0 }
        return convert(bounds, to: document).minY
    }
}

struct MessageRailAnchor: NSViewRepresentable {
    let model: MessageRailModel
    let turn: Int

    func makeNSView(context: Context) -> MessageRailAnchorView {
        let view = MessageRailAnchorView(model: model)
        view.turn = turn
        return view
    }

    func updateNSView(_ view: MessageRailAnchorView, context: Context) {
        view.turn = turn
        model.setNeedsUpdate()
    }
}
