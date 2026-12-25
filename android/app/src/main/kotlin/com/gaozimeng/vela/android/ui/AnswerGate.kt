package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.changedToDownIgnoreConsumed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.round
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collectLatest

/**
 * 放行按钮的「停稳了才算数」:几粒按钮刚出现、或刚被挪了位(面板正升起、叠里来了新卡、列表在滚)之后的
 * [SETTLE_MS] 里,点下去的都不算——手是冲着原来那个位置去的,放行与拒绝都不能误点。
 * 手指按下的那一刻就要已经停稳;按住期间又挪了位的,松手也不算。
 *
 * 只是不算数,样子不变灰:一闪一灰比晚这一小会儿更扰人。读屏的双击不经过触摸,只看松手那一刻停没停稳。
 */
@Stable
internal class AnswerGate {
    private val moves = MutableStateFlow(0)
    private var steady = false
    private var pressing = false
    private var pressCounts = false

    /** 这一下算不算数 */
    val counts: Boolean
        get() = steady && (!pressing || pressCounts)

    private var at: IntRect? = null

    /** 现在在窗口里的哪一块(整像素,弹簧收尾时看不出来的那点动静不算);和上一回不一样就是挪了位 */
    fun placed(bounds: IntRect) {
        if (bounds == at) return
        at = bounds
        moved()
    }

    /** 出现了、挪了位、变了大小 */
    private fun moved() {
        steady = false
        pressCounts = false
        moves.value += 1
    }

    fun pressed() {
        pressCounts = steady && (!pressing || pressCounts)
        pressing = true
    }

    fun released() {
        pressing = false
    }

    /** 最后一次挪位之后过了 [SETTLE_MS] 才算停稳 */
    suspend fun settle() {
        moves.collectLatest {
            steady = false
            delay(SETTLE_MS)
            steady = true
        }
    }
}

@Composable
internal fun rememberAnswerGate(): AnswerGate {
    val gate = remember { AnswerGate() }
    LaunchedEffect(gate) { gate.settle() }
    return gate
}

/** 挂在包住几粒按钮的那一块上:它在窗口里的位置(连同整块面板的滑动)与手指的按下松开都告诉 [gate] */
internal fun Modifier.answerGate(gate: AnswerGate): Modifier =
    this
        .onGloballyPositioned { gate.placed(IntRect(it.positionInWindow().round(), it.size)) }
        .pointerInput(gate) {
            awaitPointerEventScope {
                while (true) {
                    // 赶在按钮之前记下按下的那一刻;按钮处理完这一下(收尾那一遍)才算松开
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    if (event.changes.any { it.changedToDownIgnoreConsumed() }) gate.pressed()
                    if (awaitPointerEvent(PointerEventPass.Final).changes.none { it.pressed }) gate.released()
                }
            }
        }
