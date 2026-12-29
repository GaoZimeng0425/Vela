import AppKit
import SessionCore
import Testing
import TestTempRoot
@testable import Session
@testable import Vela

/// 对话窗口的样子与摆法几套测试共用的道具:一段你来我往的对话,和一扇真的(默认不上屏的)对话窗口
@MainActor
enum ChatWindowFixture {
    static func makeVoice() -> ChatVoiceInput {
        let coordinator = SessionCoordinator(dictation: AgentAssemblyTests.HoldingDictation(),
                                             agent: AgentAssemblyTests.HoldingDictation())
        return ChatVoiceInput(transcriber: AgentAssemblyTests.Transcriber(""), coordinator: coordinator,
                              onText: { _ in }, onError: { _ in })
    }

    /// 附件一律存进本进程的临时目录,不碰用户的 ~/.vela
    static func sandboxStore() -> AttachmentStore {
        AttachmentStore(root: TestTempRoot.url.appendingPathComponent("chat-attachments-\(UUID().uuidString)"), temporaryRoots: [])
    }

    /// `rounds` 个来回,每句都占两三行:滚动之后顶栏与输入卡片底下都压着字。回复要特定的字就给 `answer`
    /// `usage`:最后一条回复带的用量(顶栏的容量条读它);不给就一条都不带
    static func conversation(rounds: Int, answer: String? = nil, usage: SessionCore.TokenUsage? = nil) throws -> ChatFeed {
        let store = SessionStore()
        let registry = SessionProjectionRegistry(store: store)
        let inboxHandle = try registry.register(InboxProjection())
        let chatHandle = try registry.register(ChatProjection())
        let session = try store.create("chat-look-\(UUID().uuidString.prefix(8))")
        for index in 0..<rounds {
            let said = PointingMessage.render(transcript: "第 \(index) 句:把昨天那份周报的要点整理出来,发到群里之前先给我看一眼", pointed: [])
            let body = EventInputLabel.render(source: .text, title: "u\(index)", body: said)
            try session.append(.userMessage(UserMessage(id: "u\(index)", content: [.text(TextBlock(text: body))], source: .user)),
                               surfaceOp: .append)
            let answer = answer ?? "整理好了,一共三条:进度、风险、下周安排。第 \(index) 版放在桌面的「周报」文件夹里,看过之后说一声再发。"
            let reply = SessionCore.AssistantMessage(id: "r\(index)", content: [.text(TextBlock(text: answer))],
                                                     source: ModelMessageSource(provider: "p", model: "m"))
            let data = AssistantMessageData(turn: 1, step: 1, message: reply, stream: [], usage: index == rounds - 1 ? usage : nil)
            try session.append(.assistantMessage(data), surfaceOp: .append)
        }
        let feed = ChatFeed()
        try feed.follow(session, chat: chatHandle, inbox: inboxHandle, registry: registry)
        return feed
    }

    /// 按真实配置建一扇窗(不上屏),交给 `body` 用,用完关掉、清掉它留下的设置。
    /// `pointing` / `nextOwner`:要测指点的入口时给(ADR-0049)
    static func withWindow<Result>(feed: ChatFeed, size: NSSize, permissions: PermissionOptions? = nil,
                                   voice: ChatVoiceInput? = nil, taskActions: ChatTaskActions = .inert,
                                   modelInfo: ComposerModelInfo? = nil,
                                   onSend: @escaping (String, [InputAttachment], DraftPointingBatch?) -> Void = { _, _, _ in },
                                   store: AttachmentStore = sandboxStore(),
                                   pointing: PointingController? = nil, nextOwner: @escaping @MainActor () -> UInt64 = { 0 },
                                   _ body: @MainActor (ChatWindowController, NSWindow) async throws -> Result) async rethrows -> Result {
        _ = NSApplication.shared
        let suite = "vela.tests.chatWindow.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = ChatWindowController(feed: feed, voice: voice ?? makeVoice(), permissions: permissions, taskActions: taskActions,
                                              pinDefaults: UserDefaults(suiteName: suite)!, store: store, modelInfo: modelInfo,
                                              pointing: pointing, nextOwner: nextOwner, onSend: onSend)
        controller.chooseFiles = { _, done in
            Issue.record("测试里不开系统的选文件面板:要点附件按钮的用例自己换掉 chooseFiles")
            done(nil)
        }
        let window = controller.makeWindow()
        defer {
            window.close()
            UserDefaults.standard.removeObject(forKey: "NSWindow Frame VelaChatWindow") // 位置的自动保存名是写死的生产名
        }
        window.setContentSize(size)
        window.contentView?.layoutSubtreeIfNeeded()
        return try await body(controller, window)
    }

    /// 系统的关闭键在窗口里的位置(原点在窗口左上角);没有、藏着或点不了就是 nil
    static func closeButton(in window: NSWindow) -> CGRect? {
        window.contentView?.layoutSubtreeIfNeeded()
        guard let button = window.standardWindowButton(.closeButton), !button.isHidden, button.isEnabled else { return nil }
        let frame = button.convert(button.bounds, to: nil)
        return CGRect(x: frame.minX, y: window.frame.height - frame.maxY, width: frame.width, height: frame.height)
    }

    /// 左上角的一粒圆键离卡片的圆角(与两条边)最近还有多远;负的就是被切到了
    static func cornerClearance(of key: CGRect, radius: CGFloat) -> CGFloat {
        let edges = min(key.minX, key.minY)
        guard key.midX < radius, key.midY < radius else { return edges }
        return min(edges, radius - hypot(radius - key.midX, radius - key.midY) - key.width / 2)
    }

    /// 把窗口硬改到比最小还小,返回排完版之后被撑回多大。
    /// 撑回的高与给定的最小高对不上,就是标题栏的高没算对:少算的那种(safeAreaRegions = []),在正常运行的应用里
    /// 每排一遍版长一截,一直长到满屏。长高本身在测试进程里不出现(真的跑起 NSApp 也不出现),只能守这一条
    static func squeezed(_ window: NSWindow) async -> NSSize {
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 200, height: 60)), display: true)
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } // 排到后面才改窗口的也等到
        }
        return window.frame.size
    }

    struct NoList: Error {}

    /// 消息列表看得见的那一块(铺满整扇窗口),给离屏出图用。不拿整扇窗口出图:玻璃离屏画不出来,
    /// 顶栏底下的字还会变淡;直接画列表自己,滚到哪儿照样看得出
    static func list(in window: NSWindow) throws -> NSView {
        window.contentView?.layoutSubtreeIfNeeded()
        let lists = scrollViews(in: window).filter { !($0.view.documentView is NSTextView) }
        guard let list = lists.max(by: { $0.frame.height < $1.frame.height }) else { throw NoList() }
        return list.view.contentView
    }

    /// 窗口里所有的滚动视图与它们看得见的范围(原点在窗口左上角)。
    /// 取看得见的:挨着标题栏的滚动视图会自己往标题栏底下多伸一截,那一截被外壳裁掉,内容也没跟着挪
    static func scrollViews(in window: NSWindow) -> [(view: NSScrollView, frame: CGRect)] {
        guard let root = window.contentView else { return [] }
        var found: [(NSScrollView, CGRect)] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView {
                let frame = scroll.convert(scroll.visibleRect.intersection(scroll.bounds), to: nil)
                found.append((scroll, CGRect(x: frame.minX, y: root.bounds.height - frame.maxY, width: frame.width, height: frame.height)))
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return found
    }
}
