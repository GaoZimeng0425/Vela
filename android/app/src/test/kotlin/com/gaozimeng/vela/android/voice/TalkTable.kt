package com.gaozimeng.vela.android.voice

import org.junit.Assert.assertEquals

/** 表的行、列与一格怎么写,见 [TalkSessionTableTest] */
internal enum class State(val arrive: TalkRig.() -> Unit) {
    Idle({}),

    /** 点一下的听写开着时手指又落下 */
    Touching({
        dictation.toggle(field.text)
        say("话")
        press()
    }),

    /** 点停后整句还没到,手指又落下 */
    Defer({
        dictation.toggle(field.text)
        say("话")
        dictation.stop()
        press(tapAllowed = false)
    }),
    DeferCancelled({
        dictation.toggle(field.text)
        say("话")
        dictation.stop()
        press(tapAllowed = false)
        talk.move(cancel = true, lock = false)
    }),
    Ask({ press(granted = false) }),
    Pressing({
        press()
        say("话")
    }),

    /** 听写刚停下的那一小会儿按下:松得早就不要 */
    PressingDiscard({
        press(tapAllowed = false)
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
    LockedPressed({
        hold()
        say("话")
        talk.move(cancel = false, lock = true)
        press()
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
    WaitCancelled({
        finishing()
        press()
        talk.move(cancel = true, lock = false)
    }),
    LockedWaitPressed({
        finishing()
        press()
        talk.move(cancel = false, lock = true)
        talk.release(0)
        press()
    }),
}

internal enum class Event(val happen: TalkRig.() -> Unit) {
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

internal fun TalkRig.cell(): String {
    val phase =
        when (val now = talk.phase.value) {
            TalkPhase.Idle -> "Idle"
            is TalkPhase.Touching ->
                now.kind.name +
                    (if (now.held) "Held" else "") +
                    (if (now.cancelArmed) "Cancelled" else "") +
                    (if (now.locked) "Locked" else "")

            is TalkPhase.Pressing -> if (now.keepOnTap) "Pressing" else "PressingDiscard"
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
    val asked = (if (asks > 0) "+ask" else "") + (if (askedToStart > 0) "+askToStart" else "")
    return "$phase$asked|${field.sent.joinToString("/")}|${field.text}|$mic|$timer"
}

internal fun row(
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
