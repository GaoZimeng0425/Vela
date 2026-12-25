package com.gaozimeng.vela.android.voice

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 按住说话的整张表:每个状态 × 每个事件一格,写明之后停在哪、发了什么、输入框里剩什么(丢没丢)、
 * 麦克风开没开、还有没有没收的计时。格子的写法是「状态|发出的|框里的字|麦克风|计时」。
 */
class TalkSessionTableTest {
    private enum class State(val arrive: TalkRig.() -> Unit) {
        Idle({}),

        /** 点一下的听写开着时手指又落下 */
        Touching({
            dictation.toggle(field.text)
            say("话")
            press()
        }),
        Pressing({
            press()
            say("话")
        }),
        Holding({
            hold()
            say("话")
        }),
        CancelArmed({
            hold()
            say("话")
            talk.move(cancel = true, lock = false)
        }),
        Locked({
            hold()
            say("话")
            talk.move(cancel = false, lock = true)
        }),
        Finishing({ finishing() }),
        Waiting({
            finishing()
            press()
        }),
        LockedWaiting({
            finishing()
            press()
            talk.move(cancel = false, lock = true)
            talk.release(0)
        }),
    }

    private enum class Event(val happen: TalkRig.() -> Unit) {
        Press({ press() }),
        SlideUp({ talk.move(cancel = true, lock = false) }),
        SlideLeft({ talk.move(cancel = false, lock = true) }),
        LiftShort({ talk.release(0) }),
        LiftLong({ talk.release(TALK_HOLD_MS) }),
        Lost({ talk.lost() }),
        SendButton({ talk.finish() }),
        CancelButton({ talk.cancel() }),
        SegmentDone({ engine.listener?.onFinal("话完") }),
        SegmentSilent({ engine.listener?.onSilence("没出话") }),
        SegmentFailed({ engine.listener?.onError("断网了") }),
        TimeRunsOut({ advance(10_000) }),
        Interrupt({ talk.interrupt() }),
        Typed({ talk.typed() }),
        Close({ talk.close() }),
        OutsideStop({ dictation.stop() }),
    }

    private fun TalkRig.cell(): String {
        val phase =
            when (val now = talk.phase.value) {
                TalkPhase.Idle -> "Idle"
                is TalkPhase.Touching -> "Touching"
                is TalkPhase.Pressing -> "Pressing"
                is TalkPhase.Holding -> if (now.cancelArmed) "CancelArmed" else "Holding"
                is TalkPhase.Locked -> if (now.pressed) "LockedPressed" else "Locked"
                is TalkPhase.Finishing ->
                    when {
                        now.waiter == null -> "Finishing"
                        now.waiter.cancelArmed -> "WaitCancelled"
                        now.waiter.locked -> if (now.waiter.stopPressed) "LockedWaitPressed" else "LockedWaiting"
                        else -> "Waiting"
                    }
            }
        val mic = if (listening) "mic" else "-"
        val timer = if (talk.timerPending) "timer" else "-"
        return "$phase|${field.sent.joinToString("/")}|${field.text}|$mic|$timer"
    }

    private fun row(
        state: State,
        vararg expected: Pair<Event, String>,
    ) {
        assertEquals("$state 那一行漏了事件", Event.entries.toList(), expected.map { it.first })
        val actual =
            Event.entries.map { event ->
                val rig = TalkRig()
                state.arrive(rig)
                event.happen(rig)
                rig.advance(0)
                event to rig.cell()
            }
        assertEquals("$state", expected.joinToString("\n"), actual.joinToString("\n"))
    }

    @Test
    fun idle() {
        val same = "Idle||草|-|-"
        row(
            State.Idle,
            Event.Press to "Pressing||草|mic|timer",
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to same,
            Event.LiftLong to same,
            Event.Lost to same,
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to same,
            Event.SegmentSilent to same,
            Event.SegmentFailed to same,
            Event.TimeRunsOut to same,
            Event.Interrupt to same,
            Event.Typed to same,
            Event.Close to same,
            Event.OutsideStop to same,
        )
    }

    @Test
    fun touching() {
        val same = "Touching||草 话|mic|-"
        row(
            State.Touching,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to "Idle||草 话|-|-",
            Event.LiftLong to "Idle||草 话|-|-",
            Event.Lost to "Idle||草 话|mic|-",
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to "Touching||草 话完|-|-",
            Event.SegmentSilent to "Touching||草 话|-|-",
            Event.SegmentFailed to "Touching||草 话|-|-",
            Event.TimeRunsOut to same,
            Event.Interrupt to "Idle||草 话|mic|-",
            Event.Typed to "Idle||草 话|mic|-",
            Event.Close to "Idle||草 话|mic|-",
            Event.OutsideStop to "Idle||草 话|-|-",
        )
    }

    @Test
    fun pressing() {
        val same = "Pressing||草 话|mic|timer"
        val stopped = "Idle||草 话|-|-"
        row(
            State.Pressing,
            Event.Press to same,
            Event.SlideUp to "CancelArmed||草 话|mic|-",
            Event.SlideLeft to "Locked||草 话|mic|-",
            Event.LiftShort to "Idle||草 话|mic|-",
            Event.LiftLong to "Finishing||草 话|-|timer",
            Event.Lost to stopped,
            Event.SendButton to "Finishing||草 话|-|timer",
            Event.CancelButton to "Idle||草|-|-",
            Event.SegmentDone to "Pressing||草 话完|mic|timer",
            Event.SegmentSilent to same,
            Event.SegmentFailed to stopped,
            Event.TimeRunsOut to "Holding||草 话|mic|-",
            Event.Interrupt to stopped,
            Event.Typed to stopped,
            Event.Close to stopped,
            Event.OutsideStop to stopped,
        )
    }

    @Test
    fun holding() {
        val same = "Holding||草 话|mic|-"
        val stopped = "Idle||草 话|-|-"
        val sending = "Finishing||草 话|-|timer"
        row(
            State.Holding,
            Event.Press to same,
            Event.SlideUp to "CancelArmed||草 话|mic|-",
            Event.SlideLeft to "Locked||草 话|mic|-",
            Event.LiftShort to sending,
            Event.LiftLong to sending,
            Event.Lost to stopped,
            Event.SendButton to sending,
            Event.CancelButton to "Idle||草|-|-",
            Event.SegmentDone to "Holding||草 话完|mic|-",
            Event.SegmentSilent to same,
            Event.SegmentFailed to stopped,
            Event.TimeRunsOut to same,
            Event.Interrupt to stopped,
            Event.Typed to stopped,
            Event.Close to stopped,
            Event.OutsideStop to stopped,
        )
    }

    @Test
    fun cancelArmed() {
        val same = "CancelArmed||草 话|mic|-"
        val dropped = "Idle||草|-|-"
        val stopped = "Idle||草 话|-|-"
        row(
            State.CancelArmed,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to "Locked||草 话|mic|-",
            Event.LiftShort to dropped,
            Event.LiftLong to dropped,
            Event.Lost to stopped,
            Event.SendButton to "Finishing||草 话|-|timer",
            Event.CancelButton to dropped,
            Event.SegmentDone to "CancelArmed||草 话完|mic|-",
            Event.SegmentSilent to same,
            Event.SegmentFailed to dropped,
            Event.TimeRunsOut to same,
            Event.Interrupt to stopped,
            Event.Typed to stopped,
            Event.Close to stopped,
            Event.OutsideStop to stopped,
        )
    }

    @Test
    fun locked() {
        val same = "Locked||草 话|mic|-"
        val stopped = "Idle||草 话|-|-"
        row(
            State.Locked,
            Event.Press to "LockedPressed||草 话|mic|-",
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to same,
            Event.LiftLong to same,
            Event.Lost to stopped,
            Event.SendButton to "Finishing||草 话|-|timer",
            Event.CancelButton to "Idle||草|-|-",
            Event.SegmentDone to "Locked||草 话完|mic|-",
            Event.SegmentSilent to same,
            Event.SegmentFailed to stopped,
            Event.TimeRunsOut to same,
            Event.Interrupt to stopped,
            Event.Typed to stopped,
            Event.Close to stopped,
            Event.OutsideStop to stopped,
        )
    }

    @Test
    fun finishingWithNobodyWaiting() {
        val same = "Finishing||草 话|-|timer"
        val kept = "Idle||草 话|-|-"
        row(
            State.Finishing,
            Event.Press to "Waiting||草 话|-|timer",
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to same,
            Event.LiftLong to same,
            Event.Lost to same,
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to "Idle|草 话完||-|-",
            Event.SegmentSilent to "Idle|草 话||-|-",
            Event.SegmentFailed to kept,
            Event.TimeRunsOut to "Idle|草 话||-|-",
            Event.Interrupt to same,
            Event.Typed to kept,
            Event.Close to kept,
            Event.OutsideStop to same,
        )
    }

    @Test
    fun finishingWithAFingerWaiting() {
        val same = "Waiting||草 话|-|timer"
        val alone = "Finishing||草 话|-|timer"
        val kept = "Idle||草 话|-|-"
        row(
            State.Waiting,
            Event.Press to same,
            Event.SlideUp to "WaitCancelled||草 话|-|timer",
            Event.SlideLeft to "LockedWaiting||草 话|-|timer",
            Event.LiftShort to alone,
            Event.LiftLong to alone,
            Event.Lost to alone,
            Event.SendButton to same,
            Event.CancelButton to alone,
            Event.SegmentDone to "Pressing|草 话完||mic|timer",
            Event.SegmentSilent to "Pressing|草 话||mic|timer",
            // 上一句没发成:字留着当下一句的草稿,手指还在等,照样开听
            Event.SegmentFailed to "Pressing||草 话|mic|timer",
            Event.TimeRunsOut to "Holding|草 话||mic|-",
            Event.Interrupt to alone,
            Event.Typed to kept,
            Event.Close to kept,
            Event.OutsideStop to alone,
        )
    }

    @Test
    fun finishingWithALockedTakeWaiting() {
        val same = "LockedWaiting||草 话|-|timer"
        val alone = "Finishing||草 话|-|timer"
        val kept = "Idle||草 话|-|-"
        row(
            State.LockedWaiting,
            Event.Press to "LockedWaitPressed||草 话|-|timer",
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to same,
            Event.LiftLong to same,
            Event.Lost to alone,
            Event.SendButton to same,
            Event.CancelButton to alone,
            Event.SegmentDone to "Locked|草 话完||mic|-",
            Event.SegmentSilent to "Locked|草 话||mic|-",
            Event.SegmentFailed to "Locked||草 话|mic|-",
            Event.TimeRunsOut to "Locked|草 话||mic|-",
            Event.Interrupt to alone,
            Event.Typed to kept,
            Event.Close to kept,
            Event.OutsideStop to alone,
        )
    }
}
