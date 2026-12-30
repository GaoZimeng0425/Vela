import AgentCore
import AppKit
import ComputerUse
import Foundation
import ScreenContext

/// click:优先按 ref 语义点击(AXPress / 输入框聚焦),失败或没 ref 才落到坐标点击;
/// 坐标点击也先 hit-test,落点是能按的控件就改走 AXPress。
public struct ClickTool: AgentTool {
    public let name = "click"
    public let description = "点击界面元素。优先传 ref(屏幕观察里的 [eN] 编号);观察里没有合适元素时才用坐标 x,y(屏幕点,左上为 0,0)。坐标默认在后台做:定向投递不动鼠标,目标应用不用在前台"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "ref", description: "元素编号,如 e3(推荐)", required: false),
        ToolParam(type: "number", name: "x", description: "横坐标(点;无 ref 时用)", required: false),
        ToolParam(type: "number", name: "y", description: "纵坐标(点;无 ref 时用)", required: false),
        ToolParam(type: "string", name: "button", description: "left(默认)或 right", required: false),
        ToolParam(type: "number", name: "count", description: "1=单击(默认) 2=双击", required: false),
        ToolParam(type: "boolean", name: "move_cursor", description: "true=切到目标应用、用真鼠标点击(要用户同意;他不让用前台时改用后台做法)。默认在后台做、不抢键鼠;只有确认后台没生效或工具说后台做不了才带", required: false),
    ]

    private let poster: EventSynthesizing
    private let elements: any ElementResolving
    /// 定向投递的目标进程(注入点;默认=动作时刻的前台他应用)
    private let frontmostPID: @Sendable () async -> pid_t?
    /// 票 C4:坐标属主(注入点;默认=最上层盖住该点的普通窗口,前台作回退)
    private let pointOwnerPID: @Sendable (CGPoint) -> pid_t?
    /// 票 C3:显示器并集(注入点;默认=活动显示器布局,越界拒收用)
    private let screens: @Sendable () -> CGRect
    /// 票 A-3:物理输入计数(注入点;默认=真人鼠标活动计数,竞争警示用)
    private let physical: @Sendable () -> Int64
    private let foreground: ForegroundGuard
    /// 目标在后台时,落点必须在它自己的窗口里(注入点)
    private let windowCovers: @Sendable (pid_t, CGPoint) -> Bool

    public init(
        poster: EventSynthesizing,
        elements: any ElementResolving = EmptyElementTable(),
        frontmostPID: (@Sendable () async -> pid_t?)? = nil,
        pointOwnerPID: (@Sendable (CGPoint) -> pid_t?)? = nil,
        screens: (@Sendable () -> CGRect)? = nil,
        physical: (@Sendable () -> Int64)? = nil,
        foreground: ForegroundGuard = .inactive,
        windowCovers: (@Sendable (pid_t, CGPoint) -> Bool)? = nil
    ) {
        self.windowCovers = windowCovers ?? { PidWindows.covers(pid: $0, point: $1) }
        self.foreground = foreground
        self.poster = poster
        self.elements = elements
        self.frontmostPID = frontmostPID ?? Self.frontmostForeignPID
        self.pointOwnerPID = pointOwnerPID ?? CoordinateOwnership.ownerPID(at:)
        self.screens = screens ?? ScreenGeometry.liveUnion
        self.physical = physical ?? PhysicalInput.liveCounter
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        let button = call.string("button") ?? "left"
        guard button == "left" || button == "right" else { return .failure("button 只能 left/right") }
        let count = Int(call.number("count") ?? 1)
        guard count == 1 || count == 2 else { return .failure("count 只能 1 或 2") }

        let wantForeground = ForegroundRequest.isRequested(call)
        let point: CGPoint
        let target: String
        var owner: pid_t?
        if let ref = nonEmpty(call.string("ref")) {
            // ADR-0057:解析 ref 走 operationalElement——钉住的句柄死了且带指纹时现场重找(唯一命中才改绑)
            guard let handle = elements.operationalElement(for: ref) else { return staleRef(ref) }
            let refound = handle.refoundByFingerprint ? "(按特征重找到)" : ""
            // 应用级的指向(ADR-0050 选择器)= 用户要在这个应用里干活:不能点,也别退到点屏幕中央
            if handle.role == "AXApplication" {
                return ToolResult(effect: .rejected,
                                  detail: "\(ref) 是应用级的指向,不能点;用 open_app 切到那个应用,再在里面找元素")
            }
            // 语义通道:左键单击优先 AXPress / 聚焦(不动鼠标,不怕坐标偏;不经前台,不切)
            // 要了前台的不走语义通道:要的就是真鼠标
            if button == "left", count == 1, !wantForeground {
                if handle.isTextInput, handle.focus() { return ToolResult(effect: .confirmed, detail: "已聚焦 \(ref) \(handle.summary)\(refound)") }
                if !handle.isTextInput {
                    switch handle.press() {
                    case .pressed:
                        return ToolResult(effect: .delivered, detail: "已点击 \(ref) \(handle.summary)\(refound)")
                    case .uncertain:
                        // 绝不补坐标点击:动作可能已入队,补一次就是双击
                        return ToolResult(effect: .uncertain, detail: "已触发 \(ref) \(handle.summary)\(refound)(应用响应慢,请看下一轮观察确认是否生效)")
                    case .unsupported:
                        break // 落到坐标点击
                    }
                }
            }
            guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
            point = CGPoint(x: frame.midX, y: frame.midY)
            target = "\(ref) \(handle.summary)\(refound)"
            owner = handle.ownerPID // 退回坐标点击:切到元素属主
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
            target = "(\(Int(x)),\(Int(y)))"
        } else {
            return .failure("click 需要 ref,或数字坐标 x/y")
        }
        // 票 C3:出了所有活动显示器的并集 = 坐标一定无效(旧布局截图的坐标/幻觉坐标),
        // 诚实拒绝而不是点到屏幕外
        let union = screens()
        if !union.isInfinite, !union.contains(point) {
            return ToolResult(effect: .rejected, detail: "坐标 \(target) 在当前所有屏幕的范围之外(可能来自显示器布局已变的旧截图)——重新 look 或换个目标")
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        let attempt = Attempt(point: point, target: target, button: button, count: count,
                              fromCoordinates: nonEmpty(call.string("ref")) == nil)
        if wantForeground {
            if let refusal = await foreground.prepare(owner: owner) { return refusal }
            if let refusal = foreground.refuseIfPointNotOnTarget(point, owner: owner) { return refusal }
            return await physicalClick(attempt)
        }
        switch await foreground.route(owner: owner) {
        case .refused(let refusal):
            return refusal
        case .front:
            // 票 C4:定向目标优先取**该点的属主**(坐标可能属于截图里非前台的可见窗口),
            // 解析不出(自家窗口盖住/浮动层)才回退前台。语义点击只在属主就是前台应用时做
            let front = await frontmostPID()
            let pid = CoordinateOwnership.clickPID(at: point, wantsForeground: false, landing: front,
                                                   frontmost: front, ownerPID: pointOwnerPID)
            return await quietClick(attempt, pid: pid, semantic: pid == front)
        case .background(let app):
            guard windowCovers(app.pid, point) else {
                return ToolResult(effect: .rejected,
                                  detail: "没有执行:\(target) 不在目标应用自己的窗口里——窗口可能最小化、在别的桌面或已经挪走;重新 look 或用 ref,确实只能前台做才带 move_cursor=true")
            }
            return await quietClick(attempt, pid: app.pid, semantic: true)
        }
    }

    private struct Attempt {
        let point: CGPoint
        let target: String
        let button: String
        let count: Int
        /// 模型给的是坐标(带 ref 的已经试过语义通道)
        let fromCoordinates: Bool
    }

    /// 不动真鼠标:落点 hit-test 命中能按的控件 → AXPress(截图坐标偏几像素也点得中);否则定向投递。
    /// 输入框不改道:点进输入框的位置决定光标落点,聚焦会丢掉它。定向投递无回执,绝不自动补真鼠标点击
    private func quietClick(_ attempt: Attempt, pid: pid_t?, semantic: Bool) async -> ToolResult {
        if semantic, attempt.fromCoordinates, attempt.button == "left", attempt.count == 1, let pid,
           let handle = elements.element(at: attempt.point, in: pid), !handle.isTextInput {
            switch handle.press() {
            case .pressed:
                return ToolResult(effect: .delivered, detail: "已点击 \(attempt.target) 处的 \(handle.summary)")
            case .uncertain:
                return ToolResult(effect: .uncertain,
                                  detail: "已触发 \(attempt.target) 处的 \(handle.summary)(应用响应慢,请看下一轮观察确认是否生效)")
            case .unsupported:
                break // 照原坐标点
            }
        }
        let inputBefore = physical()
        guard let pid, await poster.targetedClick(pid: pid, x: attempt.point.x, y: attempt.point.y,
                                                  button: attempt.button, clickCount: attempt.count) else {
            return ToolResult(effect: .rejected,
                              detail: "没有执行:后台点不到 \(attempt.target)。换个办法(用 ref);确实只能前台做,才带 move_cursor=true")
        }
        let verb = attempt.count == 2 ? "双击" : "点击"
        return Self.notingPhysicalInput(
            ToolResult(effect: .delivered,
                       detail: "已\(verb) \(attempt.target)(定向投递未动鼠标,没有回执:看下一轮观察;确认无效再传 move_cursor=true)"),
            since: inputBefore, expectedEvents: Self.expectedEvents(attempt.count), counter: physical)
    }

    private func physicalClick(_ attempt: Attempt) async -> ToolResult {
        let inputBefore = physical()
        let ok = await poster.click(x: attempt.point.x, y: attempt.point.y, button: attempt.button, clickCount: attempt.count)
        // CGEvent 无回执 → delivered;发送失败 = 确定未投递 → rejected
        let result = ok ? ToolResult(effect: .delivered, detail: "已\(attempt.count == 2 ? "双击" : "点击") \(attempt.target)")
            : ToolResult(effect: .rejected, detail: "点击失败")
        return Self.notingPhysicalInput(result, since: inputBefore, expectedEvents: Self.expectedEvents(attempt.count),
                                        counter: physical)
    }

    /// move + 每击 down/up(竞争检测扣除自报数)
    private static func expectedEvents(_ count: Int) -> Int64 { 1 + Int64(max(1, count)) * 2 }

    /// 动作期间检测到真人鼠标输入(计数增量减去自报事件数)→ 追加警示;
    /// 只诚实回报,不中断序列(票 A-3:竞争检测)。计数器经参数注入。
    static func notingPhysicalInput(_ result: ToolResult, since inputBefore: Int64, expectedEvents: Int64,
                                    counter: @Sendable () -> Int64) -> ToolResult {
        guard counter() - inputBefore - expectedEvents > 0 else { return result }
        return ToolResult(ok: result.ok,
                          detail: result.detail + "(注意:执行期间检测到你的鼠标活动,结果可能受影响)",
                          image: result.image, effect: result.effect)
    }

    /// 前台他应用 pid(定向投递目标;前台是 Vela 自身 → nil)。
    /// NSWorkspace 直读:Vela 是带 runloop 的 app,不踩 daemon 冻结坑(cua #5045)。
    static let frontmostForeignPID: @Sendable () async -> pid_t? = {
        let own = ProcessInfo.processInfo.processIdentifier
        return await MainActor.run {
            NSWorkspace.shared.frontmostApplication
                .flatMap { $0.processIdentifier != own ? $0.processIdentifier : nil }
        }
    }
}
