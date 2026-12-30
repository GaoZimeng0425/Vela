import AgentCore
import Foundation
import Testing
@testable import ComputerUse

/// 后台打字的各条分支(内存假件,不碰任何应用):任何「可能已经落上」的情况都不补第二次
@Suite("后台打字", .timeLimit(.minutes(5)))
struct BackgroundTextWriterTests {
    final class Field: BackgroundTextElement, @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        var subroleName: String?
        var roleName: String? = "AXTextArea"
        var acceptsSelected = true
        var acceptsValue = true
        var acceptsKeys = true
        /// 写选区 / 整写本身报失败(AXError 非 success)
        var failsSelected = false
        var failsValue = false
        /// 写请求超时(kAXErrorCannotComplete):写不写得上照 accepts / lateReads
        var timesOutSelected = false
        var timesOutValue = false
        /// 第二次读值起变成它(应用自己改了内容)
        var changesTo: String?
        private var reads = 0
        /// 选区写入「慢半拍」:再读这么多次之后才看得见
        var lateReads = 0
        private var pending: String?
        private var range: NSRange?
        private(set) var writes: [String] = []

        init(_ text: String?) { self.text = text }

        func role() -> String? { roleName }
        func subrole() -> String? { subroleName }
        var selection: String?
        func selectedText() -> String? { selection }
        func value() -> String? {
            lock.withLock {
                reads += 1
                if reads > 1, let changesTo { text = changesTo }
                if let late = pending {
                    if lateReads == 0 {
                        text = late
                        pending = nil
                    } else {
                        lateReads -= 1
                    }
                }
                return text
            }
        }

        func setSelectedText(_ new: String) -> AXWriteResult {
            lock.withLock {
                writes.append("selected")
                guard !failsSelected else { return .failed }
                if acceptsSelected {
                    if lateReads > 0 { pending = (text ?? "") + new } else { text = text.map { $0 + new } }
                }
                return timesOutSelected ? .timedOut : .written
            }
        }

        func setValue(_ new: String) -> AXWriteResult {
            lock.withLock {
                writes.append("value")
                guard !failsValue else { return .failed }
                if acceptsValue { text = new }
                return timesOutValue ? .timedOut : .written
            }
        }

        func keys(_ new: String) {
            lock.withLock {
                writes.append("keys")
                if acceptsKeys { text = text.map { $0 + new } }
            }
        }

        func selectedRange() -> NSRange? { range }
        func setSelectedRange(_ new: NSRange) { range = new }
    }

    struct System: BackgroundTextSystem {
        var field: Field?
        var hostile = false
        func focusedElement(pid: pid_t) -> (any BackgroundTextElement)? { field }
        func isAXHostile(pid: pid_t) -> Bool { hostile }
    }

    struct Poster: EventSynthesizing {
        let field: Field?
        var sends = true
        var secureInputActive: Bool { false }
        var canPostEvents: Bool { true }
        func pressKeyChord(_ key: String) async -> Bool { false }
        func click(x: Double, y: Double, button: String, clickCount: Int) async -> Bool { false }
        func moveMouse(x: Double, y: Double) async -> Bool { false }
        func scroll(dyLines: Double) async -> Bool { false }
        func targetedText(_ text: String, pid: pid_t) async -> Bool {
            guard sends else { return false }
            field?.keys(text)
            return true
        }
    }

    private func type(_ text: String, into field: Field?, hostile: Bool = false, sends: Bool = true) async -> ToolResult {
        await BackgroundTextWriter(system: System(field: field, hostile: hostile), poster: Poster(field: field, sends: sends))
            .type(text, pid: 1)
    }

    @Test("没有焦点、密码框:不写")
    func noFocusAndSecure() async {
        #expect(await type("a", into: nil).effect == .rejected)
        let secure = Field("")
        secure.subroleName = "AXSecureTextField"
        #expect(await type("a", into: secure).effect == .rejected)
        #expect(secure.writes.isEmpty)
        // role 就写着密码框的、读不到角色的同样拒
        for role in ["AXSecureTextField", nil] as [String?] {
            let field = Field("")
            field.roleName = role
            #expect(await type("a", into: field).effect == .rejected)
            #expect(field.writes.isEmpty)
        }
    }

    @Test("写请求超时当成可能写了:读回核对,看不出就说不准,绝不再发键盘事件")
    func writeTimedOut() async {
        let late = Field("x")
        late.timesOutSelected = true
        late.lateReads = 3
        #expect(await type("ab", into: late).effect == .confirmed)
        #expect(late.writes == ["selected"])

        let silent = Field("x")
        silent.timesOutSelected = true
        silent.acceptsSelected = false
        let result = await type("ab", into: silent)
        #expect(result.effect == .uncertain && result.detail.contains("别直接再打一遍"))
        #expect(silent.writes == ["selected"])

        let empty = Field("")
        empty.failsSelected = true
        empty.timesOutValue = true
        empty.acceptsValue = false
        #expect(await type("ab", into: empty).effect == .uncertain)
        #expect(empty.writes == ["selected", "value"])
    }

    @Test("后台逐键发送不收控制字符与制表符", arguments: ["a\tb", "a\u{0F}", "a\u{1B}", "a\u{7F}", "a\u{85}"])
    func controlCharactersNotTyped(text: String) async {
        let field = Field("x")
        #expect(await type(text, into: field, hostile: true).effect == .rejected)
        #expect(field.writes.isEmpty)
    }

    @Test("目标是 Vela 自己:不写、不全选、不碰菜单与滚动条")
    func neverOwnProcess() async {
        let own = ProcessInfo.processInfo.processIdentifier
        let field = Field("x")
        let writer = BackgroundTextWriter(system: System(field: field), poster: Poster(field: field))
        #expect(await writer.type("a", pid: own).effect == .rejected)
        #expect(await writer.selectAll(pid: own) == nil)
        #expect(field.writes.isEmpty && field.selectedRange() == nil)
        let touched = Touched()
        let actions = LiveBackgroundActions(writer: writer, menu: { _, _ in touched.add("menu"); return nil },
                                            bar: { _, _, _ in touched.add("bar"); return nil })
        _ = await actions.pressMenuShortcut("cmd+c", pid: own)
        _ = await actions.scrollBar(pid: own, at: .zero, dyLines: 1)
        #expect(touched.all.isEmpty)
        #expect(!CGEventPoster.addressable(own))
        #expect(CGEventPoster.addressable(1))
    }

    final class Touched: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var all: [String] { lock.withLock { items } }
    }

    @Test("没带 ref、框里原来有字:结果写明原来几个字、接在后面还是替换了选区")
    func existingTextNoted() async {
        func run(_ field: Field, note: Bool) async -> String {
            await BackgroundTextWriter(system: System(field: field), poster: Poster(field: field))
                .type("ab", pid: 1, noteExisting: note).detail
        }
        #expect(await run(Field("旧内容"), note: true).contains("输入框里原来就有 3 字,这次接在后面"))
        let selected = Field("旧内容")
        selected.selection = "内容"
        #expect(await run(selected, note: true).contains("原来就有 3 字,这次替换了选区"))
        #expect(await !run(Field(""), note: true).contains("原来就有"))
        #expect(await !run(Field("旧"), note: false).contains("原来就有"))
    }

    @Test("写选区成功:confirmed;读不到值:delivered,且不再补")
    func selectedWrite() async {
        let field = Field("x")
        #expect(await type("ab", into: field).effect == .confirmed)
        #expect(field.writes == ["selected"])
        let blind = Field(nil)
        #expect(await type("ab", into: blind).effect == .delivered)
        #expect(blind.writes == ["selected"])
    }

    @Test("慢半拍落上:等得到,不重复打")
    func lateLanding() async {
        let field = Field("")
        field.lateReads = 3
        #expect(await type("ab", into: field).effect == .confirmed)
        #expect(field.writes == ["selected"])
        #expect(field.value() == "ab")
    }

    @Test("选区写不进:空框整写;非空框走定向键盘")
    func fallbacks() async {
        let empty = Field("")
        empty.acceptsSelected = false
        #expect(await type("ab", into: empty).effect == .confirmed)
        #expect(empty.writes == ["selected", "value"])
        let filled = Field("x")
        filled.acceptsSelected = false
        #expect(await type("ab", into: filled).effect == .confirmed)
        #expect(filled.writes == ["selected", "keys"])
    }

    @Test("带换行不走键盘;键盘事件没发出去:报没执行")
    func notLanded() async {
        let newline = Field("x")
        newline.acceptsSelected = false
        let refused = await type("a\nb", into: newline)
        #expect(refused.effect == .rejected)
        #expect(refused.detail.contains("foreground=true"))
        #expect(newline.writes == ["selected"])
        let unsent = Field("x")
        unsent.acceptsSelected = false
        #expect(await type("ab", into: unsent, sends: false).effect == .rejected)
    }

    @Test("键盘事件发出去了但内容没变:说不准,不能报没执行(否则会再打一遍)")
    func sentButUnchanged() async {
        let dead = Field("x")
        dead.acceptsSelected = false
        dead.acceptsKeys = false
        let result = await type("ab", into: dead)
        #expect(result.effect == .uncertain)
        #expect(result.detail.contains("别直接再打一遍") && result.detail.contains("foreground=true"))
    }

    @Test("发键前补读在换行判断之前:前面的写已经落上就不报没执行")
    func lateReadBeforeNewline() async {
        let field = Field("x")
        field.changesTo = "xa\nb"
        #expect(await type("a\nb", into: field, hostile: true).effect == .confirmed)
        #expect(field.writes.isEmpty)
    }

    @Test("写报失败 = 没落上,接着试下一步;键盘发了值读不到是没有回执,没发出去是没执行")
    func failedWrites() async {
        let empty = Field("")
        empty.failsSelected = true
        #expect(await type("ab", into: empty).effect == .confirmed)
        #expect(empty.writes == ["selected", "value"])
        let blind = Field(nil)
        blind.failsSelected = true
        #expect(await type("ab", into: blind).effect == .delivered)
        #expect(blind.writes == ["selected", "keys"])
        let lost = Field(nil)
        lost.failsSelected = true
        #expect(await type("ab", into: lost, sends: false).effect == .rejected)
    }

    @Test("AX 写会假成功的应用:直接走键盘")
    func hostile() async {
        let field = Field("x")
        #expect(await type("ab", into: field, hostile: true).effect == .confirmed)
        #expect(field.writes == ["keys"])
    }

    @Test("全选:文本框读得到值才设选区并核对,否则交给别的办法")
    func selectAll() async {
        func writer(_ field: Field) -> BackgroundTextWriter {
            BackgroundTextWriter(system: System(field: field), poster: Poster(field: field))
        }
        let field = Field("好好")
        #expect(await writer(field).selectAll(pid: 1)?.effect == .confirmed)
        #expect(field.selectedRange() == NSRange(location: 0, length: 2))
        let table = Field("a")
        table.roleName = "AXTable"
        #expect(await writer(table).selectAll(pid: 1) == nil)
        #expect(await writer(Field(nil)).selectAll(pid: 1) == nil)
    }
}
