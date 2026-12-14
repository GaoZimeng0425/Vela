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
}

/// 清单里一条规则的名字:种类 + 对象(按键类的对象就是它管什么的说明)
public struct AlwaysRuleLabel: Sendable, Equatable {
    public let kind: String
    public let target: String

    public init(kind: String, target: String) {
        self.kind = kind
        self.target = target
    }
}
