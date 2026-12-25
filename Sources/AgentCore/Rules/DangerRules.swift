import Foundation

/// 高危动作:发消息、删除、付款。按会按到的控件名、应用的快捷键、聊天软件的回车认。
/// 按应用记;放行后执行前再裁决一次(界面可能已经变了)。没有「始终允许」
public struct DangerRule: GateRule {
    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        // 控件那条在前:卡上能写出按的是哪个按钮
        let found = [control(call, scene), shortcut(call, scene), chat(call, scene)].compactMap { $0 }
        var seen: Set<String> = []
        let asks = found.filter { seen.insert($0.kind.key).inserted }
        return asks.isEmpty ? .pass : .ask(asks)
    }

    // MARK: - 控件

    /// 这次调用会不会按到控件:左键点击、带 ref 的打字(聚焦失败会真点控件中心)、回车(默认按钮)、空格(焦点控件)
    private static func pressesControl(_ call: ToolCall) -> Bool {
        switch call.name {
        case "click": return (call.string("button") ?? "left") == "left"
        case "type_text": return call.string("ref")?.trimmingCharacters(in: .whitespaces).isEmpty == false
        case "press_key":
            guard let chord = GateKeys.chord(of: call) else { return false }
            return GateKeys.isEnterLike(chord) || chord.mainKeyCode == KeyChord.namedKeys["space"]
        default: return false
        }
    }

    /// 输入框、列表行与单元格、标签页、复选框、单选钮不算;窗口与应用的标题不是按钮
    private static let ignoredRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXRow", "AXCell", "AXTabButton",
        "AXCheckBox", "AXRadioButton", "AXWindow", "AXApplication",
    ]

    private func control(_ call: ToolCall, _ scene: GateScene) -> GateAsk? {
        guard Self.pressesControl(call) else { return nil }
        let controls = scene.controls()
        for (index, control) in controls.enumerated() {
            guard !control.isTextInput, !Self.ignoredRoles.contains(control.role),
                  let kind = DangerWords.kind(of: control.label) else { continue }
            // 纯文字要自己或上两级里有能按的才算
            if control.role == "AXStaticText", !controls[index...].prefix(3).contains(where: \.pressable) { continue }
            let app = App(bundleID: control.bundleID ?? scene.bundleID, name: control.appName ?? scene.appName)
            return Self.ask(kind, in: app) {
                "要在「\(app.title)」里点「\(DangerWords.display(control.label))」吗?这会\($0)"
            }
        }
        return nil
    }

    // MARK: - 快捷键与聊天软件

    private func shortcut(_ call: ToolCall, _ scene: GateScene) -> GateAsk? {
        guard let chord = GateKeys.chord(of: call) else { return nil }
        let modifiers = Set(chord.modifiers)
        let app = App(bundleID: scene.bundleID, name: scene.appName)
        let question: (String) -> String = { "要在「\(app.title)」里按 \(chord.description) 吗?这会\($0)" }
        let trashes: [Set<KeyChord.Modifier>] = [[.command], [.command, .shift], [.command, .option]]
        if scene.bundleID == "com.apple.finder", chord.mainKeyCode == KeyChord.namedKeys["delete"], trashes.contains(modifiers) {
            return Self.ask(.delete, in: app, question)
        }
        if scene.bundleID == "com.apple.mail", chord.mainKeyCode == KeyChord.letterKeys["d"], modifiers == [.command, .shift] {
            return Self.ask(.send, in: app, question)
        }
        return nil
    }

    /// 聊天软件:回车即发(只按着 Shift 的是换行);打带换行的字同理
    private func chat(_ call: ToolCall, _ scene: GateScene) -> GateAsk? {
        guard scene.bundleID.map(ChatApps.isChat) == true else { return nil }
        let app = App(bundleID: scene.bundleID, name: scene.appName)
        if let chord = GateKeys.chord(of: call), GateKeys.isEnterLike(chord), Set(chord.modifiers) != [.shift] {
            return Self.ask(.send, in: app) { "要在「\(app.title)」里按回车吗?这会\($0)" }
        }
        if call.name == "type_text", call.string("text")?.contains(where: \.isNewline) == true {
            return Self.ask(.send, in: app) { "要往「\(app.title)」里打带换行的字吗?换行会\($0)" }
        }
        return nil
    }

    // MARK: - 合成

    /// 按在哪个应用上:键用 bundle id,没有退回应用名;文案用清洗过的名字
    private struct App {
        let key: String
        let title: String
        let isBrowser: Bool

        init(bundleID: String?, name: String?) {
            let id = bundleID.flatMap { $0.isEmpty ? nil : $0 }
            let cleaned = DangerWords.display(AppName.clean(name))
            key = id ?? (cleaned.isEmpty ? "unknown" : cleaned.lowercased())
            title = cleaned.isEmpty ? id ?? "当前应用" : cleaned
            isBrowser = id.map(ChatApps.isBrowser) ?? false
        }
    }

    private static func ask(_ kind: DangerKind, in app: App, _ question: (String) -> String) -> GateAsk {
        let (name, verb) = switch kind {
        case .send: ("send", "发消息")
        case .delete: ("delete", "删除")
        case .pay: ("pay", "付款")
        }
        let id = "\(name):\(app.key)"
        let scope = "在「\(app.title)」里\(verb)" + (app.isBrowser ? "(这个浏览器里的所有网站)" : "")
        return GateAsk(ruleID: id, kind: GateClass(key: id, scope: scope), question: question(verb), recheck: true)
    }
}
