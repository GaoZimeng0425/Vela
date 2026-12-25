package com.gaozimeng.vela.android.approvals

import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalEvent
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved

/**
 * 放行卡的状态:一叠在等的卡、几条刚结束还在展示的结局,与 Mac 时刻的校正。
 * 卡直接用契约的消息(proto/vela/remote/v1/approvals.proto)——同一场对话的状态一个做法,手机不另存一份事实。
 *
 * 改动只经 [applyEvent](放行流上的一条事件),是纯函数;规矩照契约注释:
 * snapshot 整份替换手里的;pending 按编号加卡(同编号原位替换);resolved 按编号撤卡、
 * 撤下的在 [ApprovalState.endings] 里停 [ENDING_DISPLAY_MS] 展示结局那句话。
 */
data class ApprovalState(
    /** 在等的卡,按挂出先后,最旧的在前 */
    val pending: List<ApprovalRequest> = emptyList(),
    /** 刚结束、还在展示结局的卡;到点由流撤掉,不在这里数时间 */
    val endings: List<ApprovalEnding> = emptyList(),
    /** 点了放行、还能撤回或正在发的几张;只出现在给界面看的那一份里([ApprovalCenter.visible]) */
    val held: List<ApprovalHold> = emptyList(),
    /** 本机时刻 − Mac 时刻(毫秒):拿最近一条事件带的 server_time_ms 校正,卡的剩余时间用它算 */
    val serverOffsetMs: Long = 0L,
)

/** 一张点了放行、还没了结的卡:[sending] 为假时还能撤回 */
data class ApprovalHold(
    val card: ApprovalRequest,
    val decision: ApprovalDecision,
    val sending: Boolean,
    /** 撤回这一张。放在这里:放行那一叠出在对话页与底部两处,不必每层都传一遍 */
    val undo: () -> Unit = {},
)

/** 一条刚结束、还在展示的卡:结局那句话与展示开始的时刻(本机时钟) */
data class ApprovalEnding(
    val resolved: ApprovalResolved,
    val shownAtMs: Long,
)

/** 结局那句话在卡上停多久(用户定的节奏,交给流的测试换小值) */
const val ENDING_DISPLAY_MS = 4_000L

/** 把放行流上的一条事件应用在状态上,返回新状态;[receivedAtMs] 是收到这条的本机时刻 */
fun ApprovalState.applyEvent(
    event: ApprovalEvent,
    receivedAtMs: Long,
): ApprovalState {
    val offset = receivedAtMs - event.serverTimeMs
    return when (event.kindCase) {
        // 整份替换:重开流后手里不再挂着的卡据此撤掉(Vela 重启后挂着的放行靠这条撤掉);结局展示不受影响
        ApprovalEvent.KindCase.SNAPSHOT -> copy(pending = event.snapshot.pendingList, serverOffsetMs = offset)

        ApprovalEvent.KindCase.PENDING -> {
            val card = event.pending
            val at = pending.indexOfFirst { it.requestId == card.requestId }
            val next =
                if (at < 0) {
                    pending + card
                } else {
                    // 同一张卡又推了一遍(理论上没有):原位替换,不挤乱挂出先后
                    buildList(pending.size) {
                        addAll(pending)
                        set(at, card)
                    }
                }
            copy(pending = next, serverOffsetMs = offset)
        }

        // 按编号撤卡,撤下的展示结局;手里没有这张卡(别处先答完、快照还没到)就忽略
        ApprovalEvent.KindCase.RESOLVED -> {
            val resolved = event.resolved
            if (pending.none { it.requestId == resolved.requestId }) return copy(serverOffsetMs = offset)
            copy(
                pending = pending.filterNot { it.requestId == resolved.requestId },
                endings = endings + ApprovalEnding(resolved, receivedAtMs),
                serverOffsetMs = offset,
            )
        }

        ApprovalEvent.KindCase.KIND_NOT_SET -> copy(serverOffsetMs = offset)
    }
}

/** 到点撤一条结局的展示;撤的还是原来那条才撤(同编号又结束一遍时不动新的) */
fun ApprovalState.expireEnding(ending: ApprovalEnding): ApprovalState = copy(endings = endings.filterNot { it == ending })

/**
 * 卡上那句剩余时间:剩余 = 挂出的时限 − Mac 现在的时刻(本机时刻减去校正)。
 * 按分向上取整,不足一分说「剩不到 1 分」;过了时限(结局还没从流上来)说同样的话。
 */
fun approvalRemainingText(
    deadlineMs: Long,
    serverOffsetMs: Long,
    nowMs: Long,
): String {
    val remainingMs = deadlineMs - (nowMs - serverOffsetMs)
    if (remainingMs <= 0) return "剩不到 1 分"
    val minutes = (remainingMs + 60_000 - 1) / 60_000
    return if (minutes >= 60) "剩 ${minutes / 60} 小时 ${minutes % 60} 分" else "剩 $minutes 分"
}
