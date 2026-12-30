import AgentCore
import ComputerUse
import Foundation
import ScreenContext

/// 参数说明里的 foreground,打字、按键、滚动共用;措辞与提示词一致
let foregroundParam = ToolParam(
    type: "boolean", name: "foreground",
    description: "true=先切到目标应用、用真键盘鼠标做(要用户同意;他不让用前台时改用后台做法)。默认在后台做、不抢键鼠;只有确认后台没生效或工具说后台做不了才带",
    required: false)

/// type_text:打字。可带 ref 先把焦点移到那个输入框(AX 聚焦,不行就定向点它中心)。
public struct TypeTextTool: AgentTool {
    public let name = "type_text"
    public let description = "打字(插入文字)。传 ref 会先聚焦该输入框;不传则输入到当前焦点。要替换原内容先 press_key cmd+a。默认在后台做,目标应用不用在前台"
    public let parameters: [ToolParam] = [
        ToolParam(type: "string", name: "text", description: "要输入的完整文字"),
        ToolParam(type: "string", name: "ref", description: "目标输入框编号,如 e3(可省)", required: false),
        foregroundParam,
    ]

    private let typing: TextTyping
    private let elements: any ElementResolving
    private let poster: EventSynthesizing
    private let foreground: ForegroundGuard
    /// 前台他应用 pid(注入点;默认 NSWorkspace 直读,等属主到前台用)
    private let frontmostPID: @Sendable () async -> pid_t?

    public init(typing: TextTyping, elements: any ElementResolving = EmptyElementTable(), poster: EventSynthesizing = CGEventPoster(),
                foreground: ForegroundGuard = .inactive, frontmostPID: (@Sendable () async -> pid_t?)? = nil) {
        self.typing = typing
        self.elements = elements
        self.poster = poster
        self.foreground = foreground
        self.frontmostPID = frontmostPID ?? ClickTool.frontmostForeignPID
    }

    public func execute(_ call: ToolCall) async -> ToolResult {
        guard let text = call.string("text"), !text.isEmpty else {
            return .failure("type_text 缺少文字")
        }
        guard text.count <= 3000 else { return .failure("文字太长(\(text.count) 字,上限 3000)") }
        let ref = nonEmpty(call.string("ref"))
        var handle: (any UIElementHandle)?
        if let ref {
            // ADR-0057:解析 ref 走 operationalElement——钉住的句柄死了且带指纹时现场重找(唯一命中才改绑)
            guard let found = elements.operationalElement(for: ref) else { return staleRef(ref) }
            handle = found
        }
        if ForegroundRequest.isRequested(call) {
            return notingRefound(await typeInForeground(text, ref: ref, handle: handle), handle: handle)
        }
        switch await foreground.route(owner: handle?.ownerPID) {
        case .refused(let refusal):
            return refusal
        case .front:
            if let ref, let handle {
                if let refusal = await focus(handle, ref: ref, pid: handle.ownerPID) { return refusal }
                await settle(on: handle.ownerPID)
            }
            return notingRefound(await typeIfStillFront(text, owner: handle?.ownerPID), handle: handle)
        case .background(let app):
            if let ref, let handle, let refusal = await focus(handle, ref: ref, pid: app.pid) { return refusal }
            return notingRefound(await typeBehind(text, app: app, noteExisting: ref == nil), handle: handle)
        }
    }

    /// 注入之前再核一次:聚焦与等待的这段时间里用户可能已经切走,打进前台就打到别处了
    private func typeIfStillFront(_ text: String, owner: pid_t?) async -> ToolResult {
        switch await foreground.route(owner: owner) {
        case .front: await typing.type(text)
        case .background(let app): await typeBehind(text, app: app, noteExisting: owner == nil)
        case .refused(let refusal): refusal
        }
    }

    /// 后台打字:结果里写明打进了哪个应用
    private func typeBehind(_ text: String, app: FrontmostApp, noteExisting: Bool) async -> ToolResult {
        let result = await typing.type(text, inBackground: app.pid, noteExisting: noteExisting)
        let name = AppName.clean(app.localizedName ?? app.bundleID)
        guard result.ok, !name.isEmpty else { return result }
        return ToolResult(ok: result.ok, detail: "\(result.detail)(打进的是「\(name)」)", image: result.image,
                          effect: result.effect)
    }

    /// 聚焦输入框:AX 聚焦不行就定向点它中心再核对一次;还不行就不打(打进别处比打不进糟)。不动真鼠标
    private func focus(_ handle: any UIElementHandle, ref: String, pid: pid_t?) async -> ToolResult? {
        if handle.focus() { return nil }
        // 不是输入框的不点:点下去是按它(按钮、链接),不是聚焦
        guard handle.isTextInput else {
            return ToolResult(effect: .rejected, detail: "没有执行:\(ref) 这不是输入框。换成输入框的编号,或先 click 到要打字的地方再不带 ref 打")
        }
        guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
        guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
        var target = pid
        if target == nil { target = await frontmostPID() }
        if let target, await poster.targetedClick(pid: target, x: frame.midX, y: frame.midY, button: "left", clickCount: 1) {
            try? await Task.sleep(for: .milliseconds(100))
            if handle.focus() { return nil }
        }
        return ToolResult(effect: .rejected,
                          detail: "没有执行:焦点移不到 \(ref) 上。先换个办法(比如 click 它);确实只能前台做,才带 foreground=true")
    }

    /// 要了前台:切过去、聚焦(不行就真鼠标点中心)、打进前台
    private func typeInForeground(_ text: String, ref: String?, handle: (any UIElementHandle)?) async -> ToolResult {
        if let refusal = await foreground.prepare(owner: handle?.ownerPID) { return refusal }
        if let ref, let handle {
            if !handle.focus() {
                guard let frame = handle.currentFrame() else { return ToolResult(effect: .rejected, detail: "\(ref) 已不在屏幕上") }
                guard poster.canPostEvents else { return ToolResult(effect: .rejected, detail: "没有设备控制权限") }
                let center = CGPoint(x: frame.midX, y: frame.midY)
                if let refusal = foreground.refuseIfPointNotOnTarget(center, owner: handle.ownerPID) { return refusal }
                _ = await poster.click(x: frame.midX, y: frame.midY, button: "left", clickCount: 1)
            }
            await settle(on: handle.ownerPID)
        }
        switch await foreground.route(owner: handle?.ownerPID) {
        case .front: return await typing.type(text)
        case .refused(let refusal): return refusal
        case .background:
            return ToolResult(effect: .refused, detail: "用户切走了,目标应用已经不在前台,文字没有打,这一步没有执行")
        }
    }

    /// 票 D2(actionability 轮询代替固定睡):打字进的是前台应用,轮询等属主真到前台(≤1s,50ms 步)再注入。
    /// 等不到也照打(下一轮观察兜底);属主未知保留 80ms 宽限
    private func settle(on pid: pid_t?) async {
        if let pid {
            await Self.awaitFrontmost(pid: pid, timeout: .milliseconds(1000), frontmost: frontmostPID)
        } else {
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// 轮询等 pid 成为前台他应用(50ms 步);到点/取消即返回,不阻塞流水线(票 D2)。
    static func awaitFrontmost(pid: pid_t, timeout: Duration,
                               frontmost: @Sendable () async -> pid_t? = ClickTool.frontmostForeignPID) async {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await frontmost() == pid { return }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return } // 取消后别空转到 deadline(评审 P2-3)
        }
    }
}
