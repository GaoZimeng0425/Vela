import Foundation

/// 「始终允许」清单里的一条(ADR-0025):键是清单与匹配用的写法(就是那一类的 `GateClass.key`),
/// 范围说明是给用户看的——审批卡上点之前、设置页撤销之前看到的都是它
public struct AlwaysRule: Sendable, Equatable, Hashable, Codable {
    public let key: String
    public let scope: String

    public init(key: String, scope: String) {
        self.key = key
        self.scope = scope
    }
}

extension GateClass {
    /// 「始终允许」= 同类以后都不问
    var always: AlwaysRule { AlwaysRule(key: key, scope: scope) }
}

/// 清单里一条规则的名字:种类 + 对象
public struct AlwaysRuleLabel: Sendable, Equatable {
    public let kind: String
    public let target: String

    public init(kind: String, target: String) {
        self.kind = kind
        self.target = target
    }

    /// 带对象的几类:键的前缀 → 种类
    private static let named = [(RunShortcutRule.prefix, "快捷指令"), (MCPToolRule.prefix, "工具"),
                                (PluginActionRule.prefix, "插件动作"), (CalendarWriteRule.prefix, "日程"),
                                (SandboxFolders.writeKeyPrefix, "可写目录")]
    private static let plain: [String: AlwaysRuleLabel] = [
        "script": AlwaysRuleLabel(kind: "命令", target: "普通命令"),
        "script-fetch": AlwaysRuleLabel(kind: "命令", target: "装软件包、跑容器和下载来的代码、改工具设置"),
        "script-run": AlwaysRuleLabel(kind: "命令", target: "运行脚本文件或代码"),
        "script-kill": AlwaysRuleLabel(kind: "命令", target: "结束进程"),
        "script-push": AlwaysRuleLabel(kind: "命令", target: "git push(不含强推、删分支)"),
        "script-ui": AlwaysRuleLabel(kind: "命令", target: "能操作别的应用的脚本"),
        TerminalEnterRule.id: AlwaysRuleLabel(kind: "按键", target: "在终端里按回车"),
        GateClass.quit.key: AlwaysRuleLabel(kind: "应用", target: GateClass.quit.scope),
        ReadImageRule.key: AlwaysRuleLabel(kind: "读图", target: ReadImageRule.scope),
        ForegroundRule.key: AlwaysRuleLabel(kind: "前台", target: ForegroundRule.scope),
    ]

    /// 清单里的键怎么给人看(设置页用)。不认识的键原样给
    public static func describe(_ key: String) -> AlwaysRuleLabel {
        for (prefix, kind) in named where key.hasPrefix(prefix) {
            return AlwaysRuleLabel(kind: kind, target: String(key.dropFirst(prefix.count)))
        }
        return plain[key] ?? AlwaysRuleLabel(kind: "其他", target: key)
    }
}
