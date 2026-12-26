package com.gaozimeng.vela.android.data

import com.gaozimeng.vela.android.chat.Outbox
import com.gaozimeng.vela.android.chat.conversationFromArchive
import com.gaozimeng.vela.android.chat.decodeOutbox
import com.gaozimeng.vela.android.chat.toArchive
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.TaskSnapshot
import com.gaozimeng.vela.android.tasks.taskStateFromArchive
import com.gaozimeng.vela.android.tasks.toArchive
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 管手机上存的那一份([LocalArchive])跟着配对走:
 * 有配对就把上次的对话、任务卡、还没送到的话摆出来,之后有变就存;换了一台 Mac 先清掉手里上一台的;
 * 同一台 Mac 换了令牌、重新扫码([Pairing.archiveId] 没变)什么都不清。
 * 解除配对连盘上的一起删。断开着([Pairing.paused])照样摆着看。
 */
class ArchiveKeeper(
    private val scope: CoroutineScope,
    private val archive: LocalArchive,
    private val pairing: Flow<Pairing?>,
    private val conversation: ConversationStream,
    private val tasks: TaskStream,
    private val outbox: Outbox,
    /** 不再是原来那台 Mac 了:别处留着的它的东西(命令候选、任务详情)也清掉 */
    private val onLeaveMac: () -> Unit = {},
    /** 排着的话读出来了(或没配对):给出它们还要的附件,别处多出来的拷贝可以清了 */
    private val onSettled: suspend (queued: Set<String>) -> Unit = {},
    /** 对话与任务最多这么久存一次:流式写着的时候每来一段都变,不能每段都写盘 */
    private val saveEveryMs: Long = SAVE_EVERY_MS,
) {
    fun start() {
        scope.launch {
            var previous: Pairing? = null
            pairing.distinctUntilChangedBy { it?.token }.collectLatest { current ->
                if (current == null || current.archiveId != previous?.archiveId) {
                    conversation.forgetOthers(current?.token)
                    tasks.forgetOthers(current?.token)
                    if (previous != null) onLeaveMac()
                }
                previous = current
                outbox.forgetOthers(current)
                if (current == null) {
                    archive.clear()
                    onSettled(emptySet())
                } else {
                    keep(current)
                }
            }
        }
    }

    private suspend fun keep(pairing: Pairing) {
        val token = pairing.token
        val owner = pairing.archiveId
        coroutineScope {
            launch {
                outbox.stage(pairing, archive.read(LocalArchive.Slot.Outbox, owner, ::decodeOutbox))
                onSettled(outbox.pending.value.flatMap { item -> item.attachments.map { it.uploadId } }.toSet())
            }
            launch {
                val saved =
                    archive.read(LocalArchive.Slot.Conversation, owner) {
                        conversationFromArchive(ConversationSnapshot.parseFrom(it))
                    }
                conversation.stage(token, saved)
                saveChanges(LocalArchive.Slot.Conversation, owner, conversation.chat) {
                    conversation.contentOf(token)?.toArchive()?.toByteArray()
                }
            }
            launch {
                val saved = archive.read(LocalArchive.Slot.Tasks, owner) { taskStateFromArchive(TaskSnapshot.parseFrom(it)) }
                tasks.stage(token, saved)
                saveChanges(LocalArchive.Slot.Tasks, owner, tasks.tasks) { tasks.contentOf(token)?.toArchive()?.toByteArray() }
            }
        }
    }

    /** [changes] 有变就存,存完歇 [saveEveryMs] 再看;歇的时候变了几次都只存最后的样子。存的样子没变就不写盘 */
    private suspend fun saveChanges(
        slot: LocalArchive.Slot,
        owner: String,
        changes: Flow<*>,
        content: () -> ByteArray?,
    ) {
        var last: ByteArray? = null
        changes.collect {
            val bytes = withContext(Dispatchers.Default) { content() }
            if (bytes != null && !bytes.contentEquals(last) && archive.write(slot, owner, bytes)) last = bytes
            delay(saveEveryMs)
        }
    }

    private companion object {
        const val SAVE_EVERY_MS = 2_000L
    }
}
