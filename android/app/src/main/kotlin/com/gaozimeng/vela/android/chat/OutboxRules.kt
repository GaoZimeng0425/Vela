package com.gaozimeng.vela.android.chat

/** [Outbox] 里一句话怎么改口的几条规矩;都是纯函数 */

/** 排着的一句是不是过了自动发的时候。算出来是负的(钟往回拨过)也算过了 */
internal fun PendingSend.overdue(at: Long): SendState? =
    when {
        state != SendState.Queued -> null
        firstSentAt == null -> SendState.Stale.takeIf { at - createdAt !in 0..Outbox.STALE_AFTER_MS }
        // 用户点了、还没发出去的:从点的那刻算
        onlyOnce -> SendState.Unsure.takeIf { at - createdAt !in 0..Outbox.STALE_AFTER_MS }
        else -> SendState.Unsure.takeIf { at - firstSentAt !in 0..Outbox.SAFE_RESEND_MS }
    }

/** 在路上、没等到回执的:接着排;只发一回的那种等用户点。别的状态不动 */
internal fun PendingSend.withoutAReceipt(): PendingSend =
    when {
        // 附件传到一半的那句还没发出去过,接着排
        state == SendState.Uploading -> copy(state = SendState.Queued)
        state != SendState.Sending -> this
        onlyOnce -> copy(state = SendState.Unsure)
        else -> copy(state = SendState.Queued)
    }

/**
 * Mac 说有几个附件编号用不了:这句话肯定没执行。把那几个的编号抹掉、接着排,下一回重传后用原来的编号再发;
 * 重传了 [Outbox.MAX_REUPLOADS] 回还这样就报失败。[before] 是发这一回之前的样子
 */
internal fun PendingSend.afterLosingAttachments(
    gone: Set<String>,
    before: PendingSend,
): PendingSend {
    if (reuploads >= Outbox.MAX_REUPLOADS) {
        return copy(state = SendState.Rejected, reason = "附件传上去了,Mac 又说用不了")
    }
    return copy(
        state = SendState.Queued,
        attachments = if (gone.isEmpty()) attachments.withoutIds() else attachments.map { if (it.attachmentId in gone) it.copy(attachmentId = "") else it },
        reuploads = reuploads + 1,
        firstSentAt = before.firstSentAt,
        firstSentBoot = before.firstSentBoot,
    )
}

internal fun List<PendingAttachment>.withoutIds(): List<PendingAttachment> = map { it.copy(attachmentId = "") }

/** 说完之后重新配对过:本来会自动发的都改成等用户点 */
internal fun PendingSend.afterRepairing(): PendingSend =
    when {
        state != SendState.Queued && state != SendState.Uploading && state != SendState.Sending -> this
        firstSentAt == null -> copy(state = SendState.Repaired)
        else -> copy(state = SendState.Unsure)
    }
