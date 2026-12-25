package com.gaozimeng.vela.android.voice

import org.junit.Test

/**
 * 按住说话的整张表:每个状态 × 每个事件一格,写明之后停在哪、发了什么、输入框里剩什么(丢没丢)、
 * 麦克风开没开、还有没有没收的计时。格子的写法是「状态|发出的|框里的字|麦克风|计时」。
 */
class TalkSessionTableTest {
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
        val same = "Stop||草 话|mic|-"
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
            Event.SegmentDone to "Stop||草 话完|-|-",
            Event.SegmentSilent to "Stop||草 话|-|-",
            Event.SegmentFailed to "Stop||草 话|-|-",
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
    fun deferring() {
        val same = "Defer||草 话|-|timer"
        val left = "Idle||草 话|-|-"
        row(
            State.Defer,
            Event.Press to same,
            Event.SlideUp to "DeferCancelled||草 话|-|timer",
            Event.SlideLeft to "DeferLocked||草 话|-|timer",
            Event.LiftShort to left,
            Event.LiftLong to "Finishing||草 话|-|timer",
            Event.Lost to left,
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to "PressingDiscard||草 话完|mic|timer",
            Event.SegmentSilent to "PressingDiscard||草 话|mic|timer",
            Event.SegmentFailed to "PressingDiscard||草 话|mic|timer",
            Event.TimeRunsOut to "Holding||草 话|mic|-",
            Event.Interrupt to left,
            Event.Typed to left,
            Event.Close to left,
            Event.OutsideStop to left,
        )
    }

    @Test
    fun aCancelledDefer() {
        val same = "DeferCancelled||草 话|-|timer"
        val left = "Idle||草 话|-|-"
        row(
            State.DeferCancelled,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to "DeferLocked||草 话|-|timer",
            Event.LiftShort to left,
            Event.LiftLong to left,
            Event.Lost to left,
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to "DeferCancelled||草 话完|-|timer",
            Event.SegmentSilent to same,
            Event.SegmentFailed to same,
            Event.TimeRunsOut to "DeferHeldCancelled||草 话|-|-",
            Event.Interrupt to left,
            Event.Typed to left,
            Event.Close to left,
            Event.OutsideStop to left,
        )
    }

    @Test
    fun asking() {
        val same = "Ask||草|-|timer"
        val left = "Idle||草|-|-"
        row(
            State.Ask,
            Event.Press to same,
            Event.SlideUp to "AskCancelled||草|-|timer",
            Event.SlideLeft to "AskLocked||草|-|timer",
            Event.LiftShort to "Idle+askToStart||草|-|-",
            Event.LiftLong to "Idle+ask||草|-|-",
            Event.Lost to left,
            Event.SendButton to same,
            Event.CancelButton to same,
            Event.SegmentDone to same,
            Event.SegmentSilent to same,
            Event.SegmentFailed to same,
            Event.TimeRunsOut to "AskHeld+ask||草|-|-",
            Event.Interrupt to left,
            Event.Typed to left,
            Event.Close to left,
            Event.OutsideStop to left,
        )
    }

    @Test
    fun pressingThatAShortLiftThrowsAway() {
        val same = "PressingDiscard||草 话|mic|timer"
        val stopped = "Idle||草 话|-|-"
        row(
            State.PressingDiscard,
            Event.Press to same,
            Event.SlideUp to "CancelArmed||草 话|mic|-",
            Event.SlideLeft to "Locked||草 话|mic|-",
            Event.LiftShort to "Idle||草|-|-",
            Event.LiftLong to "Finishing||草 话|-|timer",
            Event.Lost to stopped,
            Event.SendButton to "Finishing||草 话|-|timer",
            Event.CancelButton to "Idle||草|-|-",
            Event.SegmentDone to "PressingDiscard||草 话完|mic|timer",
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
    fun lockedWithTheMicPressedToStop() {
        val same = "LockedPressed||草 话|mic|-"
        val stopped = "Idle||草 话|-|-"
        row(
            State.LockedPressed,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to stopped,
            Event.LiftLong to stopped,
            Event.Lost to "Locked||草 话|mic|-",
            Event.SendButton to "Finishing||草 话|-|timer",
            Event.CancelButton to "Idle||草|-|-",
            Event.SegmentDone to "Idle||草 话完|-|-",
            Event.SegmentSilent to stopped,
            Event.SegmentFailed to stopped,
            Event.TimeRunsOut to same,
            Event.Interrupt to stopped,
            Event.Typed to stopped,
            Event.Close to stopped,
            Event.OutsideStop to stopped,
        )
    }

    @Test
    fun aCancelledWait() {
        val same = "WaitCancelled||草 话|-|timer"
        val alone = "Finishing||草 话|-|timer"
        val kept = "Idle||草 话|-|-"
        row(
            State.WaitCancelled,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to "LockedWaiting||草 话|-|timer",
            Event.LiftShort to alone,
            Event.LiftLong to alone,
            Event.Lost to alone,
            Event.SendButton to same,
            Event.CancelButton to alone,
            Event.SegmentDone to "Idle|草 话完||-|-",
            Event.SegmentSilent to "Idle|草 话||-|-",
            Event.SegmentFailed to kept,
            Event.TimeRunsOut to "Idle|草 话||-|-",
            Event.Interrupt to alone,
            Event.Typed to kept,
            Event.Close to kept,
            Event.OutsideStop to alone,
        )
    }

    @Test
    fun aLockedWaitWithTheMicPressedToStop() {
        val same = "LockedWaitPressed||草 话|-|timer"
        val alone = "Finishing||草 话|-|timer"
        val kept = "Idle||草 话|-|-"
        row(
            State.LockedWaitPressed,
            Event.Press to same,
            Event.SlideUp to same,
            Event.SlideLeft to same,
            Event.LiftShort to alone,
            Event.LiftLong to alone,
            Event.Lost to "LockedWaiting||草 话|-|timer",
            Event.SendButton to same,
            Event.CancelButton to alone,
            Event.SegmentDone to "Idle|草 话完||-|-",
            Event.SegmentSilent to "Idle|草 话||-|-",
            Event.SegmentFailed to kept,
            Event.TimeRunsOut to "Idle|草 话||-|-",
            Event.Interrupt to alone,
            Event.Typed to kept,
            Event.Close to kept,
            Event.OutsideStop to alone,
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
            Event.SegmentDone to "PressingDiscard|草 话完||mic|timer",
            Event.SegmentSilent to "PressingDiscard|草 话||mic|timer",
            // 上一句没发成:字留着当下一句的草稿,手指还在等,照样开听
            Event.SegmentFailed to "PressingDiscard||草 话|mic|timer",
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
