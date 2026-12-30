@preconcurrency import ApplicationServices
import CoreGraphics
import Testing
@testable import ScreenContext

/// 指点(ADR-0019):屏幕点 → 控件 → 钉进本会话的 ref 表。
@Suite("Pointing", .timeLimit(.minutes(5)))
struct PointingTests {
    // MARK: - 钉住的 ref

    @Test("pin:表里已有沿用原号,表外发新号;钉住的跨 commit 保号")
    func pinKeepsRefAcrossCommits() {
        var allocator = RefAllocator<String>()
        #expect(allocator.refs(for: ["a", "b"]) == ["e1", "e2"])
        #expect(allocator.pin("b") == "e2")
        #expect(allocator.pin("z") == "e3")
        #expect(allocator.refs(for: ["a"]) == ["e1"]) // 本轮 b、z 都不在 DFS 里
        #expect(allocator.refs(for: ["b", "z"]) == ["e2", "e3"]) // 没被淘汰
    }

    @Test("unpinAll:不在屏上的不再保号,也不复活旧号")
    func unpinNeverReusesRefs() {
        var allocator = RefAllocator<String>()
        #expect(allocator.pin("z") == "e1")
        #expect(allocator.refs(for: []) == [])
        allocator.unpinAll()
        #expect(allocator.refs(for: ["z"]) == ["e2"])
    }

    @Test("unpin(of:):单个解钉,别的钉住的不动;旧号照样不复活")
    func unpinSingleKeepsOthersPinned() {
        var allocator = RefAllocator<String>()
        #expect(allocator.pin("a") == "e1")
        #expect(allocator.pin("b") == "e2")
        allocator.unpin(of: "a")
        #expect(allocator.refs(for: ["b"]) == ["e2"]) // b 还钉着
        allocator.unpin(of: "b")
        #expect(allocator.refs(for: ["a"]) == ["e3"]) // e1 不复活:计数器单调
    }

    // MARK: - 钉住表(双归属)

    /// 句柄替身:表只按 ref 与归属记账,元素本体对它不透明
    private func brief(_ id: String) -> PinnedEntry {
        PinnedEntry(handle: AXElementHandle(element: AXUIElementCreateSystemWide(), pid: 1, summary: id, isTextInput: false),
                    role: "AXButton", label: id)
    }

    @Test("钉住表双归属:两批钉同一个 ref,放掉一批另一批仍在表;最后一批走了才整条摘出")
    func pinTableSharesRefAcrossOwners() {
        var table = PointingPinTable()
        table.pin(ref: "e1", owner: 1, brief: brief("删除"))
        table.pin(ref: "e1", owner: 2, brief: brief("删除")) // 同一个元素再钉:添归属
        table.pin(ref: "e2", owner: 2, brief: brief("发送"))
        #expect(Set(table.entries.keys) == ["e1", "e2"])
        #expect(table.entries["e1"]?.owners == [1, 2])

        var dropped = table.release(1)
        #expect(dropped.isEmpty) // e1 还被批 2 钉着
        #expect(Set(table.entries.keys) == ["e1", "e2"])

        dropped = table.release(2)
        #expect(dropped.map(\.ref).sorted() == ["e1", "e2"]) // 两批都走了:整条摘出
        #expect(table.isEmpty)
    }

    @Test("钉住表:放掉没钉过的批是无害的空放;放一批不动别的批钉的别的 ref")
    func pinTableReleaseIsolation() {
        var table = PointingPinTable()
        table.pin(ref: "e1", owner: 1, brief: brief("甲"))
        table.pin(ref: "e2", owner: 2, brief: brief("乙"))
        let dropped = table.release(3) // 没钉过的批
        #expect(dropped.isEmpty && Set(table.entries.keys) == ["e1", "e2"])
        #expect(table.release(1).map(\.ref) == ["e1"]) // 只摘自己的
        #expect(Set(table.entries.keys) == ["e2"])
    }

    // MARK: - 升到控件

    /// 内存树:id → (节点信息, 父节点 id)。记录读过哪些节点。
    final class FakeTree: PointTreeReading {
        let nodes: [String: (info: PointNodeInfo, parent: String?)]
        private(set) var reads: [String] = []
        init(_ nodes: [String: (info: PointNodeInfo, parent: String?)]) { self.nodes = nodes }
        private(set) var roleReads = 0
        private(set) var parentReads = 0
        /// 读满这么多次后让 shouldStop 生效(模拟慢应用耗尽预算)
        var budget = Int.max
        var exhausted: Bool { roleReads + reads.count >= budget }
        func role(_ node: String) -> String? { roleReads += 1; return nodes[node]?.info.role }
        func info(_ node: String) -> PointNodeInfo? { reads.append(node); return nodes[node]?.info }
        func parent(_ node: String) -> String? { parentReads += 1; return nodes[node]?.parent }
    }

    private func node(_ role: String, _ label: String = "", pressable: Bool = false) -> PointNodeInfo {
        PointNodeInfo(role: role, label: label, pressable: pressable)
    }

    @Test("落在按钮里的文字上:升到按钮")
    func climbsFromTextToButton() {
        let tree = FakeTree([
            "text": (node("AXStaticText", "删除"), "button"),
            "button": (node("AXButton", "删除"), "window"),
            "window": (node("AXWindow"), nil),
        ])
        let hit = PointResolver.control(from: "text", reader: tree)
        #expect(hit?.node == "button")
        #expect(hit?.info.role == "AXButton")
    }

    @Test("网页可点 div(可按的 group)算控件")
    func pressableGroupIsControl() {
        let tree = FakeTree([
            "img": (node("AXImage"), "div"),
            "div": (node("AXGroup", "打开会话", pressable: true), nil),
        ])
        #expect(PointResolver.control(from: "img", reader: tree)?.node == "div")
    }

    @Test("最多升两级:三级外才有控件则留在命中点")
    func climbsAtMostTwoLevels() {
        let tree = FakeTree([
            "text": (node("AXStaticText", "标题"), "g1"),
            "g1": (node("AXGroup"), "g2"),
            "g2": (node("AXGroup"), "button"),
            "button": (node("AXButton", "卡片"), nil),
        ])
        #expect(PointResolver.control(from: "text", reader: tree)?.node == "text")
        #expect(!tree.reads.contains("button"))
    }

    @Test("坐标点击改走 AXPress 只认按下即等价的角色:画布、行、单元格、滑块、输入框交回真点击")
    func coordinatePressRolesAreNarrow() {
        for role in ["AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXTab"] {
            #expect(PointResolver.coordinatePressRoles.contains(role))
        }
        let positional = ["AXGroup", "AXImage", "AXStaticText", "AXRow", "AXCell", "AXSlider"]
        for role in positional + Array(SnapshotBuilder.textInputRoles) {
            #expect(!PointResolver.coordinatePressRoles.contains(role))
        }
    }

    @Test("命中的本就是控件:不读父节点")
    func controlHitStays() {
        let tree = FakeTree([
            "link": (node("AXLink", "文档"), "group"),
            "group": (node("AXGroup"), nil),
        ])
        #expect(PointResolver.control(from: "link", reader: tree)?.node == "link")
        #expect(tree.reads == ["link"])
    }

    @Test("隐私:落在富文本编辑器深处的文字上 → 指的是该输入框,绝不读出里面打的字")
    func textInsideEditorResolvesToEditor() {
        let tree = FakeTree([
            "draft": (node("AXStaticText", "我正在写的草稿"), "g1"),
            "g1": (node("AXGroup"), "g2"),
            "g2": (node("AXGroup"), "g3"),
            "g3": (node("AXGroup"), "editor"),
            "editor": (node("AXTextArea", "消息"), "window"),
            "window": (node("AXWindow"), nil),
        ])
        let hit = PointResolver.control(from: "draft", reader: tree)
        #expect(hit?.node == "editor")
        #expect(hit?.info.label == "消息")
        #expect(!tree.reads.contains("draft")) // 草稿节点的文字一次都没读
    }

    @Test("超预算:向上找的途中耗尽 → 无结果")
    func budgetExhaustedMidClimb() {
        let tree = FakeTree([
            "text": (node("AXStaticText", "x"), "g1"),
            "g1": (node("AXGroup"), "g2"),
            "g2": (node("AXGroup"), nil),
        ])
        tree.budget = 2
        #expect(PointResolver.control(from: "text", reader: tree, shouldStop: { tree.exhausted }) == nil)
    }

    @Test("落在窗口/应用本体上:无结果(交给坐标兜底)")
    func windowIsUnresolved() {
        let tree = FakeTree(["window": (node("AXWindow"), nil)])
        #expect(PointResolver.control(from: "window", reader: tree) == nil)
    }

    @Test("超预算:无结果")
    func budgetExceeded() {
        let tree = FakeTree(["text": (node("AXStaticText", "x"), "button"), "button": (node("AXButton", "x"), nil)])
        #expect(PointResolver.control(from: "text", reader: tree, shouldStop: { true }) == nil)
    }

    // MARK: - 取节点链(ADR-0050 选择器)

    @Test("链:命中文字沿父链读到应用根,最深在前;各级角色标题(窗口写标题、应用写应用名);默认层级 = 爬级规则会选的那级")
    func chainWalksToAppRoot() {
        let tree = FakeTree([
            "text": (node("AXStaticText", "删除"), "button"),
            "button": (node("AXButton", "删除"), "group"),
            "group": (node("AXGroup"), "window"),
            "window": (node("AXWindow"), "app"),
            "app": (node("AXApplication"), nil),
        ])
        let frames = ["text": CGRect(x: 0, y: 0, width: 8, height: 8),
                      "button": CGRect(x: 0, y: 0, width: 40, height: 20),
                      "group": CGRect(x: 0, y: 0, width: 100, height: 100),
                      "window": CGRect(x: 0, y: 0, width: 500, height: 400)]
        let found = PointResolver.chain(
            from: "text", appName: "备忘录", windowFrame: frames["window"],
            reader: tree,
            frame: { frames[$0] },
            title: { _, role in role == "AXWindow" ? "未命名" : "" },
            appRoot: { nil },
            same: { $0 == $1 })
        let chain = found?.chain
        #expect(chain?.roles == ["AXStaticText", "AXButton", "AXGroup", "AXWindow", "AXApplication"])
        #expect(chain?.labels == ["删除", "删除", "", "未命名", "备忘录"])
        #expect(chain?.defaultIndex == 1) // 命中部件升到按钮:不滚轮点一下,钉到的与原图钉相同
        #expect(chain?.frames[0] == frames["text"] && chain?.frames[1] == frames["button"]
            && chain?.frames[2] == frames["group"] && chain?.frames[3] == frames["window"]
            && chain?.frames[4] == CGRect.zero) // 应用根的框读不出,记零框
        #expect(chain?.windowFrame == frames["window"] && chain?.appName == "备忘录")
    }

    @Test("链:父链断了由应用根兜底补上;默认层级跟着爬级规则(命中输入框里的文字 → 输入框那级)")
    func chainFallsBackToAppRootAndInputDefault() {
        let tree = FakeTree([
            "draft": (node("AXStaticText", "我正在写的草稿"), "g1"),
            "g1": (node("AXGroup"), "editor"),
            "editor": (node("AXTextArea", "消息"), nil), // 父链到这里断了(窗口那级没读到)
            "app": (node("AXApplication"), nil), // 应用根由 appRoot 兜底补上
        ])
        let found = PointResolver.chain(
            from: "draft", appName: "备忘录", windowFrame: nil,
            reader: tree,
            frame: { _ in CGRect(x: 0, y: 0, width: 10, height: 10) },
            title: { _, _ in "" },
            appRoot: { "app" },
            same: { $0 == $1 })
        #expect(found?.chain.roles == ["AXStaticText", "AXGroup", "AXTextArea", "AXApplication"])
        #expect(found?.chain.defaultIndex == 2) // 指的是输入框(既有规则),不是文字
        #expect(found?.chain.labels == ["我正在写的草稿", "", "消息", "备忘录"])
    }

    @Test("命中窗口本体:整链没有(与原图钉同口径,交给没认出兜底)")
    func chainOnWindowBody() {
        let tree = FakeTree(["window": (node("AXWindow"), "app")])
        let found = PointResolver.chain(
            from: "window", appName: "x", windowFrame: nil,
            reader: tree,
            frame: { _ in nil }, title: { _, _ in "" }, appRoot: { nil }, same: { $0 == $1 })
        #expect(found == nil)
    }

    @Test("父链成环的畸形树:到硬上限整链作废,不空转(parent 只读上限次数上下)")
    func chainOnParentCycleReturnsNil() {
        // a → b → c → a:父链成环,永远走不到根
        let tree = FakeTree([
            "a": (node("AXGroup"), "b"),
            "b": (node("AXGroup"), "c"),
            "c": (node("AXGroup"), "a"),
        ])
        let found = PointResolver.chain(
            from: "a", appName: "x", windowFrame: nil,
            reader: tree,
            frame: { _ in CGRect(x: 0, y: 0, width: 10, height: 10) },
            title: { _, _ in "" }, appRoot: { nil }, same: { $0 == $1 })
        #expect(found == nil)
        // 钉住「32」这个取舍:上界写字面量。42 = 链 32 + 到顶检查 1 + control 自己的爬级 8(输入框搜索 6 + 升控件 2)+ 余量 1;
        // 改 maxChainDepth 的话这里要跟着人改
        #expect(tree.parentReads <= 42)
    }

    @Test("父链上限的边界:正好 32 级的正常树完整;33 级整链作废")
    func chainDepthBoundary() {
        func deepTree(_ parents: Int) -> FakeTree {
            // 命中是按钮(爬级零消费),父链 n0…n(parents−1),末端是应用根(parent nil)
            var nodes: [String: (info: PointNodeInfo, parent: String?)] = [:]
            for i in 0..<parents {
                nodes["n\(i)"] = (node(i == parents - 1 ? "AXApplication" : "AXGroup"),
                                  i == parents - 1 ? nil : "n\(i + 1)" as String?)
            }
            nodes["hit"] = (node("AXButton", "按钮"), "n0")
            return FakeTree(nodes)
        }
        func chain(of tree: FakeTree) -> (nodes: [String], chain: ProbedChain)? {
            PointResolver.chain(
                from: "hit", appName: "深树", windowFrame: nil,
                reader: tree,
                frame: { _ in CGRect(x: 0, y: 0, width: 10, height: 10) },
                title: { _, _ in "" }, appRoot: { nil }, same: { $0 == $1 })
        }
        // 命中 + 31 父 = 32 级:上限之内,链完整、应用根在末位
        let full = chain(of: deepTree(31))
        #expect(full?.chain.roles.count == 32 && full?.chain.roles.last == "AXApplication")
        #expect(full?.chain.defaultIndex == 0)
        // 命中 + 32 父 = 33 级:超上限,到顶仍未到根,整链回 nil
        let over = chain(of: deepTree(32))
        #expect(over == nil)
    }

    @Test("钉住与记号的人读口径(ADR-0050):应用级写应用「名」、窗口级写窗口「标题」,不落成 other「…」")
    func displayTextMatchesLevels() {
        #expect(AXSnapshot.Element.displayText(role: "AXApplication", label: "", appName: "Safari") == "应用「Safari」")
        #expect(AXSnapshot.Element.displayText(role: "AXWindow", label: "起始页", appName: "Safari") == "窗口「起始页」")
        #expect(AXSnapshot.Element.displayText(role: "AXButton", label: "登录", appName: "Safari") == "button「登录」")
    }

    @Test("面包屑的中文角色名(给人读的;模型读的 shortRole 照旧英文):应用级「应用」、输入框各角色统一「输入框」、词表外「其他」")
    func chineseRoleNames() {
        #expect(AXSnapshot.Element.chineseRole("AXApplication") == "应用")
        #expect(AXSnapshot.Element.chineseRole("AXWindow") == "窗口")
        #expect(AXSnapshot.Element.chineseRole("AXButton") == "按钮")
        #expect(AXSnapshot.Element.chineseRole("AXCheckBox") == "复选框")
        #expect(AXSnapshot.Element.chineseRole("AXTextField") == "输入框")
        #expect(AXSnapshot.Element.chineseRole("AXTextArea") == "输入框") // 输入框各角色与 shortRole 同一归一
        #expect(AXSnapshot.Element.chineseRole("AXMenuBar") == "菜单栏")
        #expect(AXSnapshot.Element.chineseRole("AXWikiEntry") == "其他") // 词表外的自定义角色不漏原文
        #expect(AXSnapshot.Element.shortRole("AXButton") == "button") // 英文短名不动
        // 全覆盖:译名表与封闭词表一一对应——词表加角色忘加译名,面包屑会静默落「其他」,在这里红
        #expect(Set(AXSnapshot.Element.chineseNames.keys) == AXSnapshot.Element.knownRoles)
        // 「应用」「窗口」两处同名钉在一起:chineseRole 与 displayText 各自硬编码,改一头另一头要红
        #expect(AXSnapshot.Element.displayText(role: "AXApplication", label: "", appName: "X")
            .hasPrefix(AXSnapshot.Element.chineseRole("AXApplication")))
        #expect(AXSnapshot.Element.displayText(role: "AXWindow", label: "T", appName: "X")
            .hasPrefix(AXSnapshot.Element.chineseRole("AXWindow")))
    }

    // MARK: - 钉任意层级(ADR-0050;真 AX 的查链测不动,这里走批号守卫与表)

    @Test("钉任意层级:批号守卫照旧(没登记的批钉不了);应用根钉成 AXApplication + 应用名;退批摘表")
    func pinAnyLevelRespectsGeneration() throws {
        let snapshotter = self.snapshotter()
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        // 没登记批号:钉不了
        #expect(snapshotter.pin(element: AXUIElementCreateApplication(9_999), pid: 9_999, role: "AXApplication",
                                label: "Safari", appName: "Safari", generation: 7, until: deadline) == nil)
        snapshotter.beginPointingBatch(7)
        let pinned = try #require(snapshotter.pin(element: AXUIElementCreateApplication(9_999), pid: 9_999,
                                                  role: "AXApplication", label: "Safari", appName: "Safari",
                                                  generation: 7, until: deadline))
        #expect(pinned.role == "AXApplication" && pinned.label == "Safari" && pinned.appName == "Safari")
        #expect(snapshotter.element(for: pinned.ref)?.role == "AXApplication") // 立即可用,不等下一次快照
        #expect(snapshotter.element(for: pinned.ref)?.summary == "应用「Safari」") // click/type 回执与远端 proto 显示的口径,不落成 other「Safari」
        snapshotter.releasePointing(7)
        #expect(snapshotter.element(for: pinned.ref) == nil) // 退批摘表
    }

    // MARK: - 标签与隐私

    @Test("标签:title → description → value → placeholder,折成单行,截 60 字符")
    func labelOrderAndCleanup() {
        #expect(PointLabel.make(title: "", desc: "删除\n这条", value: "v", placeholder: "p") == "删除 这条")
        #expect(PointLabel.make(title: "", desc: "", value: "", placeholder: "搜索") == "搜索")
        #expect(PointLabel.make(title: String(repeating: "长", count: 100), desc: "", value: "", placeholder: "").count == 60)
    }

    @Test("隐私:AXValue 只对值即状态的控件读;输入框、文字、标题、链接、单元格都不读;窗口不读标题")
    func privacyAttributes() {
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
                     "AXStaticText", "AXHeading", "AXLink", "AXCell", "AXGroup", "AXUnknown", "AXFooCustom"] {
            #expect(!PointNodeInfo.labelAttributes(forRole: role).contains("AXValue"), "\(role)")
        }
        for role in ["AXSlider", "AXCheckBox", "AXPopUpButton"] {
            #expect(PointNodeInfo.labelAttributes(forRole: role).contains("AXValue"), "\(role)")
        }
        #expect(PointNodeInfo.labelAttributes(forRole: "AXWindow").isEmpty)
    }

    // MARK: - 批号生命周期(AXSnapshotter;真 AX 的查找测不动,这里只走登记、退号与搜索句柄的清理)

    /// 假快照器:树读取注入(一个可命中的按钮),焦点窗口注入(不真发 AX)
    private func snapshotter() -> AXSnapshotter {
        AXSnapshotter(
            reader: { _ in (AXNodeInfo(role: "AXButton", title: "删除", frame: CGRect(x: 0, y: 0, width: 20, height: 20)), []) },
            focusedWindow: { _ in AXUIElementCreateApplication(9_999) })
    }

    @Test("批号生命周期:开批登记、退一批只退那批;退干净之后才轮到搜索句柄的清理")
    func pointingBatchLifecycle() {
        let snapshotter = self.snapshotter()
        snapshotter.beginPointingBatch(1)
        snapshotter.beginPointingBatch(2)
        #expect(snapshotter.livePointingBatches == [1, 2])
        snapshotter.releasePointing(2)
        #expect(snapshotter.livePointingBatches == [1]) // 只退那一批
        snapshotter.releasePointing(1)
        #expect(snapshotter.livePointingBatches.isEmpty)
    }

    @Test("全部收尾后搜索句柄照旧被清:还有批开着就不清(号不堵清理,失效的号不再存在)")
    func searchedHandlesClearedWhenAllBatchesRetired() throws {
        let snapshotter = self.snapshotter()
        let search = snapshotter.findControls(matching: "删除", pid: 9_999, budget: .seconds(1))
        let ref = try #require(search.elements.first?.ref) // 假树命中一个可交互元素
        #expect(snapshotter.element(for: ref) != nil) // 搜索句柄进表保活
        // 还有一批开着:钉表虽空,清理不动
        snapshotter.beginPointingBatch(1)
        snapshotter.releasePointing(2) // 退另一批(没登记过的,无害)
        #expect(snapshotter.livePointingBatches == [1])
        #expect(snapshotter.element(for: ref) != nil)
        // 全收尾:钉表空 + 没有开着的批,搜索句柄一并清(旧全放的清场语义)
        snapshotter.releasePointing(1)
        #expect(snapshotter.livePointingBatches.isEmpty)
        #expect(snapshotter.element(for: ref) == nil)
    }
}
