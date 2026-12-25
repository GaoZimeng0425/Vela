package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.net.ConversationStream.LiveMac
import com.gaozimeng.vela.android.net.ConversationStream.SendOutcome
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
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
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import java.util.UUID
import kotlin.coroutines.coroutineContext

/** 还没送到的一句话走到哪一步了 */
enum class SendState {
    /** 排着,连上就发 */
    Queued,

    /** 正在发 */
    Sending,

    /** 排了太久,没自动发:过了这么久未必还想说,等用户点一下 */
    Stale,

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
)

/**
 * 发件箱:说出去的话先进这里再发,连不上就排着、存盘,连上之后按先后一句一句发。
 *
 * - 从没发出去过的,排满 [STALE_AFTER_MS] 就不自动发了([SendState.Stale]):隔了这么久,话可能已经不作数。
 * - 发过、没等到回执的,用同一个编号自动再发:Mac 按编号去重,不会执行两次。可它只记 10 分钟,Vela 重启也会忘,
 *   所以过了 [SAFE_RESEND_MS]、或者 Mac 上的 Vela 重启过,就不再自动发([SendState.Unsure])。
 * - 等用户点的那几句不挡后面的。
 */
class Outbox(
    private val scope: CoroutineScope,
    /** 对话已经接上的那台 Mac;没有就先排着 */
    private val live: StateFlow<LiveMac?>,
    private val deliver: suspend (item: PendingSend, mac: LiveMac) -> SendOutcome,
    /** 存盘:哪台 Mac 的、现在这几句 */
    private val save: suspend (token: String, items: List<PendingSend>) -> Unit = { _, _ -> },
    private val now: () -> Long = System::currentTimeMillis,
    /** 没等到回执之后第一次歇多久再发,之后翻倍 */
    private val retryBackoffMs: Long = RETRY_BACKOFF_MS,
) {
    private val _pending = MutableStateFlow<List<PendingSend>>(emptyList())

    /** 还没送到的那几句(最晚的在后) */
    val pending: StateFlow<List<PendingSend>> = _pending.asStateFlow()

    /** 这几句是对哪台 Mac 说的(配对令牌);与 [pending] 同一把锁。null = 存着的还没读出来,先不存盘 */
    private var owner: String? = null
    private val lock = Any()

    /** 存盘排队,最后一次存的总是最新的 */
    private val saving = Mutex()
    private var lastSaved: Pair<String, List<PendingSend>>? = null

    init {
        scope.launch { deliverInOrder() }
        scope.launch { expireOnTime() }
    }

    fun send(text: String) {
        change { it + PendingSend(UUID.randomUUID().toString(), text, createdAt = now()) }
        scope.launch { persist() }
    }

    /** 点了重发:时限从现在重新算。没收下的换一个编号,其余用原来的(万一 Mac 还记得,就不会执行两次) */
    fun resend(requestId: String) {
        change { items ->
            items.map { item ->
                when {
                    item.requestId != requestId || item.state == SendState.Queued || item.state == SendState.Sending -> item
                    item.state == SendState.Rejected -> PendingSend(UUID.randomUUID().toString(), item.text, createdAt = now())
                    else -> PendingSend(item.requestId, item.text, createdAt = now())
                }
            }
        }
        scope.launch { persist() }
    }

    /** 删掉一句。正在发的删不掉:它可能已经到了 Mac */
    fun discard(requestId: String) {
        change { items -> items.filterNot { it.requestId == requestId && it.state != SendState.Sending } }
        scope.launch { persist() }
    }

    /** 手里的不是对 [token] 这台 Mac 说的就清掉(换了一台、解除了配对)。等在存的那一次存完才动,免得清完又写回去 */
    suspend fun forgetOthers(token: String?) {
        saving.withLock {
            synchronized(lock) {
                val someoneElses = owner != null && owner != token
                if (token != null && !someoneElses) return
                owner = null
                _pending.value = emptyList()
            }
        }
    }

    /** 接上存着的那几句,排在刚说的前面。上次正在发的,当没等到回执 */
    suspend fun stage(
        token: String,
        saved: List<PendingSend>?,
    ) {
        saving.withLock {
            synchronized(lock) {
                if (owner == token) return
                owner = token
                val restored = saved.orEmpty().map { if (it.state == SendState.Sending) it.copy(state = SendState.Queued) else it }
                _pending.value = restored + _pending.value
            }
        }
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

    private fun belongsTo(mac: LiveMac): Boolean = synchronized(lock) { owner == null || owner == mac.token }

    /** 处置一句;返回 false = 这句没成、还排着,歇一下再来 */
    private suspend fun attempt(
        item: PendingSend,
        mac: LiveMac,
    ): Boolean {
        val macRestarted = item.firstSentAt != null && item.firstSentBoot != mac.bootId
        val overdue = if (macRestarted) SendState.Unsure else item.overdue(now())
        if (overdue != null) {
            replace(item, item.copy(state = overdue))
            persist()
            return true
        }
        val sending =
            item.copy(
                state = SendState.Sending,
                firstSentAt = item.firstSentAt ?: now(),
                firstSentBoot = item.firstSentBoot ?: mac.bootId,
            )
        // 刚被删掉了
        if (!replace(item, sending)) return true
        // 先记下「发过了」再发:发到一半应用被杀,再打开时知道它可能已经送到
        persist()
        val outcome = deliver(sending, mac)
        when (outcome) {
            SendOutcome.Delivered -> change { items -> items.filterNot { it.requestId == item.requestId } }
            is SendOutcome.Rejected -> replace(sending, sending.copy(state = SendState.Rejected, reason = outcome.reason))
            SendOutcome.NotSent -> replace(sending, item)
            SendOutcome.Failed -> replace(sending, sending.copy(state = SendState.Queued))
        }
        persist()
        return outcome is SendOutcome.Delivered || outcome is SendOutcome.Rejected
    }

    /** 连不上的时候也要到点就改口,不让「连上就发」一直挂着。没有排着的就不看 */
    private suspend fun expireOnTime() {
        _pending.collectLatest { items ->
            while (items.any { it.state == SendState.Queued }) {
                if (items.any { it.overdue(now()) != null }) {
                    change { current -> current.map { item -> item.overdue(now())?.let { item.copy(state = it) } ?: item } }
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

    private suspend fun persist() {
        saving.withLock {
            val current = synchronized(lock) { owner?.let { it to _pending.value } } ?: return
            if (current == lastSaved) return
            save(current.first, current.second)
            lastSaved = current
        }
    }

    companion object {
        /** 从没发出去过的,排满这么久就不自动发 */
        const val STALE_AFTER_MS = 10 * 60_000L

        /** 同一个编号从第一次发起、这么久之内自动重发;比 Mac 记的 10 分钟短一截,留给在路上的那一回 */
        const val SAFE_RESEND_MS = 9 * 60_000L + 30_000L

        private const val RETRY_BACKOFF_MS = 1_000L
        private const val MAX_RETRY_BACKOFF_MS = 15_000L
        private const val EXPIRY_CHECK_MS = 15_000L
    }
}

/** 排着的一句是不是过了自动发的时候。发过的那种,时钟被往回调过也算过了:说不准 Mac 还记不记得 */
private fun PendingSend.overdue(at: Long): SendState? =
    when {
        state != SendState.Queued -> null
        firstSentAt != null -> SendState.Unsure.takeIf { at - firstSentAt !in 0..Outbox.SAFE_RESEND_MS }
        else -> SendState.Stale.takeIf { at - createdAt > Outbox.STALE_AFTER_MS }
    }

private val outboxJson = Json { ignoreUnknownKeys = true }
private val outboxFormat = ListSerializer(PendingSend.serializer())

/** 存进手机的写法 */
fun encodeOutbox(items: List<PendingSend>): ByteArray = outboxJson.encodeToString(outboxFormat, items).toByteArray()

fun decodeOutbox(bytes: ByteArray): List<PendingSend> = outboxJson.decodeFromString(outboxFormat, bytes.decodeToString())
