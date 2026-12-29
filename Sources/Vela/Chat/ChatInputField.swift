import AppKit
import Session
import StatusSurface
import SwiftUI

/// 对话窗口的草稿(控制器持有)。
@MainActor
final class ChatInputModel: ObservableObject {
    @Published var draft = ""
    /// 请求输入框拿焦点(窗口打开时)
    @Published var focusToken = 0

    /// 草稿里的附件;添加只走 `add`(ComposerAttachments)
    @Published var attachments: [ComposerAttachment] = []
    /// 还有几批附件没落定(在存盘、在等对方交文件):这期间不让发,免得话走了附件没跟上
    @Published var pendingIntakes = 0 {
        didSet { pendingChanged(from: oldValue) }
    }

    /// 附件排里出「正在接收」的占位块
    @Published var showsReceiving = false
    var receivingDelay: Duration = .milliseconds(300)
    var receivingDelayTask: Task<Void, Never>?
    /// 点掉「正在接收」就换一代:上一代还没落定的都作废
    var intakeGeneration = 0
    var promiseBatches: [PromiseBatch] = []
    /// 正拖着能收的东西悬在窗口上
    @Published private(set) var isDropTargeted = false
    var intakeTail: Task<Void, Never>?
    let store: AttachmentStore
    /// 附件收不下时说一句(窗口控制器接到消息列表的提示行)
    var notice: (String) -> Void = { _ in }
    /// 现在收不收附件(审批卡盖着时不收)
    var canAccept: () -> Bool = { true }
    /// 打开选文件的面板(窗口控制器接)
    var pickFiles: () -> Void = {}

    // MARK: 指向(对话窗口的入口,ADR-0049)

    /// 攒下的指向(指向块;显示序号按数组下标 + 1)
    @Published private(set) var pointed: [DraftPointing] = []
    /// 这一批的号:第一次为草稿装填时领(`nextPointingOwner`),不是第一处指向落定时
    @Published private(set) var pointingOwner: UInt64?
    /// 装填着的工具;nil = 没装填(`PointingController.onArmedChanged` 驱动,窗口控制器落在这里)
    @Published var armedTool: PointingTool?
    /// 领批号(组装根接 `PointingPins.nextOwner()`;测试换掉)
    var nextPointingOwner: () -> UInt64 = { 0 }
    /// 一键进入指点(窗口控制器接:窗口收起、胶囊浮出、开批订阅;视图不直接碰 `PointingController`;
    /// ADR-0049 第二轮真机反馈)
    var startPointing: () -> Void = {}
    /// 交出草稿批(发送时视图在清号之前调;窗口控制器接,ADR-0049)
    var handOverBatch: () -> Void = {}
    /// 撤掉一块指向时把控制器里那一处也撤掉(窗口控制器接,传的是屏上记号的序号;ADR-0049;没接就只去块)
    var discardPointing: (Int) -> Void = { _ in }

    var isPointingArmed: Bool { armedTool != nil }

    /// 还没有这一批的号时领一个:第一次为草稿装填时领
    func beginPointingBatchIfNeeded() {
        guard pointingOwner == nil else { return }
        pointingOwner = nextPointingOwner()
    }

    /// 一处指向落定,挂进草稿(只收订阅方按批号滤过的);`ordinal` 是屏上记号的序号,
    /// 块与记号靠它对上,撤一块时控制器按它撤(ADR-0049)
    func addPointed(_ input: PointingInput, ordinal: Int) {
        pointed.append(DraftPointing(input: input, ordinal: ordinal))
        ScreenReader.announce("已添加第 \(pointed.count) 处指向", priority: .medium)
        if input.imageJPEG != nil {
            loadPointingThumbnail(of: input)
            storePointingImage(of: input, ordinal: ordinal) // 图随消息走(ADR-0049 第三轮真机反馈)
        }
    }

    func removePointed(_ id: UUID) {
        guard let index = pointed.firstIndex(where: { $0.id == id }) else { return }
        let ordinal = pointed[index].ordinal // 块去掉之前取好:控制器按序号撤这一处
        let attachment = pointed[index].attachment
        pointed.remove(at: index)
        // 指向的图是添加时为它存下的(照附件的口径):没有别的块还用着这份文件就删掉(ADR-0049 第三轮)
        if let path = attachment?.path, !pointed.contains(where: { $0.attachment?.path == path }) {
            store.discard(URL(fileURLWithPath: path))
        }
        ScreenReader.announce("已移除第 \(index + 1) 处指向", priority: .medium)
        discardPointing(ordinal) // 控制器同一拍把这一处也撤掉(账、屏上记号);回话时块已不在,无重复
    }

    /// 屏上记号的 x 撤掉一处后(控制器经 `onPointedRemoved` 报来),把对应的指向块去掉(ADR-0049 第三轮真机反馈);
    /// 没有这一序号的块(按住说话那路的记号、已撤过的)无事
    func removePointedByOrdinal(_ ordinal: Int) {
        guard let index = pointed.firstIndex(where: { $0.ordinal == ordinal }) else { return }
        removePointed(pointed[index].id)
    }

    /// 随这条输入一起交出的一批(号 + 全部指向 + 带图的附件名);没有指向返回 nil
    var pointingBatch: DraftPointingBatch? {
        guard let pointingOwner, !pointed.isEmpty else { return nil }
        return DraftPointingBatch(owner: pointingOwner, inputs: pointed.map(\.input),
                                  imageNames: pointed.map { $0.attachment?.name ?? "" })
    }

    /// 发送即清(与附件同口径):块清空、号置空;「重新开始对话」的作废也用它收尾
    func clearPointing() {
        pointed = []
        pointingOwner = nil
        armedTool = nil
    }

    /// 截图指向的缩略图(后台解,别卡主线程;同附件的做法)
    private func loadPointingThumbnail(of input: PointingInput) {
        let id = pointed.last?.id
        Task { [weak self] in
            guard let jpeg = input.imageJPEG,
                  let image = await Task.detached(operation: { NSImage(data: jpeg) }).value else { return }
            guard let self, let index = pointed.firstIndex(where: { $0.id == id }) else { return }
            pointed[index].thumbnail = image
        }
    }

    /// 指向的图存成附件(ADR-0049 第三轮真机反馈):发送时随这条消息当附件发出(不占用户选文件的附件上限);
    /// 存失败就不带(attachment 留 nil,不提示、不阻塞)。名字「指点N」,N 是屏上记号的序号
    private func storePointingImage(of input: PointingInput, ordinal: Int) {
        guard let jpeg = input.imageJPEG else { return }
        let id = pointed.last?.id
        let store = store
        let takenNames = Set(attachments.map(\.attachment.name))
        Task { [weak self] in
            let attachment = await Task.detached(priority: .utility) {
                AttachmentIntake.preparePointing(jpeg, name: "指点\(ordinal)", avoiding: takenNames, store: store)
            }.value
            guard let attachment else { return } // 没存成:没有文件可清
            // 存好了块却不在(存盘没落定就撤了块、草稿清了,或草稿整份没了):这份没人用,当场删,
            // 不留活到保留期的孤儿文件(照 removePointed 删文件的写法;ADR-0049 第三轮评审)
            guard let self, let index = pointed.firstIndex(where: { $0.id == id }) else {
                store.discard(URL(fileURLWithPath: attachment.path))
                return
            }
            pointed[index].attachment = attachment
        }
    }

    init(store: AttachmentStore = .standard) {
        self.store = store
    }

    func setDropTargeted(_ targeted: Bool) {
        if isDropTargeted != targeted { isDropTargeted = targeted } // 拖动中每挪一下都报,没变不惊动视图
    }
}

/// 会说「组字走了一步」的输入框:输入法组字的每一步都不发「文字变了」,光标那条通知又来得太早(那时组着的字还没落定),
/// 所以在系统处理完输入法的消息之后再说一声
class ComposingTextView: NSTextView {
    var onComposing: (() -> Void)?

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        onComposing?()
    }

    override func unmarkText() {
        super.unmarkText()
        onComposing?()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onComposing?()
    }
}

/// 多行输入框(NSTextView):回车发送、⇧回车在光标处换行,最多长到 6 行后滚动。
/// 不用 SwiftUI 的 onKeyPress:它可能在输入法之前截到回车,拼音「回车上屏」会被当成发送。
/// NSTextView 的 `insertNewline:` 命令只在输入法处理完之后才到,另外再查一次正在组字的内容兜底。
struct ChatInputField: NSViewRepresentable {
    @Binding var text: String
    let focusToken: Int
    let onSubmit: () -> Void
    @Binding var height: CGFloat
    /// 「/ 与 $ 命令弹窗」:上报光标前的文字与失焦,弹窗开着时把上下键、回车、Tab、Esc 交给它(nil = 不接);没开时 Tab 移焦点
    var menu: ComposerMenuModel?
    /// 被审批卡盖着(ApprovalCover):不收键盘,文字、光标、撤销都留着;揭开后把焦点还给它(盖上之前有焦点才还)。
    /// 整张卡停用(界面预览里的样例)时也一样不收键盘、不抢焦点
    var isCovered = false
    /// 附件进哪份草稿;nil = 拖放与粘贴按普通文字框处理
    var attachmentInput: ChatInputModel?
    /// 输入法正在组字(拼音还没上屏):这几个字不算草稿,却已经画在输入框里了,占位字要跟着让开
    var isComposing: Binding<Bool> = .constant(false)

    static let font = NSFont.systemFont(ofSize: DesignTokens.Typography.bodySize)
    static let maxLines: CGFloat = 6

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ComposerTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.delegate = context.coordinator
        textView.font = Self.font
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.setAccessibilityLabel("给 Vela 发消息")
        (textView as? ComposerTextView)?.input = attachmentInput
        // 量高度要用 layoutManager,第一次取它时系统会把输入框换成旧的排版引擎(TextKit 1),正在组的字跟着丢:趁空着先换好
        _ = textView.layoutManager
        context.coordinator.textView = textView
        (textView as? ComposingTextView)?.onComposing = { [weak coordinator = context.coordinator] in coordinator?.syncComposing() }
        context.coordinator.fade = ClipViewFade(scroll) { [weak textView] in textView.flatMap(Self.typingRect) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        if coordinator.composedQuietly(over: text) {
            DispatchQueue.main.async { coordinator.syncComposing() } // 不在视图更新中改草稿
        } else if textView.string != text, !textView.hasMarkedText() {
            // 程序改字(发送后清空、语音接在末尾):不当成用户在打字上报给命令弹窗;弹窗开着就下一拍收起(不在视图更新中改状态)
            coordinator.isProgrammatic = true
            textView.string = text
            coordinator.isProgrammatic = false
            coordinator.dropComposing()
            if let menu, menu.state.isOpen { DispatchQueue.main.async { menu.close() } }
            DispatchQueue.main.async { coordinator.recalculateHeight() } // 不在视图更新中改高度状态
        }
        let isCovered = isCovered || !context.environment.isEnabled
        if coordinator.isCovered != isCovered {
            DispatchQueue.main.async { coordinator.setCovered(isCovered) } // 不在视图更新中改焦点
        }
        if coordinator.lastFocusToken != focusToken {
            coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { coordinator.takeFocus() }
        }
        textView.needsDisplay = true
    }

    /// 正在打字的那几行(文档坐标):光标所在行,输入法组字时是组着的那一段。选中一段文字时不算在打字,返回 nil
    static func typingRect(in textView: NSTextView) -> NSRect? {
        guard let layout = textView.layoutManager else { return nil }
        let range = textView.hasMarkedText() ? textView.markedRange() : textView.selectedRange()
        guard textView.hasMarkedText() || range.length == 0 else { return nil }
        let string = textView.string as NSString
        let line: (Int) -> NSRect = { index in
            // 停在末尾换行之后的光标在那个多出来的空行上
            if index >= string.length, string.length == 0 || string.hasSuffix("\n") { return layout.extraLineFragmentRect }
            let glyph = layout.glyphIndexForCharacter(at: min(index, string.length - 1))
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        }
        let rect = line(range.location).union(line(NSMaxRange(range)))
        return rect.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatInputField
        weak var textView: NSTextView?
        /// 超过 6 行时上下边的渐隐
        var fade: ClipViewFade?
        var lastFocusToken = -1
        /// 正在由程序改字(updateNSView):这期间的文字、光标变化不上报给命令弹窗
        var isProgrammatic = false
        private(set) var isCovered = false
        /// 开始组字时的草稿;没在组字是空的
        private var draftBeforeComposing: String?
        /// 揭开后要不要把焦点还给输入框:盖上时它有焦点,或盖着时有人替它请过焦点(开窗、语音识别出字)
        private var refocusWhenUncovered = false

        init(_ parent: ChatInputField) {
            self.parent = parent
        }

        /// 盖上:交出焦点,并改成不可选中——AppKit 不给不可选中的输入框焦点(点、Tab、切回窗口都一样),键盘到不了它
        func setCovered(_ covered: Bool) {
            guard let textView, covered != isCovered else { return }
            isCovered = covered
            if covered {
                if textView.hasMarkedText() { // 输入法还在组字:照已经打出来的样子留下,别随焦点一起没了
                    textView.unmarkText() // 收进草稿由 takeTyped 管:组字中刚发出去的话不能又塞回来
                    textView.inputContext?.discardMarkedText()
                }
                refocusWhenUncovered = textView.window?.firstResponder === textView
                if refocusWhenUncovered { textView.window?.makeFirstResponder(nil) }
                textView.isSelectable = false // 连同不可编辑
            } else {
                textView.isEditable = true // 连同可选中
                if refocusWhenUncovered { takeFocus() }
                refocusWhenUncovered = false
            }
        }

        /// 焦点给输入框;被盖着时先记下,揭开再给
        func takeFocus() {
            guard let textView else { return }
            if isCovered { refocusWhenUncovered = true } else { textView.window?.makeFirstResponder(textView) }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            takeTyped(textView.string)
            recalculateHeight()
            fade?.refresh()
            if !isProgrammatic { parent.menu?.textChanged(in: textView) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            fade?.refresh()
            guard let textView, !isProgrammatic else { return }
            parent.menu?.textChanged(in: textView)
        }

        /// 组着字时上报、把高度算上;组完了而字留了下来(切走焦点那一类,不发「文字变了」)就收进草稿,
        /// 不然下一次刷新会照空草稿把它擦掉
        func syncComposing() {
            guard let textView else { return }
            let composing = textView.markedRange().length > 0
            let wasComposing = parent.isComposing.wrappedValue
            if composing != wasComposing { parent.isComposing.wrappedValue = composing }
            if composing {
                if draftBeforeComposing == nil { draftBeforeComposing = parent.text }
                recalculateHeight()
            } else if wasComposing || draftBeforeComposing != nil {
                takeTyped(textView.string)
                // 没收(草稿被别处改过)就先记着:这一下收尾系统还可能再发一遍「文字变了」,等框里换成新草稿才算完(dropComposing)
                if parent.text == textView.string { draftBeforeComposing = nil }
                recalculateHeight()
            }
        }

        /// 框里的字收进草稿。组字中草稿被别处改过(发送后清空、语音接了字)就不收:以改过的为准,下一次刷新把框里换掉;
        /// 拿框里的整段盖回去的话,发出去的字又回来了
        private func takeTyped(_ typed: String) {
            if let draftBeforeComposing, parent.text != draftBeforeComposing { return }
            if draftBeforeComposing != nil { draftBeforeComposing = typed }
            if parent.text != typed { parent.text = typed }
        }

        /// 程序改了字、框里已经换掉:悄悄结束的那次组字到此为止,别等草稿碰巧变回原样时又当成没收的字
        func dropComposing() {
            guard draftBeforeComposing != nil || parent.isComposing.wrappedValue else { return }
            draftBeforeComposing = nil
            DispatchQueue.main.async { [weak self] in self?.syncComposing() } // 不在视图更新中改状态
        }

        /// 组字悄悄结束了(系统没有说一声)、字还在框里、草稿也没被别处改过:这些字是用户打的,要收进草稿,不能照旧草稿擦掉
        func composedQuietly(over text: String) -> Bool {
            guard let textView, let draftBeforeComposing, !textView.hasMarkedText() else { return false }
            return text == draftBeforeComposing && textView.string != text
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.menu?.editingEnded()
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if textView.hasMarkedText() { return false } // 输入法还在组字:交给输入法
            if parent.menu?.handle(selector) == true { return true } // 命令弹窗开着:上下键、回车、Tab、Esc 归它
            if parent.menu?.state.isOpen != true, moveFocus(selector, from: textView) { return true }
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil) // ⇧回车:在光标处换行
                return true
            }
            parent.onSubmit()
            return true
        }

        /// Tab 移到后一个控件,⇧Tab 移到前一个:多行输入框默认把 Tab 打成制表符,只用键盘的人就出不去了
        private func moveFocus(_ selector: Selector, from textView: NSTextView) -> Bool {
            switch selector {
            case #selector(NSResponder.insertTab(_:)): textView.window?.selectKeyView(following: textView)
            case #selector(NSResponder.insertBacktab(_:)): textView.window?.selectKeyView(preceding: textView)
            default: return false
            }
            return true
        }

        func recalculateHeight() {
            guard let textView, let container = textView.textContainer, let layout = textView.layoutManager else { return }
            layout.ensureLayout(for: container)
            let line = ChatInputField.font.boundingRectForFont.height
            let used = layout.usedRect(for: container).height + textView.textContainerInset.height * 2
            let height = min(max(used, line + 8), line * ChatInputField.maxLines + 8)
            if abs(parent.height - height) > 0.5 { parent.height = height }
        }
    }
}
