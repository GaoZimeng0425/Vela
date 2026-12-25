import Foundation

/// 名字进卡与规则 id 的那两条共用:缺名字、过长、带换行/不可见字符的直接拒,不让用户对着看不全的名字点放行
private enum NamedCall {
    enum Name {
        case ok(String)
        case refused(String)
    }

    static func name(of call: ToolCall, missing: String, hidden: String, tooLong: String) -> Name {
        guard let name = call.string("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return .refused(missing) }
        guard !GateText.hasHiddenCharacters(name) else { return .refused(hidden) }
        guard name.count <= GateText.maxNameLength else { return .refused(tooLong) }
        return .ok(name)
    }
}

/// 退出应用:同意记到「退出」整类;始终允许按应用名
public struct QuitAppRule: GateRule {
    static let prefix = "quit-app:"

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard call.name == "quit_app" else { return .pass }
        switch NamedCall.name(of: call, missing: "quit_app 缺少应用名",
                              hidden: "应用名里有换行或不可见字符,面板无法如实展示,已拒绝", tooLong: "quit_app 应用名过长") {
        case .refused(let reason): return .reject(reason)
        case .ok(let name):
            let id = Self.prefix + name.lowercased()
            return .ask([GateAsk(ruleID: id, kind: .quit, always: AlwaysRule(key: id, scope: "退出应用「\(name.lowercased())」"),
                                 question: "退出「\(name)」?有未保存内容时应用会自己提示保存")])
        }
    }
}

/// 快捷指令可含「运行 Shell 脚本」,能力等价执行命令;按名字记(所有快捷指令共用一类等于全部放开)
public struct RunShortcutRule: GateRule {
    static let prefix = "run-shortcut:"

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard call.name == "run_shortcut" else { return .pass }
        switch NamedCall.name(of: call, missing: "run_shortcut 缺少快捷指令名",
                              hidden: "快捷指令名里有换行或不可见字符,面板无法如实展示,已拒绝", tooLong: "run_shortcut 快捷指令名过长") {
        case .refused(let reason): return .reject(reason)
        case .ok(let name):
            let id = Self.prefix + name
            let scope = "快捷指令「\(name)」"
            return .ask([GateAsk(ruleID: id, kind: GateClass(key: id, scope: scope), always: AlwaysRule(key: id, scope: scope),
                                 question: "快捷指令「\(name)」可能包含 Shell 脚本等动作,放行执行?")])
        }
    }
}

/// 把图片文件发给视觉模型要放行;始终允许按图片所在文件夹(解析过符号链接的真实路径)。
/// 路径不收的、显示不下或带不可见字符的直接拒
public struct ReadImageRule: GateRule {
    static let prefix = "read-image:"
    /// 图片路径长度上限:一条路径用不着更长,不跟着命令的上限走
    static let maxPathLength = 400

    public init() {}

    public func judge(_ call: ToolCall, in scene: GateScene) -> GateJudgement {
        guard call.name == "read_image" else { return .pass }
        let raw = call.string("file") ?? ""
        let url: URL
        switch ImageFilePath.resolve(raw) {
        case .invalid(let reason): return .reject(reason)
        case .file(let resolved): url = resolved
        }
        let path = url.path
        guard !GateText.hasHiddenCharacters(raw), !GateText.hasHiddenCharacters(path) else {
            return .reject("图片路径里有换行或不可见字符,放行卡无法如实展示,已拒绝")
        }
        guard path.count <= Self.maxPathLength else {
            return .reject("图片路径太长(\(path.count) 字,上限 \(Self.maxPathLength)),放行卡无法完整展示,已拒绝")
        }
        let folder = url.deletingLastPathComponent().path
        let id = Self.prefix + folder
        return .ask([GateAsk(ruleID: id, kind: GateClass(key: "read-image", scope: "读图片,不分文件夹"),
                             always: AlwaysRule(key: id, scope: "读图文件夹「\(folder)」"),
                             question: "把这张图片发给视觉模型识别?", detail: path)])
    }
}
