import AgentCore
import ComputerUse
import Foundation
import ScreenContext

/// scroll:竖向滚动。默认不动真鼠标、不切前台:先设滚动条,没有滚动条的定向发滚轮;
/// 要了前台才走老路(切过去、挪鼠标、滚)。
public struct ScrollTool: AgentTool {
    public let name = "scroll"
    public let description = "滚动。传 ref 或 x/y 指定滚哪里,不传滚目标应用的焦点窗口。默认在后台做,不动鼠标"
    public let parameters: [ToolParam] = [
        ToolParam(type: "number", name: "dy", description: "行数,正=向上滚,负=向下滚(±60 以内)"),
        ToolParam(type: "string", name: "ref", description: "在哪个元素上滚(可省)", required: false),
        ToolParam(type: "number", name: "x", description: "横坐标(可省)", required: false),
        ToolParam(type: "number", name: "y", description: "纵坐标(可省)", required: false),
        foregroundParam,
    ]

    private let poster: EventSynthesizing
    private let elements: any ElementResolving
    /// 票 C3:显示器并集(注入点;默认=活动显示器布局,越界拒收用)
    private let screens: @Sendable () -> CGRect
    private let foreground: ForegroundGuard
    private let background: any BackgroundActing
    private let frontmostPID: @Sendable () async -> pid_t?
    private let pointOwnerPID: @Sendable (CGPoint) -> pid_t?
    private let windowCovers: @Sendable (pid_t, CGPoint) -> Bool

    public init(poster: EventSynthesizing, elements: any ElementResolving = EmptyElementTable(),
                screens: (@Sendable () -> CGRect)? = nil, foreground: ForegroundGuard = .inactive,
                background: any BackgroundActing = NoBackgroundActions(),
                frontmostPID: (@Sendable () async -> pid_t?)? = nil,
                pointOwnerPID: (@Sendable (CGPoint) -> pid_t?)? = nil,
                windowCovers: (@Sendable (pid_t, CGPoint) -> Bool)? = nil) {
        self.poster = poster
        self.elements = elements
        self.screens = screens ?? ScreenGeometry.liveUnion
        self.foreground = foreground
        self.background = background
        self.frontmostPID = frontmostPID ?? ClickTool.frontmostForeignPID
        self.pointOwnerPID = pointOwnerPID ?? CoordinateOwnership.ownerPID(at:)
        self.windowCovers = windowCovers ?? { PidWindows.covers(pid: $0, point: $1) }
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let dy = call.number("dy"), abs(dy) <= 60, dy != 0 else {
            return .failure("scroll 需要 dy 行数(±60 以内,非 0)")
        }
        var point: CGPoint?
        var owner: pid_t?
        var handle: (any UIElementHandle)?
        if let ref = nonEmpty(call.string("ref")) {
            // ADR-0057:解析 ref 走 operationalElement——钉住的句柄死了且带指纹时现场重找(唯一命中才改绑)
            guard let found = elements.operationalElement(for: ref) else { return staleRef(ref) }
            handle = found
            guard let frame = found.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
            point = CGPoint(x: frame.midX, y: frame.midY)
            owner = found.ownerPID
        } else if let x = call.number("x"), let y = call.number("y") {
            point = CGPoint(x: x, y: y)
        }
        // 票 C3:越出显示器并集的坐标直接拒(显示器布局已变/幻觉坐标)
        if let point {
            let union = screens()
            if !union.isInfinite, !union.contains(point) {
                return ToolResult(effect: .rejected, detail: "坐标 (\(Int(point.x)),\(Int(point.y))) 在当前所有屏幕的范围之外(显示器布局可能已变)——重新 look 或换个目标")
            }
        }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        if ForegroundRequest.isRequested(call) { return notingRefound(await scrollInForeground(dy, point: point, owner: owner), handle: handle) }
        switch await foreground.route(owner: owner) {
        case .refused(let refusal):
            return refusal
        case .front:
            var pid = owner ?? point.flatMap(pointOwnerPID)
            if pid == nil { pid = await frontmostPID() }
            return notingRefound(await scrollQuietly(dy, point: point, pid: pid), handle: handle)
        case .background(let app):
            if let point, !windowCovers(app.pid, point) {
                return ToolResult(effect: .rejected,
                                  detail: "没有执行:(\(Int(point.x)),\(Int(point.y))) 不在目标应用自己的窗口里——窗口可能最小化、在别的桌面或已经挪走;重新 look 或用 ref,确实只能前台做才带 foreground=true")
            }
            return notingRefound(await scrollQuietly(dy, point: point, pid: app.pid), handle: handle)
        }
    }

    /// 不动真鼠标:滚动条 → 定向滚轮。没给位置时滚目标应用焦点窗口的中心
    private func scrollQuietly(_ dy: Double, point: CGPoint?, pid: pid_t?) async -> ToolResult {
        let failure = ToolResult(effect: .rejected,
                                 detail: "没有执行:后台滚不动这里。传 ref 或坐标指到可滚的区域再试;确实只能前台做,才带 foreground=true")
        guard let pid else { return failure }
        var target = point
        if target == nil { target = await background.focusedWindowCenter(pid: pid) }
        guard let target else { return failure }
        if let done = await background.scrollBar(pid: pid, at: target, dyLines: dy) { return done }
        guard await poster.targetedScroll(pid: pid, x: target.x, y: target.y, dyLines: dy) else { return failure }
        return ToolResult(effect: .delivered,
                          detail: "已在后台发送滚动 \(Int(dy)) 行(没有回执:看下一轮观察确认;没动再考虑 foreground=true)")
    }

    private func scrollInForeground(_ dy: Double, point: CGPoint?, owner: pid_t?) async -> ToolResult {
        if let refusal = await foreground.prepare(owner: owner) { return refusal }
        if let point {
            if let refusal = foreground.refuseIfPointNotOnTarget(point, owner: owner) { return refusal }
            _ = await poster.moveMouse(x: point.x, y: point.y)
            try? await Task.sleep(for: .milliseconds(40))
        } else if let refusal = foreground.refuseIfPointerNotOverTarget() {
            return refusal // 没给位置、鼠标下不是落点应用的窗口:滚的会是别人
        }
        let ok = await poster.scroll(dyLines: dy)
        // CGEvent 无回执 → delivered;发送失败 = 确定未投递 → rejected
        return ok ? ToolResult(effect: .delivered, detail: "已滚动 \(Int(dy)) 行")
            : ToolResult(effect: .rejected, detail: "滚动失败")
    }
}
