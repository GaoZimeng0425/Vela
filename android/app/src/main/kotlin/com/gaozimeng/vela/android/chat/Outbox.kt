package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.archiveOwner
import com.gaozimeng.vela.android.net.ConversationStream.LiveMac
import com.gaozimeng.vela.android.net.ConversationStream.SendOutcome
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.Serializable
import kotlinx.serialization.Transient
import kotlinx.serialization.json.Json
import java.util.UUID
import kotlin.coroutines.coroutineContext

/** 还没送到的一句话走到哪一步了 */
enum class SendState {
    /** 排着,连上就发 */
    Queued,

    /** 正在传它带的附件,话还没发出去:删得掉 */
    Uploading,

    /** 正在发 */
    Sending,

    /** 排了太久,没自动发:过了这么久未必还想说,等用户点一下 */
    Stale,

    /** 说完之后重新配对过(同一台 Mac 换了令牌),没自动发:等用户点一下 */
    Repaired,

    /** 发过、没等到回执,又过了能放心重发的时候:送没送到说不准,等用户点一下 */
    Unsure,

    /** Mac 收到了、没收下,原因在 [PendingSend.reason] */
    Rejected,
}

/** 说了、还没送到的一句:列表末尾的本地气泡,不在 [ConversationState] 的行序列里。时刻都是墙上时钟(毫秒) */
@Serializable
data class PendingSend(
    val requestId: String,
    val text: String,
    /** 用户说这句(或点了重发)的时刻 */
    val createdAt: Long = 0,
    /** 这个编号第一次发出去的时刻;null = 从没离开过手机 */
    val firstSentAt: Long? = null,
    /** 第一次发出去时 Mac 上那次启动的编号 */
    val firstSentBoot: String? = null,
    val state: SendState = SendState.Queued,
    /** 没收下的原因,Mac 给的那句 */
    val reason: String = "",
    /** 送没送到说不准、用户点了再发的:只发这一回,又没等到回执就再等用户点 */
    val onlyOnce: Boolean = false,
    val attachments: List<PendingAttachment> = emptyList(),
    /** Mac 说编号用不了、已经重传过几回 */
    val reuploads: Int = 0,
    /** 附件传到几成(0 到 1),只在 [SendState.Uploading] 时有意义;不存盘 */
    @Transient val progress: Float = 0f,
)

/** 存进手机的那一份 */
@Serializable
data class SavedOutbox(
    /** 是哪一次配对时说的(令牌的指纹);与现在的对不上就是重新配对过 */
    val pairedAs: String,
    /** 存的时候墙上时钟是几点:下次打开比这还早,就是往回拨过 */
    val seenAt: Long,
    val items: List<PendingSend>,
)

/**
 * 发件箱:说出去的话先进这里再发,连不上就排着、存盘,连上之后按先后一句一句发。
 *
 * - 从没发出去过的,排满 [STALE_AFTER_MS] 就不自动发了([SendState.Stale]):隔了这么久,话可能已经不作数。
 * - 发过、没等到回执的,用同一个编号自动再发:Mac 按编号去重,不会执行两次。可它只记 10 分钟,Vela 重启也会忘,
 *   所以过了 [SAFE_RESEND_MS]、Mac 上的 Vela 重启过、或者手机的钟往回拨过(说不准过了多久),
 *   就不再自动发([SendState.Unsure])。用户点了再发的只发一回。
 * - 同一台 Mac 换了令牌、重新扫码:话都留着,但不自动发([SendState.Repaired])。
 * - 等用户点的那几句不挡后面的。
 */
class Outbox(
    private val scope: CoroutineScope,
    /** 对话已经接上的那台 Mac;没有就先排着 */
    private val live: StateFlow<LiveMac?>,
    private val deliver: suspend (item: PendingSend, mac: LiveMac) -> SendOutcome,
    /** 存盘:哪台 Mac 的、现在这几句。没存进去返回 false,过一会儿再补 */
    private val save: suspend (pairing: Pairing, saved: SavedOutbox) -> Boolean = { _, _ -> true },
    private val now: () -> Long = System::currentTimeMillis,
    /** 没等到回执之后第一次歇多久再发,之后翻倍 */
    private val retryBackoffMs: Long = RETRY_BACKOFF_MS,
    private val files: OutboxAttachments = OutboxAttachments.None,
) {
    private val _pending = MutableStateFlow<List<PendingSend>>(emptyList())

    /** 还没送到的那几句(最晚的在后) */
    val pending: StateFlow<List<PendingSend>> = _pending.asStateFlow()

    /** 这几句是对哪台 Mac 说的;与 [pending] 同一把锁。null = 存着的还没读出来,先不存盘 */
    private var owner: Pairing? = null

    /** 上次看钟是几点([readClock]);与 [pending] 同一把锁 */
    private var seenAt = 0L
    private val lock = Any()

    /** 存盘排队,最后一次存的总是最新的 */
    private val saving = Mutex()
    private var lastSaved: Pair<String, List<PendingSend>>? = null

    /** 没存进去、正等着补写的那一趟 */
    private var makingUp: Job? = null

    init {
        scope.launch { deliverInOrder() }
        scope.launch { expireOnTime() }
    }

    fun send(
        text: String,
        attachments: List<PendingAttachment> = emptyList(),
    ) {
        val at = readClock()
        change { it + PendingSend(UUID.randomUUID().toString(), text, createdAt = at, attachments = attachments) }
        scope.launch { persist() }
    }

    /**
     * 点了重发:时限从现在重新算。没收下的换一个编号,其余用原来的(万一 Mac 还记得,就不会执行两次)。
     * 送没送到说不准的只发这一回:Mac 从第一次收到那刻起记 10 分钟,点的时候可能正好快忘了
     */
    fun resend(requestId: String) {
        val at = readClock()
        change { items ->
            items.map { item ->
                when {
                    item.requestId != requestId || item.state in ON_THE_WAY -> item
                    // 没收下的重新来过:编号换掉,附件的编号也不留着(传过的还在就回同一个)
                    item.state == SendState.Rejected ->
                        PendingSend(UUID.randomUUID().toString(), item.text, createdAt = at, attachments = item.attachments.withoutIds())

                    item.firstSentAt == null ->
                        PendingSend(item.requestId, item.text, createdAt = at, attachments = item.attachments)

                    else -> item.copy(state = SendState.Queued, createdAt = at, onlyOnce = true)
                }
            }
        }
        scope.launch { persist() }
    }

    /** 删掉一句。正在发的删不掉:它可能已经到了 Mac。正在传附件的删得掉,上传随之取消 */
    fun discard(requestId: String) {
        val gone =
            synchronized(lock) {
                val (dropped, kept) = _pending.value.partition { it.requestId == requestId && it.state != SendState.Sending }
                _pending.value = kept
                dropped
            }
        gone.forEach { files.release(it.attachments, unsent = true) }
        scope.launch { persist() }
    }

    /**
     * 手里的不是对这台 Mac 说的就清掉(换了一台、解除了配对);是同一台换了令牌的,留着等用户点。
     * 等在存的那一次存完才动,免得清完又写回去
     */
    suspend fun forgetOthers(pairing: Pairing?) {
        saving.withLock {
            synchronized(lock) {
                val mine = owner
                if (pairing == null || (mine != null && mine.archiveId != pairing.archiveId)) {
                    owner = null
                    _pending.value.forEach { files.release(it.attachments, unsent = false) }
                    _pending.value = emptyList()
                } else if (mine != null && mine.token != pairing.token) {
                    owner = pairing
                    _pending.value = _pending.value.map { it.afterRepairing() }
                }
            }
        }
        persist()
    }

    /** 接上存着的那几句,排在刚说的前面。上次正在发的,当没等到回执;存了之后重新配对过的,等用户点 */
    suspend fun stage(
        pairing: Pairing,
        saved: SavedOutbox?,
    ) {
        saving.withLock {
            synchronized(lock) {
                if (owner?.token == pairing.token) return
                owner = pairing
                if (saved == null) return@synchronized
                val samePairing = saved.pairedAs == archiveOwner(pairing.token)
                // 先记钟再摆出来:一摆出来就可能开始发
                seenAt = maxOf(seenAt, saved.seenAt)
                _pending.value = saved.items.map { if (samePairing) it.withoutAReceipt() else it.afterRepairing() } + _pending.value
            }
        }
        readClock()
        persist()
    }

    private suspend fun deliverInOrder() {
        var backoff = retryBackoffMs
        while (coroutineContext.isActive) {
            val (item, mac) = nextDeliverable()
            if (attempt(item, mac)) {
                backoff = retryBackoffMs
            } else {
                // 歇一下再发;歇到一半断了线就不用歇满,连回来立刻再发
                withTimeoutOrNull(backoff) { live.first { it == null } }
                backoff = (backoff * 2).coerceAtMost(MAX_RETRY_BACKOFF_MS)
            }
        }
    }

    /** 等到有一句能发:最早排着的那句,并且它要去的那台 Mac 接上了 */
    private suspend fun nextDeliverable(): Pair<PendingSend, LiveMac> =
        combine(_pending, live) { items, mac ->
            val item = items.firstOrNull { it.state == SendState.Queued }
            if (item == null || mac == null || !belongsTo(mac)) null else item to mac
        }.filterNotNull().first()

    private fun belongsTo(mac: LiveMac): Boolean = synchronized(lock) { owner == null || owner?.token == mac.token }

    /** 处置一句;返回 false = 这句没成、还排着,歇一下再来 */
    private suspend fun attempt(
        item: PendingSend,
        mac: LiveMac,
    ): Boolean {
        val at = readClock()
        val macRestarted = item.firstSentAt != null && !item.onlyOnce && item.firstSentBoot != mac.bootId
        val overdue = if (macRestarted) SendState.Unsure else item.overdue(at)
        if (overdue != null) {
            replace(item, item.copy(state = overdue))
            persist()
            return true
        }
        var ready = item
        if (item.attachments.isNotEmpty()) {
            // 先传附件再记「发过了」:传得久不该让这句变成「不确定送到没有」
            val staged =
                if (item.attachments.all { it.attachmentId.isNotEmpty() }) item else item.copy(state = SendState.Uploading, progress = 0f)
            if (!replace(item, staged)) return true
            if (staged != item) persist()
            // 传到一半被删掉、换了 Mac、重新配对过:这一回不作数
            val uploaded = uploadUnlessRemoved(staged) ?: return true
            when (uploaded) {
                is Uploaded.Done -> ready = advance(staged) { it.copy(attachments = uploaded.attachments) } ?: return true

                is Uploaded.Refused -> {
                    advance(staged) { it.copy(state = SendState.Rejected, reason = uploaded.reason) }
                    persist()
                    return true
                }

                Uploaded.Later -> {
                    advance(staged) { it.copy(state = SendState.Queued) }
                    persist()
                    return false
                }
            }
        }
        val sentAt = readClock()
        val sending =
            ready.copy(
                state = SendState.Sending,
                firstSentAt = item.firstSentAt ?: sentAt,
                firstSentBoot = item.firstSentBoot ?: mac.bootId,
            )
        // 刚被删掉了,或者看钟时改了口
        if (!replace(ready, sending)) return true
        // 先记下「发过了」再发:发到一半应用被杀,再打开时知道它可能已经送到
        persist()
        val outcome = deliver(sending, mac)
        // 在路上的时候钟被拨过,先看见它再决定下一步
        readClock()
        if (outcome is SendOutcome.AttachmentsGone) {
            settle(item.requestId) { it.afterLosingAttachments(outcome.ids, before = item) }
            persist()
            return true
        }
        when (outcome) {
            is SendOutcome.AttachmentsGone -> Unit

            SendOutcome.Delivered -> {
                change { items -> items.filterNot { it.requestId == item.requestId } }
                files.release(sending.attachments, unsent = false)
            }

            is SendOutcome.Rejected -> settle(item.requestId) { it.copy(state = SendState.Rejected, reason = outcome.reason) }
            SendOutcome.NotSent -> settle(item.requestId) { if (item.firstSentAt == null) item else it.copy(state = SendState.Queued) }
            SendOutcome.Failed -> settle(item.requestId) { it.withoutAReceipt() }
        }
        persist()
        return outcome is SendOutcome.Delivered || outcome is SendOutcome.Rejected
    }

    /** 传这一句的附件;这句不再是传之前那个状态了(删掉了、清掉了、改口了)就取消上传,返回 null */
    private suspend fun uploadUnlessRemoved(staged: PendingSend): Uploaded? =
        coroutineScope {
            val upload = async { files.upload(staged) { done -> advance(staged) { it.copy(progress = done) } } }
            val watch =
                launch {
                    _pending.first { items -> items.none { it.requestId == staged.requestId && it.state == staged.state } }
                    upload.cancel()
                }
            try {
                upload.await()
            } catch (e: CancellationException) {
                ensureActive()
                null
            } finally {
                watch.cancel()
            }
        }

    /**
     * [staged] 那一句还在原来的状态上就改它,返回改后的样子;否则不动,返回 null。
     * 与 [discard] 同一把锁:删与往下走只有一个算数
     */
    private fun advance(
        staged: PendingSend,
        next: (PendingSend) -> PendingSend,
    ): PendingSend? =
        synchronized(lock) {
            val current = _pending.value.firstOrNull { it.requestId == staged.requestId && it.state == staged.state } ?: return null
            val after = next(current)
            _pending.value = _pending.value.map { if (it === current) after else it }
            after
        }

    /** 连不上的时候也要到点就改口,不让「连上就发」一直挂着。没有排着的就不看 */
    private suspend fun expireOnTime() {
        _pending.collectLatest { items ->
            while (items.any { it.state == SendState.Queued }) {
                val at = readClock()
                if (_pending.value.any { it.overdue(at) != null }) {
                    change { current -> current.map { item -> item.overdue(at)?.let { item.copy(state = it) } ?: item } }
                    // 上面这一改会叫停这一段([collectLatest]),存盘另起
                    scope.launch { persist() }
                    return@collectLatest
                }
                delay(EXPIRY_CHECK_MS)
            }
        }
    }

    private fun change(edit: (List<PendingSend>) -> List<PendingSend>) {
        synchronized(lock) { _pending.value = edit(_pending.value) }
    }

    /** 在路上的那一句有了结果;已经改了口的(路上重新配对过)不动 */
    private fun settle(
        requestId: String,
        next: (PendingSend) -> PendingSend,
    ) = change { items -> items.map { if (it.requestId == requestId && it.state == SendState.Sending) next(it) else it } }

    /**
     * 看一眼钟。比上次看到的还早,就是往回拨过:「第一次发出去过了多久」会算短,可 Mac 那头照旧在忘,
     * 所以发过的都当早就过了时限
     */
    private fun readClock(): Long =
        synchronized(lock) {
            val at = now()
            if (at < seenAt) {
                _pending.value = _pending.value.map { if (it.firstSentAt == null) it else it.copy(firstSentAt = at - SAFE_RESEND_MS - 1) }
            }
            seenAt = at
            at
        }

    /** 把 [before] 原样还在的那一句换成 [after];已经不在或变了就不动,返回 false */
    private fun replace(
        before: PendingSend,
        after: PendingSend,
    ): Boolean =
        synchronized(lock) {
            if (before !in _pending.value) return false
            _pending.value = _pending.value.map { if (it == before) after else it }
            true
        }

    /** 有变就存。没存进去(空间满了)隔一阵补写,补 [SAVE_RETRIES] 次还不行就歇着,下次有变再来 */
    private suspend fun persist() {
        if (saveLatest()) return
        synchronized(lock) {
            if (makingUp?.isActive == true) return
            makingUp =
                scope.launch {
                    repeat(SAVE_RETRIES) {
                        delay(SAVE_RETRY_MS)
                        if (saveLatest()) return@launch
                    }
                }
        }
    }

    /** 把现在这几句存下;返回 false = 没存进去,不记成存过 */
    private suspend fun saveLatest(): Boolean =
        saving.withLock {
            val (mine, saved) =
                synchronized(lock) { owner?.let { it to SavedOutbox(archiveOwner(it.token), seenAt, _pending.value) } } ?: return true
            if (lastSaved == mine.token to saved.items) return true
            save(mine, saved).also { if (it) lastSaved = mine.token to saved.items }
        }

    companion object {
        /** 从没发出去过的,排满这么久就不自动发 */
        const val STALE_AFTER_MS = 10 * 60_000L

        /** 同一个编号从第一次发起、这么久之内自动重发;比 Mac 记的 10 分钟短一截,留给在路上的那一回 */
        const val SAFE_RESEND_MS = 9 * 60_000L + 30_000L

        /** 一句话的附件编号失效后最多重传几回 */
        const val MAX_REUPLOADS = 3

        /** 这几种状态的句子正在走,点「重发」不动它 */
        private val ON_THE_WAY = setOf(SendState.Queued, SendState.Uploading, SendState.Sending)

        private const val RETRY_BACKOFF_MS = 1_000L
        private const val MAX_RETRY_BACKOFF_MS = 15_000L
        private const val EXPIRY_CHECK_MS = 15_000L

        private const val SAVE_RETRY_MS = 30_000L
        private const val SAVE_RETRIES = 10
    }
}

private val outboxJson = Json { ignoreUnknownKeys = true }

/** 存进手机的写法 */
fun encodeOutbox(saved: SavedOutbox): ByteArray = outboxJson.encodeToString(SavedOutbox.serializer(), saved).toByteArray()

fun decodeOutbox(bytes: ByteArray): SavedOutbox = outboxJson.decodeFromString(SavedOutbox.serializer(), bytes.decodeToString())
