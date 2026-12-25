package com.gaozimeng.vela.android.voice

import android.os.SystemClock
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * 按住说话走到哪一步了。全部状态只在这里,手指那边只报事件。
 *
 * **一下按下是什么意思,按下那一刻就定死**,之后的抬起、上滑、左滑、打断只能把它做完或放弃,换不成别的:
 * - 开始听:[TalkPhase.Pressing],接着是 [TalkPhase.Holding]、[TalkPhase.Locked]。
 * - 停下:[TouchKind.Stop]、[TalkPhase.Locked.pressed]、[Waiter.stopPressed]。绝不开麦,也不动上一句。
 * - 等上一句完再听:[TouchKind.Defer](点一下停的那句)、[TalkPhase.Finishing.waiter](按住说的那句)。
 * - 要权限:[TouchKind.Ask]。
 */
sealed interface TalkPhase {
    data object Idle : TalkPhase

    /** 手指落下了,这一下还没开麦(意思见 [TouchKind]);[held]:按满了;[cancelArmed]、[locked]:过了哪条线 */
    data class Touching(
        val kind: TouchKind,
        val downAt: Long,
        val tapAllowed: Boolean,
        val held: Boolean = false,
        val cancelArmed: Boolean = false,
        val locked: Boolean = false,
    ) : TalkPhase

    /** 按下了、已经在听,还不知道是点一下还是按住。[keepOnTap]:松得早就照常听写下去,否则这一次不要 */
    data class Pressing(val downAt: Long, val keepOnTap: Boolean) : TalkPhase

    /** 按住着。[cancelArmed]:手指过了上面那条线,现在松开就不要了 */
    data class Holding(val cancelArmed: Boolean = false) : TalkPhase

    /** 左滑锁住了:手拿开也接着听。[pressed]:麦克风又被按着,抬起就停 */
    data class Locked(val pressed: Boolean = false) : TalkPhase

    /**
     * 说完了,等识别的最后一段。[deadline] 进来时定好,手指怎么动都不改它;
     * [waiter] 是这期间又按下的那根手指,它在等着时截止提前(见 [due])
     */
    data class Finishing(val deadline: Long, val waiter: Waiter? = null) : TalkPhase {
        /** 有没有人在按着(或锁着)等下一句 */
        val waiting get() = waiter != null && !waiter.cancelArmed && !waiter.stopPressed

        val due: Long get() = if (waiter != null && waiting) minOf(deadline, waiter.downAt + TALK_WAITER_MS) else deadline
    }
}

/** 上一句收尾时又按下的那一下 */
data class Waiter(
    val downAt: Long,
    val cancelArmed: Boolean = false,
    val locked: Boolean = false,
    /** 锁住之后又点了麦克风,抬起就不等了 */
    val stopPressed: Boolean = false,
)

enum class TouchKind {
    /** 本来就在点一下的听写里:抬起就停 */
    Stop,

    /** 没有麦克风权限:按满了弹权限框;短点弹框,给了就开始听 */
    Ask,

    /** 点一下停下的那一次整句还没到:它到了或按满了才开,短点与上滑都不碰它 */
    Defer,
}

/** 松开之后最后一段最多等这么久,到点用已经听到的发 */
const val TALK_FINISH_WAIT_MS = 1_500L

/** 按住不到这么久算点一下 */
const val TALK_HOLD_MS = 400L

/** 上一句还在收尾时又按着:最多让它再占这么久。新一句开头最坏丢的就是这一段,另加识别器起来的时间 */
const val TALK_WAITER_MS = 550L

/** 接连这么多段一个字都没出,就不再接着听 */
private const val SILENT_SEGMENTS_LIMIT = 3

private const val NOTHING_HEARD_TEXT = "没听清,再试一次"

/** 紧接着已经在听下一句时用:别让人以为要重说的是这一句 */
private const val PREVIOUS_LOST_TEXT = "上一句没听清"

/** 按住说话要用到的输入框那几样 */
interface TalkField {
    /** 此刻输入框里的字(草稿加听到的) */
    val text: String

    /** 把此刻的字发出去、清空 */
    fun send()

    /** 不要这一次听到的:放回 [draft] */
    fun restore(draft: String)

    fun fail(reason: String)
}

/** 按下的那一下要界面替它做的事 */
class TalkFinger(
    /** 没有权限时的短点:要权限,给了就开始听 */
    val askToStart: () -> Unit = {},
    /** 按满了才发现没有权限 */
    val askPermission: () -> Unit = {},
    /** 为这一下开麦了 */
    val opened: () -> Unit = {},
    /** 这一下把听写停了 */
    val stopped: () -> Unit = {},
)

/**
 * 按住说话(docs/design/chat-window.md「手机上的对话页」):听写照旧往输入框里写,这里管什么时候接着听、
 * 什么时候发、什么时候丢,计时也只有这里的一个协程。听到的字一直在输入框里,所以没发成的都自然留着。
 *
 * 手指那边报四件事:[press]、[move]、[release]、[lost]。界面另有「发出」[finish]、「取消」[cancel]、
 * 打断 [interrupt]、打字 [typed]、撤掉输入条 [close];听写那边报 [ended]、[stopped]。主线程上用。
 */
class TalkSession(
    private val dictation: DictationController,
    private val scope: CoroutineScope,
    private val now: () -> Long = SystemClock::uptimeMillis,
) : DictationObserver {
    private val _phase = MutableStateFlow<TalkPhase>(TalkPhase.Idle)
    val phase: StateFlow<TalkPhase> = _phase.asStateFlow()

    var field: TalkField? = null

    private var finger = TalkFinger()
    private var timer: Job? = null
    private var draft = ""
    private var segmentStart = ""
    private var silentSegments = 0

    /** 还有没有没收的计时 */
    val timerPending: Boolean get() = timer?.isActive == true

    init {
        dictation.observer = this
    }

    private val text get() = field?.text.orEmpty()
    private val heard get() = text != draft
    private val current get() = _phase.value

    /** 麦克风开给了这一次、还没决定发不发 */
    private val open get() = current.let { it is TalkPhase.Pressing || it is TalkPhase.Holding || it is TalkPhase.Locked }

    /** 手指落在麦克风上。[granted]:有麦克风权限;[tapAllowed]:这会儿点一下算数 */
    fun press(
        granted: Boolean,
        tapAllowed: Boolean,
        finger: TalkFinger,
    ) {
        when (val phase = current) {
            TalkPhase.Idle -> pressIdle(granted, tapAllowed, finger)

            is TalkPhase.Locked -> go(TalkPhase.Locked(pressed = true))

            is TalkPhase.Finishing -> {
                val waiter = phase.waiter
                if (waiter == null) {
                    this.finger = finger
                    go(phase.copy(waiter = Waiter(downAt = now())))
                } else if (waiter.locked) {
                    go(phase.copy(waiter = waiter.copy(stopPressed = true)))
                }
            }

            // 第二根手指不理
            is TalkPhase.Touching, is TalkPhase.Pressing, is TalkPhase.Holding -> Unit
        }
    }

    private fun pressIdle(
        granted: Boolean,
        tapAllowed: Boolean,
        finger: TalkFinger,
    ) {
        this.finger = finger
        val kind =
            when {
                dictation.state.value is DictationState.Listening -> TouchKind.Stop
                !granted -> TouchKind.Ask
                !tapAllowed && dictation.awaitingResult -> TouchKind.Defer
                else -> null
            }
        if (kind == null) {
            open(TalkPhase.Pressing(downAt = now(), keepOnTap = tapAllowed))
        } else {
            go(TalkPhase.Touching(kind, downAt = now(), tapAllowed = tapAllowed))
        }
    }

    /** 手指挪到了哪儿:[cancel] 过了上面的线,[lock] 过了左边的线。没到时间就过线的也算按住 */
    fun move(
        cancel: Boolean,
        lock: Boolean,
    ) {
        if ((cancel || lock) && current is TalkPhase.Pressing) holdReached()
        when (val phase = current) {
            is TalkPhase.Touching -> moveTouching(phase, cancel, lock)

            is TalkPhase.Holding -> go(if (lock) TalkPhase.Locked() else TalkPhase.Holding(cancel))

            is TalkPhase.Finishing -> {
                val waiter = phase.waiter?.takeUnless { it.locked } ?: return
                go(phase.copy(waiter = waiter.copy(cancelArmed = cancel, locked = lock)))
            }

            else -> Unit
        }
    }

    /** 还没开麦时的挪动:停下那一类不理;锁住了就不再变 */
    private fun moveTouching(
        touch: TalkPhase.Touching,
        cancel: Boolean,
        lock: Boolean,
    ) {
        if (touch.kind == TouchKind.Stop || touch.locked) return
        val moved = touch.copy(cancelArmed = cancel, locked = lock)
        go(moved)
        // 按满时手指正停在取消线上面、没开成,滑回来再开
        if (moved.kind == TouchKind.Defer && moved.held && !cancel) open(phaseFor(moved.downAt, lock, held = true))
    }

    private fun releaseTouching(touch: TalkPhase.Touching) {
        // 左滑锁住了才抬手:他要听,现在就开
        if (touch.kind == TouchKind.Defer && touch.locked) return open(TalkPhase.Locked())
        go(TalkPhase.Idle)
        val shortTap = !touch.held && !touch.cancelArmed && !touch.locked && touch.tapAllowed
        if (touch.kind == TouchKind.Stop) {
            dictation.stop()
            finger.stopped()
        } else if (touch.kind == TouchKind.Ask && shortTap) {
            finger.askToStart()
        }
    }

    /** 手指抬起,按了 [heldMillis]。主线程卡着时抬起可能比掐表先到,所以按时间戳再认一次 */
    fun release(heldMillis: Long) {
        if (heldMillis >= TALK_HOLD_MS) holdReached()
        when (val phase = current) {
            TalkPhase.Idle -> Unit

            is TalkPhase.Touching -> releaseTouching(phase)

            // 点一下:听写照常接着跑,写进输入框
            is TalkPhase.Pressing -> if (phase.keepOnTap) go(TalkPhase.Idle) else drop()

            is TalkPhase.Holding -> if (phase.cancelArmed) drop() else finish()

            is TalkPhase.Locked -> if (phase.pressed) interrupt()

            is TalkPhase.Finishing -> {
                val waiter = phase.waiter ?: return
                if (waiter.stopPressed || !waiter.locked) go(phase.copy(waiter = null))
            }
        }
    }

    /** 手势被系统收走了 */
    fun lost() {
        val phase = current
        when {
            phase is TalkPhase.Locked && phase.pressed -> go(TalkPhase.Locked())
            // 按着是要它别接着听:手势没了也撤掉等着的下一句,不能反倒开麦
            phase is TalkPhase.Finishing && phase.waiter?.stopPressed == true -> go(phase.copy(waiter = null))

            else -> interrupt()
        }
    }

    /** 说完了,发出去 */
    fun finish() {
        if (!open) return
        go(TalkPhase.Finishing(deadline = now() + TALK_FINISH_WAIT_MS))
        dictation.stop()
    }

    /** 「取消」:这一次不要了;在等上一句时只撤掉等着的下一句 */
    fun cancel() {
        val phase = current
        if (open) {
            drop()
        } else if (phase is TalkPhase.Finishing) {
            go(phase.copy(waiter = null))
        }
    }

    /** 被打断(切后台、通知栏拉下、放行卡弹出):停止收音、不发,字留着;松开之后的照常发,只是不再开下一句 */
    fun interrupt() {
        // 停收音会回头报 [stopped],状态在那里收
        if (open) dictation.stop() else stopped(discarded = false)
    }

    /** 用户动手改了输入框:他接手了,这一次到此为止,字留着、不发 */
    fun typed() {
        val phase = current
        if (phase == TalkPhase.Idle) return
        go(TalkPhase.Idle)
        if (phase !is TalkPhase.Touching) dictation.discard()
    }

    /** 输入条要没了(断开了、换了一台):打断;正在等最后一段的也不发了,字留着 */
    fun close() {
        if (current is TalkPhase.Finishing) typed() else interrupt()
    }

    override fun ended(end: DictationEnd): Boolean =
        when (val phase = current) {
            TalkPhase.Idle -> false
            is TalkPhase.Touching -> {
                // 要等的那一句到了:手指还在,现在就开
                if (phase.kind == TouchKind.Defer && !phase.cancelArmed) {
                    open(phaseFor(phase.downAt, phase.locked, phase.held))
                }
                false
            }
            is TalkPhase.Finishing -> conclude(end)
            else -> goOn(end)
        }

    override fun stopped(discarded: Boolean) {
        val phase = current
        when {
            phase == TalkPhase.Idle -> Unit
            // 松手之后已经算说定了:停收音不撤销发送,只有这一次被作废才算完
            phase is TalkPhase.Finishing && !discarded -> go(phase.copy(waiter = null))
            else -> go(TalkPhase.Idle)
        }
    }

    private fun go(next: TalkPhase) {
        _phase.value = next
        arm()
    }

    /** 按现在的状态上表;一直只有这一个 */
    private fun arm() {
        timer?.cancel()
        timer = null
        val due =
            when (val phase = current) {
                is TalkPhase.Pressing -> phase.downAt + TALK_HOLD_MS
                is TalkPhase.Touching ->
                    (phase.downAt + TALK_HOLD_MS).takeUnless { phase.held || phase.kind == TouchKind.Stop }

                is TalkPhase.Finishing -> phase.due
                else -> null
            } ?: return
        timer =
            scope.launch {
                delay((due - now()).coerceAtLeast(0))
                timer = null
                elapse()
            }
    }

    /** 表到点了(预览也用它走到「按住」) */
    fun elapse() {
        if (current is TalkPhase.Finishing) conclude(null) else holdReached()
    }

    /** 按满了 */
    private fun holdReached() {
        when (val phase = current) {
            is TalkPhase.Pressing -> go(TalkPhase.Holding())

            is TalkPhase.Touching -> {
                if (phase.held) return
                go(phase.copy(held = true))
                if (phase.cancelArmed) return
                if (phase.kind == TouchKind.Defer) open(phaseFor(phase.downAt, phase.locked, held = true))
                if (phase.kind == TouchKind.Ask) finger.askPermission()
            }

            else -> Unit
        }
    }

    /** 开一次新的:先定状态再开麦,识别当场失败也落得到地方 */
    private fun open(next: TalkPhase) {
        // 上一句还没出过一个字就被这一次顶掉:要说一声
        if (dictation.awaitingWords) field?.fail(PREVIOUS_LOST_TEXT)
        draft = text
        silentSegments = 0
        go(next)
        finger.opened()
        listen()
    }

    private fun drop() {
        go(TalkPhase.Idle)
        dictation.discard()
        field?.restore(draft)
    }

    private fun listen() {
        segmentStart = text
        dictation.toggle(text)
    }

    /** 还按着(或锁着)识别自己收了一段:接着听下一段 */
    private fun goOn(end: DictationEnd): Boolean {
        // 锁着时麦克风正被按着要停,识别自己收了:就停在这里,不接着开
        if ((current as? TalkPhase.Locked)?.pressed == true) {
            go(TalkPhase.Idle)
            return end !is DictationEnd.Failed
        }
        if (end is DictationEnd.Failed) return giveUp()
        silentSegments = if (text == segmentStart) silentSegments + 1 else 0
        if (silentSegments >= SILENT_SEGMENTS_LIMIT) return giveUp()
        listen()
        return true
    }

    /** 不再接着听。手指正停在取消线上面的,本来就不要这些字,连原因也不必说 */
    private fun giveUp(): Boolean {
        if ((current as? TalkPhase.Holding)?.cancelArmed == true) {
            drop()
            return true
        }
        go(TalkPhase.Idle)
        return false
    }

    /**
     * 上一句收场的唯一出口:到齐、出错,或到了截止([end] 是 null)。先把它发掉或说明白,
     * 再看有没有人在等,有就开听。回假 = 原因由控制器去报
     */
    private fun conclude(end: DictationEnd?): Boolean {
        val phase = current as? TalkPhase.Finishing ?: return false
        go(TalkPhase.Idle)
        // 先作废再发:迟到的整句不能写回清空了的输入框
        if (end == null) dictation.discard()
        val waiter = phase.waiter?.takeIf { phase.waiting }
        val handled = sendOrSay(end, another = waiter != null)
        if (waiter != null) {
            open(phaseFor(waiter.downAt, waiter.locked, held = now() - waiter.downAt >= TALK_HOLD_MS))
        }
        return handled
    }

    /** 等到了、现在开麦:手指到这时是哪种按法 */
    private fun phaseFor(
        downAt: Long,
        locked: Boolean,
        held: Boolean,
    ): TalkPhase =
        when {
            locked -> TalkPhase.Locked()
            held -> TalkPhase.Holding()
            else -> TalkPhase.Pressing(downAt = downAt, keepOnTap = false)
        }

    /** [another]:紧接着要听下一句 */
    private fun sendOrSay(
        end: DictationEnd?,
        another: Boolean,
    ): Boolean {
        // 停顿后刚换的那一段是空的,识别服务常对它报「客户端错」「正忙」:前面听到的照发。
        // 网络、音频、服务端的错说不准末段丢没丢话,不发,字留着、写明原因
        val harmless = end is DictationEnd.Failed && end.clientSide && text == segmentStart
        return when {
            end is DictationEnd.Failed && !(harmless && heard) -> false
            heard -> {
                field?.send()
                true
            }
            end is DictationEnd.Silent && !another -> false
            else -> {
                field?.fail(if (another) PREVIOUS_LOST_TEXT else NOTHING_HEARD_TEXT)
                true
            }
        }
    }
}
