import Testing
@testable import HotkeyCenter

/// 按住手势纯逻辑(工单 18 / ADR-0012):全局组合键的按下 / 松开 / 时钟 tick → 会话热键事件。
/// 组合键由 KeyboardShortcuts 独占注册(别的软件收不到),这里只管「按住多久才算」。
struct HotkeyEngineTests {
    private func makeEngine(holdThresholdMs: UInt64 = 150) -> HotkeyEngine {
        HotkeyEngine(config: HotkeyEngine.Config(holdThresholdMs: holdThresholdMs))
    }

    private func kinds(_ events: [HotkeyEvent]) -> [HotkeyKind] {
        events.map(\.kind)
    }

    @Test("按住过阈值:到点的 tick 发按下,松开发松开")
    func holdConfirmsOnTick() {
        var engine = makeEngine()
        #expect(kinds(engine.keyDown(.dictation, at: 0)) == [])
        #expect(engine.nextDeadlineMs == 150)
        #expect(kinds(engine.tick(at: 149)) == [])
        #expect(kinds(engine.tick(at: 150)) == [.dictateDown])
        #expect(engine.nextDeadlineMs == nil)
        #expect(kinds(engine.keyUp(.dictation, at: 900)) == [.dictateUp])
    }

    @Test("阈值内松开 = 点按(只用来打断),不发按下")
    func quickReleaseIsTap() {
        var engine = makeEngine()
        _ = engine.keyDown(.agent, at: 0)
        #expect(kinds(engine.keyUp(.agent, at: 80)) == [.agentTap])
        #expect(kinds(engine.tick(at: 300)) == [])
    }

    @Test("tick 迟到:松开时已过阈值 → 先补按下再松开")
    func lateTickStillConfirms() {
        var engine = makeEngine()
        _ = engine.keyDown(.dictation, at: 0)
        #expect(kinds(engine.keyUp(.dictation, at: 400)) == [.dictateDown, .dictateUp])
    }

    @Test("任何更晚的事件都会先补确认到点的按下")
    func laterEventAdvancesPendingHold() {
        var engine = makeEngine()
        _ = engine.keyDown(.dictation, at: 0)
        #expect(kinds(engine.keyDown(.agent, at: 200)) == [.dictateDown])
    }

    @Test("阈值 0:按下立即确认")
    func zeroThresholdConfirmsImmediately() {
        var engine = makeEngine(holdThresholdMs: 0)
        #expect(kinds(engine.keyDown(.agent, at: 0)) == [.agentDown])
        #expect(kinds(engine.keyUp(.agent, at: 10)) == [.agentUp])
    }

    /// 全局组合键不会连发(Carbon 热键不重复,库在菜单原始按键模式下也丢弃连发),
    /// 所以「已按住又来按下」只能是松开丢了(录制框聚焦暂停、改绑等):补上松开,配对不断。
    @Test("已确认时又来按下 = 漏收了松开:先补松开,再算新的按下")
    func keyDownWhileConfirmedRepairsPairing() {
        var engine = makeEngine(holdThresholdMs: 0)
        #expect(kinds(engine.keyDown(.dictation, at: 0)) == [.dictateDown])
        #expect(kinds(engine.keyDown(.dictation, at: 5_000)) == [.dictateUp, .dictateDown])
        #expect(kinds(engine.keyUp(.dictation, at: 5_100)) == [.dictateUp])
    }

    @Test("待定时又来按下 = 阈值内的松开丢了:补点按,再重新待定")
    func keyDownWhilePendingRepairsAsTap() {
        var engine = makeEngine()
        _ = engine.keyDown(.agent, at: 0)
        #expect(kinds(engine.keyDown(.agent, at: 100)) == [.agentTap])
        #expect(engine.nextDeadlineMs == 250)
    }

    @Test("全部松开(改绑 / 清除组合时):已确认的补松开,待定的静默作罢")
    func releaseAllClosesHolds() {
        var engine = makeEngine()
        _ = engine.keyDown(.dictation, at: 0)
        _ = engine.tick(at: 150)
        _ = engine.keyDown(.agent, at: 200)
        #expect(kinds(engine.releaseAll(at: 260)) == [.dictateUp])
        #expect(engine.nextDeadlineMs == nil)
        #expect(kinds(engine.keyUp(.dictation, at: 300) + engine.keyUp(.agent, at: 300)) == [])
    }

    @Test("没有按下的松开不发任何事件")
    func strayKeyUpIsIgnored() {
        var engine = makeEngine()
        #expect(kinds(engine.keyUp(.agent, at: 0)) == [])
    }

    @Test("听写与 Agent 各自配对,互不干扰")
    func dictationAndAgentPairIndependently() {
        var engine = makeEngine(holdThresholdMs: 0)
        let events = engine.keyDown(.agent, at: 0) + engine.keyDown(.dictation, at: 10)
            + engine.keyUp(.dictation, at: 20) + engine.keyUp(.agent, at: 30)
        #expect(kinds(events) == [.agentDown, .dictateDown, .dictateUp, .agentUp])
    }

    @Test("免提:按下即切换,松开不发")
    func handsFreeTogglesOnKeyDown() {
        var engine = makeEngine()
        #expect(kinds(engine.keyDown(.handsFree, at: 0)) == [.toggleHandsFree])
        #expect(kinds(engine.keyUp(.handsFree, at: 50)) == [])
        #expect(engine.nextDeadlineMs == nil)
    }

    @Test("改阈值对下一次按下生效,进行中的按住不受影响")
    func reconfigureAppliesToNextPress() {
        var engine = makeEngine()
        _ = engine.keyDown(.dictation, at: 0)
        engine.reconfigure(HotkeyEngine.Config(holdThresholdMs: 0))
        #expect(kinds(engine.tick(at: 150)) == [.dictateDown])
        #expect(kinds(engine.keyUp(.dictation, at: 200)) == [.dictateUp])
        #expect(kinds(engine.keyDown(.dictation, at: 300)) == [.dictateDown])
    }
}
