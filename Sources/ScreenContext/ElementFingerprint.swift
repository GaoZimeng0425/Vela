import Foundation

/// 元素指纹(ADR-0057 决定 3,照 Loupe `ElementFingerprint` 的分数表):
/// 钉住的元素在界面变了之后 ref 失效,按它的特征在属主应用的焦点窗口里现场重找,唯一命中才改绑。
/// 指纹是钉的时候存的:角色、开发者标识、标签、父链角色(从应用到钉住节点)。
/// 纯值类型与纯函数,单测直接打打分表
struct ElementFingerprint: Equatable, Sendable {
    /// AX 角色(候选角色不同直接出局)
    let role: String
    /// 开发者标识(系统生成的「_NS:31」与菜单动作名过滤掉,见 `stableIdentifier`)
    let identifier: String?
    /// 钉时读到的标签(口径随钉的路径:链钉是 PointLabel 口径,框选钉是元素表口径)
    let label: String
    /// 从应用到钉住节点的父链角色(链上现成的 roles 反转,含钉住那级)
    let pathRoles: [String]

    /// 过线 = 标识或标签层面的命中,不能只靠角色与位置(Loupe `confidentScore` 同款)
    static let confidentScore = 40
    /// 唯一 = 最高分减第二名 ≥10,同分一律不绑——改绑的是动作目标,绑错的代价比不绑大
    static let uniquenessMargin = 10
    /// 打分的加项(方案定的四项;Loupe 的文字 +40 与 subrole +2 没进表:Vela 的指纹只有这四件)
    static let identifierScore = 100
    static let labelScore = 50
    static let pathScore = 10

    init(role: String, identifier: String?, label: String, pathRoles: [String]) {
        self.role = role
        self.identifier = Self.stableIdentifier(identifier)
        self.label = label
        self.pathRoles = pathRoles
    }

    /// 这个角色是不是不存指纹的瞬态菜单角色(ADR-0057:菜单收起就该报失效,不重找)
    static func isMenuRole(_ role: String) -> Bool {
        ["AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem"].contains(role)
    }

    /// 一个候选与钉住指纹的打分,nil = 出局(不可能同一个元素):
    /// 角色不同出局;标识相同 +100、双方标识都有但不同出局;标签相同 +50(候选的标签口径
    /// 任一相等即算——钉的路径不同口径不同);父链角色后缀相等 +10。
    /// `candidateLabels` 是候选节点的全部标签口径(同一节点的不同取法,同一次 DFS 读零额外 IPC)
    static func matchScore(_ pinned: ElementFingerprint, candidateRole: String, candidateIdentifier: String?,
                           candidateLabels: [String], candidatePathRoles: [String]) -> Int? {
        guard candidateRole == pinned.role else { return nil }
        var score = 0
        if let identifier = pinned.identifier {
            if candidateIdentifier == identifier {
                score += identifierScore
            } else if candidateIdentifier != nil {
                return nil // 双方标识都有但不同:绝不可能是同一个元素
            }
        }
        if !pinned.label.isEmpty, candidateLabels.contains(pinned.label) {
            score += labelScore
        }
        if pathsMatch(pinned.pathRoles, candidatePathRoles) {
            score += pathScore
        }
        return score
    }

    /// 绑不绑(纯函数):过线 ≥`confidentScore` 且最高分减第二名 ≥`uniquenessMargin`。
    /// 返回胜者在候选里的下标;不过线、不唯一、或全是出局(nil)→ nil。
    /// 只有一个过线的候选不算「不唯一」——第二名是空(没有竞争者)时直接绑
    static func bindingIndex(of scores: [Int?]) -> Int? {
        let scored = scores.enumerated().compactMap { index, score -> (index: Int, score: Int)? in
            score.map { (index, $0) }
        }
        let confident = scored.filter { $0.score >= confidentScore }
        guard let top = confident.max(by: { $0.score < $1.score }) else { return nil }
        guard let runnerUp = confident.filter({ $0.index != top.index }).map(\.score).max() else {
            return top.index // 唯一过线的候选:没有第二名可比,绑
        }
        guard top.score - runnerUp >= uniquenessMargin else { return nil }
        return top.index
    }

    /// 父链角色后缀相等(纯函数):深元素记短路径时,短者与长者尾部对得上就算
    static func pathsMatch(_ a: [String], _ b: [String]) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let shorter = a.count <= b.count ? a : b
        let longer = a.count <= b.count ? b : a
        return Array(longer.suffix(shorter.count)) == shorter
    }

    /// 标识的稳定化(Loupe 同款):空串与系统生成的(`_` 开头、UUID)丢掉,菜单动作名(`menuAction:`)丢掉——
    /// macOS 把它们报在开发者标识的位置,但没有人设过它们,重找时会去找一个不存在的标识
    static func stableIdentifier(_ identifier: String?) -> String? {
        guard let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, !trimmed.hasPrefix("_"), UUID(uuidString: trimmed) == nil,
              !isActionName(trimmed) else {
            return nil
        }
        return trimmed
    }

    /// 「标识」其实是一个动作名(如 `menuAction:`、`terminate:`):SwiftUI 给每个菜单项的都是它
    static func isActionName(_ identifier: String) -> Bool {
        identifier.range(of: #"^[A-Za-z_][A-Za-z0-9_]*:([A-Za-z_][A-Za-z0-9_]*:)*$"#, options: .regularExpression) != nil
    }
}
