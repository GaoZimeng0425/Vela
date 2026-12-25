import AgentCore
import AppKit
@preconcurrency import ApplicationServices
import Foundation

// MARK: - 门控要看的控件(ADR-0025 第 9 节:高危动作按会按到的控件名认)

/// 只读:不钉、不进 ref 表。都是同步 AX IPC,有预算;查不到就是空
extension AXSnapshotter {
    static let gateBudget: Duration = .milliseconds(250)
    /// 自己加向上两级
    static let gateDepth = 3

    public func controls(at point: CGPoint, in pid: pid_t) -> [GateControl] {
        let deadline = ContinuousClock.now.advanced(by: Self.gateBudget)
        // 不要求应用的普通窗口盖住该点:伸出窗口的右键菜单、桌面菜单里的「移到废纸篓」也要认
        guard !FrontmostApp.isSelf(pid),
              let hit = LivePointHitTest.element(at: point, pid: pid) else { return [] }
        return Self.gateChain(from: hit, pid: pid, deadline: deadline)
    }

    public func focusedControl(in pid: pid_t) -> GateControl? {
        focused(in: pid, attribute: kAXFocusedUIElementAttribute)
    }

    public func defaultButton(in pid: pid_t) -> GateControl? {
        guard !FrontmostApp.isSelf(pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, LivePointHitTest.messagingTimeout)
        guard let window = Self.copyElement(app, kAXFocusedWindowAttribute),
              let button = Self.copyElement(window, kAXDefaultButtonAttribute) else { return nil }
        return Self.gateChain(from: button, pid: pid, depth: 1, deadline: .now.advanced(by: Self.gateBudget)).first
    }

    private func focused(in pid: pid_t, attribute: String) -> GateControl? {
        guard !FrontmostApp.isSelf(pid) else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, LivePointHitTest.messagingTimeout)
        guard let element = Self.copyElement(app, attribute) else { return nil }
        return Self.gateChain(from: element, pid: pid, depth: 1, deadline: .now.advanced(by: Self.gateBudget)).first
    }

    /// 元素自己与上面几级,由近到远
    static func gateChain(from element: AXUIElement, pid: pid_t, depth: Int = gateDepth,
                          deadline: ContinuousClock.Instant) -> [GateControl] {
        let reader = LivePointReader(expired: { ContinuousClock.now > deadline })
        let app = NSRunningApplication(processIdentifier: pid)
        var controls: [GateControl] = []
        var node: AXUIElement? = element
        while let current = node, controls.count < depth, let info = reader.info(current) {
            // 网页里的按钮文字常只在纯文字节点的值里;这里只为认词,纯文字的值读一下
            let label = info.label.isEmpty && info.role == kAXStaticTextRole
                ? PointLabel.first(of: [copyString(current, kAXValueAttribute)]) : info.label
            controls.append(GateControl(
                role: info.role, label: label, isTextInput: SnapshotBuilder.textInputRoles.contains(info.role),
                pressable: info.pressable || advertisesPress(current),
                bundleID: app?.bundleIdentifier, appName: app?.localizedName))
            node = controls.count < depth ? reader.parent(current) : nil
        }
        return controls
    }

    private static func advertisesPress(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return false }
        return (names as? [String])?.contains(kAXPressAction as String) ?? false
    }
}

extension AXSnapshotter {
    /// 带 ref 的控件:活的读不到、或名字是空的,退回快照里记下的角色与名字
    static func filled(_ live: [GateControl], role: String, label: String) -> [GateControl] {
        let first = live.first
        guard first?.label.isEmpty != false, !label.isEmpty else { return live }
        let snapshot = GateControl(role: role, label: label, isTextInput: SnapshotBuilder.textInputRoles.contains(role),
                                   pressable: first?.pressable ?? true, bundleID: first?.bundleID, appName: first?.appName)
        return [snapshot] + live.dropFirst()
    }
}

extension ActionTarget {
    /// 这次调用会按到的控件,由近到远。带 ref 按元素,带坐标按真正接到点击的应用,按键查默认按钮或焦点控件
    public func controls(for call: ToolCall, elements: any ElementResolving) -> [GateControl] {
        let landing = current().app?.pid
        if call.name == "press_key" {
            guard let pid = landing, let chord = call.string("key").flatMap(KeyChord.parse) else { return [] }
            let space = chord.mainKeyCode == KeyChord.namedKeys["space"]
            // 回车两处都看:网页、Electron 的弹窗没有默认按钮
            let pressed = space ? [elements.focusedControl(in: pid)]
                : [elements.defaultButton(in: pid), elements.focusedControl(in: pid)]
            return pressed.compactMap { $0 }
        }
        if let ref = call.string("ref")?.trimmingCharacters(in: .whitespaces), !ref.isEmpty {
            return elements.element(for: ref)?.gateControls() ?? []
        }
        guard call.name == "click", let x = call.number("x"), let y = call.number("y") else { return [] }
        let point = CGPoint(x: x, y: y)
        let pid = CoordinateOwnership.clickPID(at: point, wantsForeground: ForegroundRequest.isRequested(call),
                                               landing: landing, frontmost: frontmostPID())
        return pid.map { elements.controls(at: point, in: $0) } ?? []
    }
}
