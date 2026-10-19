import Testing
@testable import HotkeyCenter

/// HotkeyEngine 纯逻辑单测(spec §4.2 验收:双路去重、按下/松开配对、
/// ⌃⌥ 与 ⌘⌥Space 判定、300ms 窗口边界、防自环)。
/// 全部用合成 RawKeyEvent 序列注入,tap 层不参与。
struct HotkeyEngineTests {
    /// 本进程 pid(防自环目标);合成事件的 senderPID 默认用别的值。
    private let ownPID: Int32 = 42
    private let otherPID: Int32 = 1000

    /// 去重/配对类用例默认阈值 0(按下立即确认),隔离测双路去重本身;确认式按下用例显式传阈值。
    private func makeEngine(windowMs: UInt64 = 300, holdThresholdMs: UInt64 = 0) -> HotkeyEngine {
        var config = HotkeyEngine.Config()
        config.dualChannelWindowMs = windowMs
        config.holdThresholdMs = holdThresholdMs
        return HotkeyEngine(config: config, ownPID: ownPID)
    }

    private func tick(_ t: UInt64) -> RawKeyEvent { .tick(at: t) }

    // MARK: 合成事件工厂(t 毫秒)

    private func fnFlags(_ t: UInt64, pressed: Bool, pid: Int32? = nil) -> RawKeyEvent {
        RawKeyEvent(
            channel: .flagsChanged, keyCode: HotkeyCodes.fnFlags, pressed: pressed,
            flags: pressed ? [.secondaryFn] : [], timestampMs: t, senderPID: pid ?? otherPID
        )
    }

    private func fnKeyDown(_ t: UInt64, pressed: Bool, code: UInt32 = 0xB3, pid: Int32? = nil) -> RawKeyEvent {
        RawKeyEvent(
            channel: pressed ? .keyDown : .keyUp, keyCode: code, pressed: pressed,
            flags: [.secondaryFn], timestampMs: t, senderPID: pid ?? otherPID
        )
    }

    private func modifierDown(_ t: UInt64, keyCode: UInt32, flags: RawEventFlags) -> RawKeyEvent {
        RawKeyEvent(
            channel: .flagsChanged, keyCode: keyCode, pressed: true,
            flags: flags, timestampMs: t, senderPID: otherPID
        )
    }

    private func space(_ t: UInt64, flags: RawEventFlags, repeat: Bool = false) -> RawKeyEvent {
        RawKeyEvent(
            channel: .keyDown, keyCode: HotkeyCodes.space, pressed: true,
            flags: flags, isRepeat: `repeat`, timestampMs: t, senderPID: otherPID
        )
    }

    /// 普通键按下(方向键等;fn+方向键时系统会带上 fn/function 修饰位)。
    private func keyDown(_ t: UInt64, code: UInt32, flags: RawEventFlags, pid: Int32? = nil) -> RawKeyEvent {
        RawKeyEvent(channel: .keyDown, keyCode: code, pressed: true, flags: flags, timestampMs: t, senderPID: pid ?? otherPID)
    }

    private func kinds(_ events: [HotkeyEvent]) -> [HotkeyKind] {
        events.map(\.kind)
    }

    // MARK: - fn 双路去重

    @Test func fnDualChannelDedupMergesBothWays() {
        var engine = makeEngine()
        // 典型双路机型:按下/松开各来两份(flagsChanged 63 + keyDown 0xB3)
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [.dictateDown])
        #expect(kinds(engine.feed(fnKeyDown(5, pressed: true))) == [])
        #expect(kinds(engine.feed(fnKeyDown(100, pressed: false))) == [.dictateUp])
        #expect(kinds(engine.feed(fnFlags(105, pressed: false))) == [])
    }

    @Test func fnDualChannelDedupReverseArrivalOrder() {
        var engine = makeEngine()
        // keyDown 通道先到、flagsChanged 后到,同样合并
        #expect(kinds(engine.feed(fnKeyDown(0, pressed: true))) == [.dictateDown])
        #expect(kinds(engine.feed(fnFlags(4, pressed: true))) == [])
        #expect(kinds(engine.feed(fnFlags(200, pressed: false))) == [.dictateUp])
        #expect(kinds(engine.feed(fnKeyDown(204, pressed: false))) == [])
    }

    @Test func fnAlternateKeyCode0xA0AlsoDedups() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [.dictateDown])
        #expect(kinds(engine.feed(fnKeyDown(3, pressed: true, code: 0xA0))) == [])
        #expect(kinds(engine.feed(fnKeyDown(150, pressed: false, code: 0xA0))) == [.dictateUp])
        #expect(kinds(engine.feed(fnFlags(153, pressed: false))) == [])
    }

    @Test func fnSingleChannelMachineStillPairs() {
        var engine = makeEngine()
        // 只发 keyDown 通道的机型:照样 Down/Up 成对
        #expect(kinds(engine.feed(fnKeyDown(0, pressed: true))) == [.dictateDown])
        #expect(kinds(engine.feed(fnKeyDown(500, pressed: false))) == [.dictateUp])
    }

    @Test func fnDoubleTapAfterReleaseFiresEachTime() {
        var engine = makeEngine()
        var collected: [HotkeyKind] = []
        for e in [fnFlags(0, pressed: true), fnKeyDown(2, pressed: true),
                  fnKeyDown(120, pressed: false), fnFlags(122, pressed: false),
                  // 第二次物理按下(距上一次松开 400ms,距上一次按下 >300ms)
                  fnFlags(500, pressed: true), fnKeyDown(503, pressed: true),
                  fnKeyDown(620, pressed: false), fnFlags(622, pressed: false)] {
            collected += kinds(engine.feed(e))
        }
        #expect(collected == [.dictateDown, .dictateUp, .dictateDown, .dictateUp])
    }

    // MARK: - 300ms 窗口边界

    @Test func windowBoundaryAtExactly300msStillMerges() {
        var engine = makeEngine()
        _ = engine.feed(fnFlags(0, pressed: true))
        // 恰好 300ms:窗口内(<=),视为回声
        #expect(kinds(engine.feed(fnKeyDown(300, pressed: true))) == [])
    }

    @Test func windowBoundaryBeyond300MsWithoutReleaseRepairsPairing() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [.dictateDown])
        // 301ms 且期间没有松开:漏收松开的修复——先补 Up 再 Down,维持配对不变式
        #expect(kinds(engine.feed(fnKeyDown(301, pressed: true))) == [.dictateUp, .dictateDown])
    }

    @Test func customWindowRespected() {
        var engine = makeEngine(windowMs: 100)
        _ = engine.feed(fnFlags(0, pressed: true))
        #expect(kinds(engine.feed(fnKeyDown(100, pressed: true))) == [])
        var engine2 = makeEngine(windowMs: 100)
        _ = engine2.feed(fnFlags(0, pressed: true))
        #expect(kinds(engine2.feed(fnKeyDown(101, pressed: true))) == [.dictateUp, .dictateDown])
    }

    @Test func strayReleaseWithoutPressIsIgnored() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(fnFlags(0, pressed: false))) == [])
        #expect(kinds(engine.feed(fnKeyDown(10, pressed: false))) == [])
    }

    // MARK: - ⌃⌥ 组合判定

    @Test func agentComboRequiresBothControlAndAlternate() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(modifierDown(0, keyCode: 59, flags: [.control]))) == [])
        // 第二个修饰键落位 → agentDown
        #expect(kinds(engine.feed(modifierDown(20, keyCode: 58, flags: [.control, .alternate]))) == [.agentDown])
        // 任一修饰键松开 → agentUp
        #expect(kinds(engine.feed(RawKeyEvent(channel: .flagsChanged, keyCode: 58, pressed: false, flags: [.control], timestampMs: 800, senderPID: otherPID))) == [.agentUp])
        #expect(kinds(engine.feed(RawKeyEvent(channel: .flagsChanged, keyCode: 59, pressed: false, flags: [], timestampMs: 810, senderPID: otherPID))) == [])
    }

    @Test func agentComboOneShotBothFlagsFiresDown() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(modifierDown(0, keyCode: 58, flags: [.control, .alternate]))) == [.agentDown])
        // 工单 08 改契约:⌃⌥ 按住时按了普通键 = 别的软件的组合键(⌃⌥A),会话作废,松开不再发 Up
        #expect(kinds(engine.feed(RawKeyEvent(channel: .keyDown, keyCode: 0, pressed: true, flags: [.control, .alternate], timestampMs: 100, senderPID: otherPID))) == [.agentAbort])
        #expect(kinds(engine.feed(RawKeyEvent(channel: .keyUp, keyCode: 0, pressed: false, flags: [], timestampMs: 200, senderPID: otherPID))) == [])
    }

    @Test func commandAlternateAloneDoesNotTriggerAgent() {
        var engine = makeEngine()
        // ⌘⌥(免提组合的一部分)不含 ⌃ → 不许触发 agentDown/Up
        #expect(kinds(engine.feed(modifierDown(0, keyCode: 58, flags: [.alternate]))) == [])
        #expect(kinds(engine.feed(modifierDown(10, keyCode: 55, flags: [.alternate, .command]))) == [])
    }

    // MARK: - ⌘⌥Space 免提切换

    @Test func commandAlternateSpaceTogglesHandsFree() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(space(0, flags: [.command, .alternate]))) == [.toggleHandsFree])
    }

    @Test func spaceWithoutFullComboDoesNothing() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(space(0, flags: [.command]))) == [])
        #expect(kinds(engine.feed(space(10, flags: [.alternate]))) == [])
        #expect(kinds(engine.feed(space(20, flags: []))) == [])
    }

    @Test func spaceToggleOnlyOnKeyDownNotKeyUp() {
        var engine = makeEngine()
        let keyUp = RawKeyEvent(
            channel: .keyUp, keyCode: HotkeyCodes.space, pressed: false,
            flags: [.command, .alternate], timestampMs: 0, senderPID: otherPID
        )
        #expect(kinds(engine.feed(keyUp)) == [])
    }

    @Test func repeatedSpaceDoesNotMachineGun() {
        var engine = makeEngine()
        #expect(kinds(engine.feed(space(0, flags: [.command, .alternate]))) == [.toggleHandsFree])
        #expect(kinds(engine.feed(space(500, flags: [.command, .alternate], repeat: true))) == [])
    }

    // MARK: - 防自环

    @Test func ownPIDEventsAreSwallowed() {
        var engine = makeEngine()
        // 自己注入的事件(fn 双路 + ⌘⌥Space 全试一遍)必须全部吞掉
        #expect(engine.feed(fnFlags(0, pressed: true, pid: ownPID)).isEmpty)
        #expect(engine.feed(fnKeyDown(1, pressed: true, pid: ownPID)).isEmpty)
        #expect(engine.feed(space(2, flags: [.command, .alternate]).withPID(ownPID)).isEmpty)
        #expect(engine.feed(modifierDown(3, keyCode: 58, flags: [.control, .alternate]).withPID(ownPID)).isEmpty)
    }

    // MARK: - 混合序列(三注册互不干扰)

    @Test func concurrentFnAndAgentHoldPairIndependently() {
        var engine = makeEngine()
        var collected: [HotkeyKind] = []
        let script: [RawKeyEvent] = [
            modifierDown(0, keyCode: 59, flags: [.control]),                                  // ⌃
            modifierDown(10, keyCode: 58, flags: [.control, .alternate]),                     // +⌥ → agentDown
            RawKeyEvent(channel: .flagsChanged, keyCode: 63, pressed: true,
                        flags: [.control, .alternate, .secondaryFn], timestampMs: 50, senderPID: otherPID), // +fn → dictateDown
            RawKeyEvent(channel: .flagsChanged, keyCode: 63, pressed: false,
                        flags: [.control, .alternate], timestampMs: 300, senderPID: otherPID), // -fn → dictateUp
            RawKeyEvent(channel: .flagsChanged, keyCode: 58, pressed: false,
                        flags: [.control], timestampMs: 900, senderPID: otherPID),            // -⌥ → agentUp
        ]
        for e in script { collected += kinds(engine.feed(e)) }
        #expect(collected == [.agentDown, .dictateDown, .dictateUp, .agentUp])
    }

    // MARK: - 确认式按下(工单 08)

    @Test func holdBeyondThresholdConfirmsDownOnTick() {
        var engine = makeEngine(holdThresholdMs: 150)
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])          // 待定:先不发
        #expect(kinds(engine.feed(tick(149))) == [])
        #expect(kinds(engine.feed(tick(150))) == [.dictateDown])              // 到阈值才确认
        #expect(kinds(engine.feed(fnFlags(400, pressed: false))) == [.dictateUp])
    }

    @Test func releaseBeforeThresholdIsTap() {
        var engine = makeEngine(holdThresholdMs: 150)
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])
        #expect(kinds(engine.feed(fnFlags(80, pressed: false))) == [.dictateTap])   // 没开会话,只是点按
        #expect(engine.nextDeadlineMs == nil)

        #expect(kinds(engine.feed(modifierDown(1000, keyCode: 58, flags: [.control, .alternate]))) == [])
        #expect(kinds(engine.feed(RawKeyEvent(channel: .flagsChanged, keyCode: 58, pressed: false,
                                              flags: [.control], timestampMs: 1100, senderPID: otherPID))) == [.agentTap])
    }


    @Test func otherKeyWhilePendingIsAnotherAppsChord() {
        var engine = makeEngine(holdThresholdMs: 150)
        // fn + ←(行首):待定期间按了方向键 → 这是系统组合键,全程什么都不发
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])
        #expect(kinds(engine.feed(keyDown(60, code: 0x7B, flags: [.secondaryFn, .function]))) == [])
        #expect(kinds(engine.feed(tick(150))) == [])
        #expect(kinds(engine.feed(fnFlags(300, pressed: false))) == [])
        #expect(engine.nextDeadlineMs == nil)

        // ⌃⌥ + →(窗口工具挪窗口):同理
        #expect(kinds(engine.feed(modifierDown(1000, keyCode: 58, flags: [.control, .alternate]))) == [])
        #expect(kinds(engine.feed(keyDown(1040, code: 0x7C, flags: [.control, .alternate]))) == [])
        #expect(kinds(engine.feed(RawKeyEvent(channel: .flagsChanged, keyCode: 58, pressed: false,
                                              flags: [.control], timestampMs: 1600, senderPID: otherPID))) == [])
    }

    @Test func otherKeyAfterConfirmCancelsSession() {
        var engine = makeEngine(holdThresholdMs: 150)
        // 按住 ⌃⌥ 够久(会话已开始收音),之后才按方向键 → 作废,松开不发 Up
        #expect(kinds(engine.feed(modifierDown(0, keyCode: 58, flags: [.control, .alternate]))) == [])
        #expect(kinds(engine.feed(tick(150))) == [.agentDown])
        #expect(kinds(engine.feed(keyDown(400, code: 0x7C, flags: [.control, .alternate]))) == [.agentAbort])
        #expect(kinds(engine.feed(RawKeyEvent(channel: .flagsChanged, keyCode: 58, pressed: false,
                                              flags: [.control], timestampMs: 600, senderPID: otherPID))) == [])
        // fn 同理
        #expect(kinds(engine.feed(fnFlags(1000, pressed: true))) == [])
        #expect(kinds(engine.feed(tick(1150))) == [.dictateDown])
        #expect(kinds(engine.feed(keyDown(1300, code: 0x7B, flags: [.secondaryFn, .function]))) == [.dictateAbort])
        #expect(kinds(engine.feed(fnFlags(1500, pressed: false))) == [])
    }

    @Test func dualChannelEchoStillDedupsWhilePending() {
        var engine = makeEngine(holdThresholdMs: 150)
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])
        #expect(kinds(engine.feed(fnKeyDown(5, pressed: true))) == [])        // fn 自己的 keyDown 通道:回声,不算组合键
        #expect(kinds(engine.feed(tick(150))) == [.dictateDown])
        #expect(kinds(engine.feed(fnKeyDown(400, pressed: false))) == [.dictateUp])
        #expect(kinds(engine.feed(fnFlags(405, pressed: false))) == [])
    }

    @Test func ownSynthesizedKeysAreNotAChord() {
        var engine = makeEngine(holdThresholdMs: 150)
        // Vela 自己在注入文字时用户按住了 fn:自己发出的按键不能把热键当成组合键作废
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])
        #expect(kinds(engine.feed(keyDown(50, code: 0x00, flags: [.secondaryFn], pid: ownPID))) == [])
        #expect(kinds(engine.feed(tick(150))) == [.dictateDown])
    }

    @Test func lateTickReleaseConfirmsThenReleases() {
        var engine = makeEngine(holdThresholdMs: 150)
        // tick 迟到(收发层定时不准):松开时已过阈值 → 先补 Down 再 Up,不误判成点按
        #expect(kinds(engine.feed(fnFlags(0, pressed: true))) == [])
        #expect(engine.nextDeadlineMs == 150)
        #expect(kinds(engine.feed(tick(100))) == [])                           // 早到的 tick 不确认
        #expect(kinds(engine.feed(fnFlags(400, pressed: false))) == [.dictateDown, .dictateUp])
    }
}

private extension RawKeyEvent {
    func withPID(_ pid: Int32) -> RawKeyEvent {
        var copy = self
        copy.senderPID = pid
        return copy
    }
}
