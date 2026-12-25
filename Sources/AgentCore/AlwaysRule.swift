import Foundation

/// 「始终允许」清单里的一条(ADR-0025):键是清单与匹配用的写法(规则 id;run_script 是「run-script:<命令头>」),
/// 范围说明是给用户看的——审批卡上点之前、设置页撤销之前看到的都是它(「命令头「git status」」「快捷指令「倒计时」」)。
public struct AlwaysRule: Sendable, Equatable, Hashable, Codable {
    public let key: String
    public let scope: String

    public init(key: String, scope: String) {
        self.key = key
        self.scope = scope
    }

    /// 跑命令的键与规则 id 的前缀;后面是命令头(清单里的键)或命令原文(规则 id)
    static let scriptPrefix = "run-script:"
}

/// 清单里一条规则的名字:种类 + 对象(按键类的对象就是它管什么的说明)
public struct AlwaysRuleLabel: Sendable, Equatable {
    public let kind: String
    public let target: String

    public init(kind: String, target: String) {
        self.kind = kind
        self.target = target
    }

    /// 带对象的几类:键的前缀 → 种类(后面是命令头 / 应用名 / 快捷指令名 / 图片所在文件夹)。
    /// `foreground:` 是按应用记的旧键,对不上现在的键,只认出来给用户撤销
    private static let named = [("foreground:", "前台操作"), (QuitAppRule.prefix, "退出应用"), (RunShortcutRule.prefix, "快捷指令"),
                                (ReadImageRule.prefix, "读图文件夹"), (AlwaysRule.scriptPrefix, "脚本")]
    private static let plain: [String: AlwaysRuleLabel] = [
        "terminal-enter": AlwaysRuleLabel(kind: "按键", target: "在终端里按回车"),
        "cmd-q": AlwaysRuleLabel(kind: "按键", target: "⌘Q 退出应用"),
        ForegroundRule.key: AlwaysRuleLabel(kind: "前台", target: ForegroundRule.scope),
    ]

    /// 清单里的键怎么给人看(设置页用)。不认识的键原样给
    public static func describe(_ key: String) -> AlwaysRuleLabel {
        for (prefix, kind) in named where key.hasPrefix(prefix) {
            let target = String(key.dropFirst(prefix.count))
            return AlwaysRuleLabel(kind: kind, target: prefix == "foreground:" ? "\(target)(旧的,已不生效)" : target)
        }
        return plain[key] ?? AlwaysRuleLabel(kind: "其他", target: key)
    }
}
