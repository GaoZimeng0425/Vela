package com.gaozimeng.vela.android.voice

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** 按住说话走到哪一步了 */
sealed interface TalkPhase {
    data object Idle : TalkPhase

    /** 按下了,还不知道是点一下还是按住;这时已经在听,开头的字不丢 */
    data object Pressing : TalkPhase

    /** 按住着。[cancelArmed]:手指过了上面那条线,现在松开就不要了 */
    data class Holding(val cancelArmed: Boolean = false) : TalkPhase

    /** 左滑锁住了:手拿开也接着听,等点「发出」或「取消」 */
    data object Locked : TalkPhase

    /** 说完了,等识别的最后一段(最多 [TALK_FINISH_WAIT_MS]) */
    data object Finishing : TalkPhase
}

/** 松开之后最后一段最多等这么久,到点用已经听到的发 */
const val TALK_FINISH_WAIT_MS = 1_500L

/** 接连这么多段一个字都没出,就不再接着听 */
private const val SILENT_SEGMENTS_LIMIT = 3

private const val NOTHING_HEARD_TEXT = "没听清,再试一次"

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

/**
 * 按住说话的一次(docs/design/chat-window.md「手机上的对话页」):听写照旧往输入框里写,
 * 这里只管什么时候接着听、什么时候发、什么时候丢。听到的字一直在输入框里,所以没发成的都自然留着。
 * 主线程上用;松手后的超时由界面掐表调 [timeUp]。
 */
class TalkSession(private val dictation: DictationController) : DictationObserver {
    private val _phase = MutableStateFlow<TalkPhase>(TalkPhase.Idle)
    val phase: StateFlow<TalkPhase> = _phase.asStateFlow()

    var field: TalkField? = null

    private var draft = ""
    private var segmentStart = ""
    private var silentSegments = 0

    /** 上一句还在收尾时又按下的那一次:收了尾才开。手指在这期间做了什么先记在这里 */
    private class Queued(val onStarted: () -> Unit) {
        var held = false
        var cancel = false
        var lock = false
    }

    private var queued: Queued? = null

    val isQueued: Boolean get() = queued != null

    init {
        dictation.observer = this
    }

    private val text get() = field?.text.orEmpty()
    private val heard get() = text != draft

    /** 这一次还开着、还没决定发不发 */
    private val open get() = _phase.value.let { it != TalkPhase.Idle && it != TalkPhase.Finishing }

    /** 手指按下麦克风。已经在听(点一下开的那种)或上一次还没收尾,回假;后者用 [queue] 排上 */
    fun press(): Boolean {
        if (_phase.value != TalkPhase.Idle || dictation.state.value is DictationState.Listening) return false
        draft = text
        silentSegments = 0
        _phase.value = TalkPhase.Pressing
        listen()
        return true
    }

    /**
     * 上一句还在等最后一段时手指又落下:不打断它,等它发出去了马上开新的(开成了调 [onStarted])。
     * 识别器只有一个,新一句要到那时才开始收音。手指一直按着的,最坏丢开头约 0.55 秒
     * (按满 0.4 秒,上一句一个字都还没有时再给 150 毫秒),另加识别器起来的时间
     */
    fun queue(onStarted: () -> Unit) {
        if (_phase.value == TalkPhase.Finishing) queued = Queued(onStarted)
    }

    /** 排着的这一次按满了:上一句已经有字的,按已听到的发掉、开新的;一个字都没有的接着等 */
    fun cutIn() {
        if (queued != null && heard) timeUp()
    }

    /** 这一下不算数(点得太短):排着的撤掉,开了的不要;上一句照常收尾 */
    fun drop() {
        if (queued != null) {
            queued = null
        } else if (open) {
            cancel()
        }
    }

    /** 按够久了,算按住 */
    fun held() {
        queued?.let { it.held = true }
        if (_phase.value == TalkPhase.Pressing) _phase.value = TalkPhase.Holding()
    }

    /** 手指挪到了哪儿:[cancel] 过了上面的线,[lock] 过了左边的线 */
    fun slide(
        cancel: Boolean,
        lock: Boolean,
    ) {
        queued?.let {
            it.cancel = cancel
            it.lock = lock
        }
        if (_phase.value !is TalkPhase.Holding) return
        _phase.value = if (lock) TalkPhase.Locked else TalkPhase.Holding(cancelArmed = cancel)
    }

    /** 手指抬起 */
    fun release() {
        queued?.let {
            if (!it.held) return drop()
            // 按满了、上一句刚好还没到:现在收掉它,让这一次开出来再松手
            timeUp()
        }
        when (val now = _phase.value) {
            // 点一下:听写照常接着跑,写进输入框
            TalkPhase.Pressing -> _phase.value = TalkPhase.Idle

            is TalkPhase.Holding -> if (now.cancelArmed) cancel() else finish()

            else -> Unit
        }
    }

    /** 说完了,发出去 */
    fun finish() {
        if (!open) return
        _phase.value = TalkPhase.Finishing
        dictation.stop()
    }

    /** 这一次不要了 */
    fun cancel() {
        if (_phase.value == TalkPhase.Idle) return
        _phase.value = TalkPhase.Idle
        dictation.discard()
        field?.restore(draft)
    }

    /** 被打断(手势被系统收走、切后台、放行卡弹出):停止收音、不发,字留着。松开之后的不受影响 */
    fun interrupt() {
        queued = null
        if (!open) return
        _phase.value = TalkPhase.Idle
        dictation.stop()
    }

    /** 输入条要没了(断开了、换了一台):打断;正在等最后一段的也不发了,字留着 */
    fun close() {
        interrupt()
        if (_phase.value != TalkPhase.Finishing) return
        _phase.value = TalkPhase.Idle
        dictation.discard()
    }

    /** 最后一段等到头了 */
    fun timeUp() {
        if (_phase.value != TalkPhase.Finishing) return
        _phase.value = TalkPhase.Idle
        // 先作废再发:迟到的整句不能写回清空了的输入框
        dictation.discard()
        if (heard) field?.send() else field?.fail(NOTHING_HEARD_TEXT)
        startQueued()
    }

    private fun startQueued() {
        val next = queued ?: return
        queued = null
        if (!press()) return
        next.onStarted()
        if (next.held) held()
        slide(cancel = next.cancel, lock = next.lock)
    }

    override fun ended(end: DictationEnd): Boolean =
        when {
            _phase.value == TalkPhase.Idle -> false
            _phase.value == TalkPhase.Finishing -> conclude(end).also { startQueued() }
            else -> goOn(end)
        }

    override fun stopped(discarded: Boolean) {
        // 松手之后已经算说定了:停收音不撤销发送,只有这一次被作废才算完。外面叫停的,排着的那一次也不开了
        if (!discarded) queued = null
        if (discarded || open) _phase.value = TalkPhase.Idle
    }

    private fun listen() {
        segmentStart = text
        dictation.toggle(text)
    }

    /** 还按着(或锁着)识别自己收了一段:接着听下一段 */
    private fun goOn(end: DictationEnd): Boolean {
        if (end is DictationEnd.Failed) return giveUp()
        silentSegments = if (text == segmentStart) silentSegments + 1 else 0
        if (silentSegments >= SILENT_SEGMENTS_LIMIT) return giveUp()
        listen()
        return true
    }

    /** 不再接着听。手指正停在取消线上面的,本来就不要这些字,连原因也不必说 */
    private fun giveUp(): Boolean {
        if ((_phase.value as? TalkPhase.Holding)?.cancelArmed == true) {
            cancel()
            return true
        }
        _phase.value = TalkPhase.Idle
        return false
    }

    /** 松手后最后一段到了 */
    private fun conclude(end: DictationEnd): Boolean {
        _phase.value = TalkPhase.Idle
        // 停顿后刚换的那一段是空的,识别服务常对它报「客户端错」「正忙」:前面听到的照发。
        // 网络、音频、服务端的错说不准末段丢没丢话,不发,字留着、写明原因
        val harmless = end is DictationEnd.Failed && end.clientSide && text == segmentStart
        return when {
            end is DictationEnd.Failed && !(harmless && heard) -> false
            heard -> {
                field?.send()
                true
            }
            end is DictationEnd.Silent -> false
            else -> {
                field?.fail(NOTHING_HEARD_TEXT)
                true
            }
        }
    }
}
