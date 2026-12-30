import Foundation
import Testing
@testable import ScreenContext

/// 元素指纹打分表(ADR-0057 决定 3,照 Loupe matchScore 的分数表):纯函数,变异验证过
/// (标识不同仍加分、同分也绑,两种故意改错各红过一次再还原)。
@Suite("ElementFingerprint", .timeLimit(.minutes(1)))
struct ElementFingerprintTests {
    /// 钉住的指纹:按钮「删除」,有标识,父链 应用›窗口›分组›按钮
    private func pinned(identifier: String? = "deleteButton", label: String = "删除",
                        role: String = "AXButton", pathRoles: [String] = ["AXApplication", "AXWindow", "AXGroup", "AXButton"]) -> ElementFingerprint {
        ElementFingerprint(role: role, identifier: identifier, label: label, pathRoles: pathRoles)
    }

    // MARK: 打分表

    @Test("角色不同出局(哪怕标识与标签全同)")
    func roleMismatchIsOut() {
        let score = ElementFingerprint.matchScore(
            pinned(), candidateRole: "AXCheckBox", candidateIdentifier: "deleteButton",
            candidateLabels: ["删除"], candidatePathRoles: ["AXApplication", "AXWindow", "AXGroup", "AXButton"])
        #expect(score == nil)
    }

    @Test("标识相同 +100(角色同是前提);分数只算一次,不是叠加")
    func identifierMatchAdds100() {
        let score = ElementFingerprint.matchScore(
            pinned(label: "完全不同的标签"), candidateRole: "AXButton", candidateIdentifier: "deleteButton",
            candidateLabels: ["别的"], candidatePathRoles: [])
        #expect(score == 100)
    }

    @Test("标识双方都有但不同:出局(宁可不绑也不能绑错)")
    func identifierMismatchIsOut() {
        let score = ElementFingerprint.matchScore(
            pinned(), candidateRole: "AXButton", candidateIdentifier: "anotherButton",
            candidateLabels: ["删除"], candidatePathRoles: pinned().pathRoles)
        #expect(score == nil)
    }

    @Test("钉的一侧没有标识:不因标识加减;候选有标识也不出局")
    func missingPinnedIdentifierNeutral() {
        let score = ElementFingerprint.matchScore(
            pinned(identifier: nil, label: "删除"), candidateRole: "AXButton",
            candidateIdentifier: "别的标识", candidateLabels: ["删除"],
            candidatePathRoles: pinned().pathRoles)
        #expect(score == 50 + 10) // 标签 +50、父链 +10,标识不参与
    }

    @Test("标签相同 +50;候选任一口径相等即算(钉的路径不同口径不同)")
    func labelMatchAdds50() {
        let score = ElementFingerprint.matchScore(
            pinned(identifier: nil), candidateRole: "AXButton", candidateIdentifier: nil,
            candidateLabels: ["别的口径", "删除"], candidatePathRoles: ["AXApplication", "AXWindow", "AXGroup", "AXButton"])
        #expect(score == 50 + 10)
    }

    @Test("父链角色后缀相等 +10:短路径与长路径尾部对得上就算;父链只加 10,不过 40 的线")
    func pathSuffixAdds10Only() {
        // 钉的路径比候选短(深元素记短路径):后缀相等
        let short = pinned(identifier: nil, pathRoles: ["AXGroup", "AXButton"])
        let score = ElementFingerprint.matchScore(
            short, candidateRole: "AXButton", candidateIdentifier: nil,
            candidateLabels: ["别的"], candidatePathRoles: ["AXApplication", "AXWindow", "AXGroup", "AXButton"])
        #expect(score == 10) // 只有父链:过不了 40 的线,照旧不绑
        // 后缀对不上:0 分(角色同,别的全没有)
        let none = ElementFingerprint.matchScore(
            pinned(identifier: nil, label: ""), candidateRole: "AXButton", candidateIdentifier: nil,
            candidateLabels: [], candidatePathRoles: ["AXApplication", "AXToolbar", "AXButton"])
        #expect(none == 0)
        // 空路径不比(没有上下文信息)
        let empty = ElementFingerprint.matchScore(
            pinned(identifier: nil, label: "", pathRoles: []), candidateRole: "AXButton", candidateIdentifier: nil,
            candidateLabels: [], candidatePathRoles: ["AXButton"])
        #expect(empty == 0)
    }

    // MARK: 过线与唯一性

    @Test("过线 ≥40 且唯一(最高分减第二名 ≥10)才绑;返回胜者下标")
    func bindsOnlyAboveLineAndUnique() {
        // 标签 + 父链 = 60,第二名 10:绑
        #expect(ElementFingerprint.bindingIndex(of: [10, 60, 10]) == 1)
        // 标识 100 一枝独秀:绑
        #expect(ElementFingerprint.bindingIndex(of: [nil, nil, 100]) == 2)
        // 全不过线:不绑
        #expect(ElementFingerprint.bindingIndex(of: [10, 10, nil]) == nil)
        // 过线但不唯一(50 与 45 差 5):不绑
        #expect(ElementFingerprint.bindingIndex(of: [50, 45]) == nil)
        // 同分:一律不绑(宁可不绑也不能绑错)
        #expect(ElementFingerprint.bindingIndex(of: [50, 50]) == nil)
        // 差恰好 10:算唯一
        #expect(ElementFingerprint.bindingIndex(of: [55, 45]) == 0)
        // 全出局:不绑
        #expect(ElementFingerprint.bindingIndex(of: [nil, nil]) == nil)
        // 空表:不绑
        #expect(ElementFingerprint.bindingIndex(of: []) == nil)
    }

    @Test("过线的门槛:40 分整过线,39 不过(必须标识或标签层面的命中)")
    func confidentBoundary() {
        #expect(ElementFingerprint.bindingIndex(of: [40]) == 0)
        #expect(ElementFingerprint.bindingIndex(of: [39]) == nil)
    }

    // MARK: 指纹的构造与过滤

    @Test("菜单角色不存指纹不重找(瞬态,菜单收起就该报失效)")
    func menuRolesAreNotTrackable() {
        for role in ["AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem"] {
            #expect(ElementFingerprint.isMenuRole(role))
        }
        for role in ["AXButton", "AXMenuItem2", "AXMenuButton", "AXWindow"] {
            #expect(!ElementFingerprint.isMenuRole(role))
        }
    }

    @Test("标识稳定化:系统生成的(_)与 UUID、菜单动作名丢掉;空白包边丢掉")
    func stableIdentifierFilters() {
        #expect(ElementFingerprint.stableIdentifier("deleteButton") == "deleteButton")
        #expect(ElementFingerprint.stableIdentifier(" _NS:31 ") == nil)
        #expect(ElementFingerprint.stableIdentifier(UUID().uuidString) == nil)
        #expect(ElementFingerprint.stableIdentifier("menuAction:") == nil)
        #expect(ElementFingerprint.stableIdentifier("terminate:") == nil)
        #expect(ElementFingerprint.stableIdentifier("") == nil)
        #expect(ElementFingerprint.stableIdentifier(nil) == nil)
        #expect(ElementFingerprint.stableIdentifier("toggle:") == nil) // 冒号结尾都是动作名(零段或多段都行)
        #expect(ElementFingerprint.stableIdentifier("delete.action") == "delete.action") // 不是动作名形状的照存
    }
}
