import AppKit
import StatusSurface
import SwiftUI
import UniformTypeIdentifiers

/// 待办面板的窗口壳要会的事(测试给假面板:不拉起真窗口,只记配置与调用)
@MainActor
protocol TodoPanelWindowing: AnyObject {
    var isVisible: Bool { get }
    var level: NSWindow.Level { get set }
    var collectionBehavior: NSWindow.CollectionBehavior { get set }
    var contentView: NSView? { get set }
    /// 屏幕坐标的窗框(「挑日期」小面板靠它摆在右沿)
    var frame: NSRect { get }
    /// 控制器接的「用户关了」回调(真窗口经 `windowWillClose` 转;程序关之前控制器先摘掉;测试直接叫 `closeByUser`)
    var onClose: (@MainActor () -> Void)? { get set }
    /// 置前(绝不 makeKey)
    func orderFront()
    /// 程序关(面板开关拨了)
    func close()
    /// 用户点的关闭(外框上的关闭键)
    func closeByUser()
}

/// 待办面板的窗口:绝不成为 key / main(与任务面板同一条坑,ADR-0056 第 2 条)。
/// 否则用户点过面板后,干活 Agent 模拟的按键可能落进面板,而不是它正在操作的前台应用。
/// 代价:面板上的字不能选中复制(改、勾、删都点得动,不看字选字)
final class TodoPanelWindow: NSPanel {
    /// 位置记在用户默认值里(重启照旧;第 3 条:不另存)。ADR-0065 起换了名字:旧名下存的是 380 宽的小窗,带过来一开就是挤着的看板
    nonisolated static let autosaveName = "VelaTodoBoard"
    /// 关了(用户点的关闭键)→ 控制器记账(开关存盘)。由 `windowWillClose` 叫;
    /// 程序关之前控制器先把它摘掉(2026-12-31 真机反馈:原先在 `close()` 里摘,用户点关闭键走的也是 `close()`,
    /// 回调先被摘掉,开关就没记成关,菜单上的勾一直留着)
    var onClose: (@MainActor () -> Void)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// 「定时」那一格的表单要打字:面板自己不成 key,挂在它上面的表单成。用户点开的才有,所以这里把 Vela 带到前台
    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        super.beginSheet(sheetWindow, completionHandler: handler)
        NSApp.activate(ignoringOtherApps: true)
        sheetWindow.makeKey()
    }
}

extension TodoPanelWindow: TodoPanelWindowing {
    func orderFront() {
        orderFrontRegardless() // 不夺焦:Vela 不切到前台
        DispatchQueue.main.async { self.invalidateShadow() }
    }

    /// 用户点的关闭:走系统的关闭流程,关了由 `windowWillClose` 报给控制器
    func closeByUser() {
        performClose(nil)
    }
}

extension TodoPanelWindow: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        onClose?()
        onClose = nil
    }
}

/// 真窗口的造法(照任务面板 `makePanel` 那一整套坑)
@MainActor
extension TodoPanelWindow {
    convenience init(size: NSSize, autosave: String?) {
        self.init(contentRect: NSRect(origin: .zero, size: size),
                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
                  backing: .buffered, defer: false)
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        title = "待办面板" // 标题栏藏着,给读屏与窗口列表认
        CardWindowKeys.install(in: self)
        standardWindowButton(.closeButton)?.toolTip = "关闭(待办都留着;菜单或热键再打开)"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        contentMinSize = NSSize(width: 520, height: 320) // 与 docs/design/todo-panel.md 承诺的最小尺寸一致(ADR-0065)
        isMovableByWindowBackground = true // 整块背景都能拖
        hidesOnDeactivate = false // Vela 平时不在前台,面板要一直看得见
        becomesKeyOnlyIfNeeded = true
        allowsToolTipsWhenApplicationIsInactive = true // 截断的标题靠悬停看全,Vela 平时不在前台
        isReleasedWhenClosed = false
        delegate = self
        if let autosave {
            if !setFrameUsingName(autosave) { center() }
            setFrameAutosaveName(autosave)
        }
    }
}

/// 「挑日期」小面板要会的事(测试给假件:开、关、选了日子三条都可断言;评审意见 3)
@MainActor
protocol DatePanelShowing: AnyObject {
    var isVisible: Bool { get }
    var frame: NSRect { get }
    /// 选了日子(鼠标点日历上的那天):写账由控制器做
    var onPick: (@MainActor (Date) -> Void)? { get set }
    /// 清除到期
    var onClear: (@MainActor () -> Void)? { get set }
    /// 摆到待办面板窗(anchor)的右沿
    func show(rightOf anchor: NSRect)
    func close()
}

/// 「挑日期」的小面板:无边框、不夺焦(`canBecomeKey / canBecomeMain` 都 false)、失焦不收——
/// 面板不夺焦(ADR-0056 第 2 条),所以不挂 NSPopover(它的内容窗要成为 key,点日历会把 Vela 顶到前台)。
/// 内容是鼠标可操作的 graphical DatePicker:点月箭头、点日子全程鼠标;选了日子经 `onPick` 回控制器写账
final class TodoDatePickerPanel: NSPanel {
    var onPick: (@MainActor (Date) -> Void)?
    var onClear: (@MainActor () -> Void)?
    private let initial: Date

    /// `initial` 是打开时草稿上的日子(那条的到期,没有就今天);回调由控制器在建好后接
    init(initial: Date) {
        self.initial = initial
        super.init(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300),
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false // Vela 平时不在前台,小面板要一直看得见
        isReleasedWhenClosed = false
        level = .floating // 待办面板(.normal 或置顶一档)之上
        contentView = NSHostingView(rootView: TodoDatePickerPanelContent(initial: initial, panel: self))
    }
}

extension TodoDatePickerPanel: DatePanelShowing {
    /// 摆到待办面板窗(anchor)的右沿,垂直居中对齐,不越出屏幕可见框
    func show(rightOf anchor: NSRect) {
        var origin = NSPoint(x: anchor.maxX + 8, y: anchor.midY - frame.height / 2)
        if let visible = NSScreen.main?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - frame.width - 8)
            origin.y = min(max(origin.y, visible.minY + 8), visible.maxY - frame.height - 8)
        }
        setFrameOrigin(origin)
        orderFrontRegardless() // 不夺焦
        DispatchQueue.main.async { self.invalidateShadow() }
    }
}

/// 「挑日期」小面板的内容:graphical DatePicker + 清除;第 2 层浮层(浮在待办面板的玻璃上,DESIGN.md「Elevation & Depth」)
struct TodoDatePickerPanelContent: View {
    @State private var draft: Date
    /// 面板本体:选了日子 / 清除从这转给控制器接的回调
    let panel: TodoDatePickerPanel

    init(initial: Date, panel: TodoDatePickerPanel) {
        _draft = State(initialValue: initial)
        self.panel = panel
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            DatePicker("到期日", selection: $draft, displayedComponents: [.date])
                .datePickerStyle(.graphical)
                .labelsHidden()
                .onChange(of: draft) { _, new in panel.onPick?(new) }
            Button("清除到期") { panel.onClear?() }
                .font(DesignTokens.Typography.label)
        }
        .padding(DesignTokens.Spacing.md)
        .modifier(RaisedGlassCard())
    }
}

/// 导出与导入用的系统存取面板。用户在菜单里点的,这时 Vela 到前台
@MainActor
enum TodoFilePanels {
    static func save() -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "vela-todos.json"
        panel.allowedContentTypes = [.json]
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func open() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }
}
