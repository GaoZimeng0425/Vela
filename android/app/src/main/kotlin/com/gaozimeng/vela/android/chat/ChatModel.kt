package com.gaozimeng.vela.android.chat

import com.gaozimeng.vela.android.net.ConversationStream
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 对话页要的东西,都在对话流([ConversationStream])之上:
 * 发话的本地占位与本地提示、轮与工具组的展开状态,以及几个动作。
 * 列表状态与流本身在 [chat] 与 [health] 里,视图只读。
 */
class ChatModel(
    private val scope: CoroutineScope,
    private val stream: ConversationStream,
) {
    /** 对话页的列表状态(整份,旧 → 新) */
    val chat: StateFlow<ConversationState> get() = stream.chat

    /** 对话流的健康度(顶栏用) */
    val health: StateFlow<ConversationStream.Health> get() = stream.health

    private val _pending = MutableStateFlow<List<PendingSend>>(emptyList())

    /** 发出去、还没等到回的那几句(最晚的在后) */
    val pending: StateFlow<List<PendingSend>> = _pending.asStateFlow()

    private val _notice = MutableStateFlow<ChatNotice?>(null)

    /** 现在的本地提示;下一次动作或点了它就收 */
    val notice: StateFlow<ChatNotice?> = _notice.asStateFlow()

    private val _expanded = MutableStateFlow<Set<Long>>(emptySet())

    /** 点开过的:轮首行行号与工具组首行行号混在一处,只记用户点过的 */
    val expanded: StateFlow<Set<Long>> = _expanded.asStateFlow()

    init {
        // 代变了(换了场对话):展开的是旧行的行号,全部收起
        scope.launch {
            stream.chat
                .map { it.generation }
                .distinctUntilChanged()
                .drop(1)
                .collect { _expanded.value = emptySet() }
        }
    }

    /** 发一句话:输入框清空之后调,本地占位先上,`Send` 回来就撤 */
    fun send(rawText: String) {
        val text = rawText.trim()
        if (text.isEmpty()) return
        _notice.value = null
        val requestId = UUID.randomUUID().toString()
        _pending.value = _pending.value + PendingSend(requestId, text)
        scope.launch {
            when (stream.send(text, requestId)) {
                ConversationStream.SendOutcome.Delivered -> withdraw(requestId)

                ConversationStream.SendOutcome.Rejected -> {
                    withdraw(requestId)
                    _notice.value = ChatNotice.SendRejected
                }

                ConversationStream.SendOutcome.Failed -> {
                    withdraw(requestId)
                    _notice.value = ChatNotice.SendFailed
                }
            }
        }
    }

    /** 停止,等于 Mac 上按 Esc;没停成给一句提示 */
    fun stop() {
        _notice.value = null
        scope.launch {
            if (!stream.stop()) _notice.value = ChatNotice.StopFailed
        }
    }

    private val loadingHistory = AtomicBoolean(false)

    /** 列表滚到接近顶部时往前翻一页;翻页期间不重复触发 */
    fun loadOlder() {
        if (!loadingHistory.compareAndSet(false, true)) return
        scope.launch {
            try {
                stream.loadOlder()
            } finally {
                loadingHistory.set(false)
            }
        }
    }

    /** 点了一轮的组头或一个工具组:展开 ↔ 收起 */
    fun toggle(key: Long) {
        _expanded.value =
            if (key in _expanded.value) {
                _expanded.value - key
            } else {
                _expanded.value + key
            }
    }

    /** 点了本地提示那行:收掉 */
    fun dismissNotice() {
        _notice.value = null
    }

    /** 出一条本地提示(命令的告知与错误从这里走对话页现成的末尾提示行) */
    fun showNotice(notice: ChatNotice) {
        _notice.value = notice
    }

    /** 出一句现成的话(如 /compact 做成了 Mac 回的那句告知) */
    fun announce(text: String) {
        showNotice(ChatNotice.Text(text))
    }

    private fun withdraw(requestId: String) {
        _pending.value = _pending.value.filterNot { it.requestId == requestId }
    }
}
