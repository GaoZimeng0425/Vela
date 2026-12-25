package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalHold
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import kotlinx.coroutines.flow.first

/**
 * 放行卡那一叠里的一格:从卡挂出来、到换成结局那句话、再到收掉,一直是同一格、待在同一个位置。
 * 卡已经从状态里没了、还在往回收的那一小会儿,格子里留着最后的样子。
 */
@Stable
internal class ApprovalSlot(
    val id: String,
    card: ApprovalRequest?,
    ending: ApprovalEnding?,
    settled: Boolean,
) {
    var card by mutableStateOf(card)
    var ending by mutableStateOf(ending)
    var hold by mutableStateOf<ApprovalHold?>(null)
    val shown = MutableTransitionState(settled).apply { targetState = true }
}

/** 状态里的卡与结局摆成一格格:一上来就有的直接在,后来的长出来,没了的收回去再撤 */
@Composable
internal fun rememberApprovalSlots(state: ApprovalState): MutableList<ApprovalSlot> {
    val slots = remember { mutableStateListOf<ApprovalSlot>().apply { place(state, settled = true) } }
    LaunchedEffect(state.pending, state.endings, state.held) { slots.place(state, settled = false) }
    return slots
}

private fun MutableList<ApprovalSlot>.place(
    state: ApprovalState,
    settled: Boolean,
) {
    val pending = state.pending.associateBy { it.requestId }
    val endings = state.endings.associateBy { it.resolved.requestId }
    val held = state.held.associateBy { it.card.requestId }
    for (slot in this) {
        val card = pending[slot.id]
        val ending = endings[slot.id]
        if (card != null) slot.card = card
        // 同一张卡又挂了出来(流重开后的整份):结局那句不作数了
        val hold = held[slot.id]
        if (card != null || ending != null) slot.ending = if (card != null) null else ending
        if (card != null || ending != null || hold != null) slot.hold = hold
        slot.shown.targetState = card != null || ending != null || hold != null
    }
    val known = mapTo(HashSet()) { it.id }
    state.pending.filter { it.requestId !in known }.forEach { add(ApprovalSlot(it.requestId, it, null, settled)) }
    state.endings
        .filter { it.resolved.requestId !in known && it.resolved.requestId !in pending }
        .forEach { add(ApprovalSlot(it.resolved.requestId, null, it, settled)) }
    // 别的页刚点了放行、这一叠才摆出来的:直接是「撤回」那一行
    state.held
        .filter { it.card.requestId !in known }
        .forEach { hold -> add(ApprovalSlot(hold.card.requestId, hold.card, null, settled).also { it.hold = hold }) }
}

/** 一格此刻的样子:有结局出结局;否则点过放行出撤回那一行;都没有是在等的卡 */
internal data class ApprovalFace(
    val ending: ApprovalEnding?,
    val hold: ApprovalHold?,
) {
    val kind
        get() =
            when {
                ending != null -> 2
                hold != null -> 1
                else -> 0
            }
}

/** 画一格 */
@Composable
internal fun MutableList<ApprovalSlot>.SlotView(
    slot: ApprovalSlot,
    content: @Composable (ApprovalFace) -> Unit,
) {
    key(slot.id) {
        AnimatedVisibility(
            visibleState = slot.shown,
            enter = expandVertically(velaSpatial(), expandFrom = Alignment.Top) + fadeIn(velaEffects()),
            exit = shrinkVertically(velaSpatial(), shrinkTowards = Alignment.Top) + fadeOut(velaEffects()),
        ) {
            // 格与格之间的空当算在格子里:收回去时一起收,底下那张不跳
            Box(Modifier.padding(top = DesignTokens.Spacing.sm.dp)) {
                AnimatedContent(
                    targetState = ApprovalFace(slot.ending, slot.hold),
                    contentKey = { it.kind },
                    transitionSpec = {
                        fadeIn(velaEffects()) togetherWith fadeOut(velaEffects()) using
                            SizeTransform(clip = false) { _, _ -> velaSpatial() }
                    },
                    label = "approvalSlot",
                ) { content(it) }
            }
        }
        // 收完了就撤掉这一格
        LaunchedEffect(slot) {
            snapshotFlow { slot.shown.isIdle && !slot.shown.currentState }.first { it }
            this@SlotView.remove(slot)
        }
    }
}
