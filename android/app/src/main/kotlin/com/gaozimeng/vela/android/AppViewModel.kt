package com.gaozimeng.vela.android

import android.util.Log
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.gaozimeng.vela.android.data.PairParseOutcome
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.data.describePairCode
import com.gaozimeng.vela.android.data.parsePairPayload
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.steady
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.distinctUntilChangedBy
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/** 现在该显示哪一页 */
sealed interface Page {
    /** 配对还没从盘上读出来 */
    data object Loading : Page

    /** 还没配对 */
    data object Start : Page

    /** 扫码配对 */
    data object Scan : Page

    /** 配对过了:对话页是主页(第 4 步起) */
    data class Chat(val pairing: Pairing) : Page

    /** 连接设备:从对话页顶栏进的次级页 */
    data class Status(val pairing: Pairing) : Page

    /** 「现在」面板开着:盖在对话页上,点「现在」条或右上角菜单的「任务」进 */
    data class Board(val pairing: Pairing) : Page

    /** 会话:以前的对话,从对话页右上角的菜单进的次级页 */
    data class Conversations(val pairing: Pairing) : Page

    /** 一件任务的卡详情:从「现在」面板或对话里的卡点进去,返回回到来处 */
    data class TaskDetail(
        val pairing: Pairing,
        val taskId: String,
    ) : Page
}

/** 扫到一枚码、还没配上时留在扫码页的提示 */
enum class ScanNotice {
    /** 扫到的是别的码 */
    NotPairCode,

    /** 是配对码,但版本比这个 app 新 */
    NewerVersion,

    /** 是配对码,但没存进手机的存储 */
    NotSaved,
}

/**
 * 整个应用的状态:配对在哪一页、连接是什么状态。
 * 页面由两样东西定:有没有配对、是不是正在扫码。扫成了就翻到对话页,解除了就回到开始页。
 * 连接只在有配对、没点「断开」、又在前台时才连;两样里任何一样后到,都由后到的那个补上。
 * 前后台标记与放行服务共用([foreground],放行通知看它);点开放行通知要亮的卡在 [highlight] 里。
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AppViewModel(
    private val store: PairingStore,
    private val link: RemoteLink,
    /** 与放行服务共用的前后台标记:回前台连、退后台停,同处更新 */
    private val foreground: MutableStateFlow<Boolean> = MutableStateFlow(false),
    now: () -> Long = System::currentTimeMillis,
) : ViewModel() {
    /** 盘上的配对;`loaded` 之前不知道有没有 */
    private data class Stored(val loaded: Boolean = false, val pairing: Pairing? = null)

    /** 盖在对话页上的几页各开着没有;都没开就是对话页。放在一份里,回对话页时一起收([backToChat]),不会漏掉哪一页 */
    private data class Over(
        val status: Boolean = false,
        val board: Boolean = false,
        val conversations: Boolean = false,
        /** 点开了详情的那件任务;null = 没开着详情 */
        val taskId: String? = null,
    )

    private val scanning = MutableStateFlow(false)

    private val over = MutableStateFlow(Over())

    private val _notice = MutableStateFlow<ScanNotice?>(null)

    private val stored: StateFlow<Stored> =
        store.pairing
            .map { Stored(loaded = true, pairing = it) }
            // 读不出来(磁盘坏了之类)当没配对:让人重新扫,不卡在加载。
            // 这里必须留痕:界面回「没配对」而盘上明明有配对时,只有这一条日志能对出来
            .catch {
                Log.w(PAIR_TAG, "配对读盘失败,当没配对:${it.javaClass.simpleName}: ${it.message}")
                emit(Stored(loaded = true))
            }
            .stateIn(viewModelScope, SharingStarted.Eagerly, Stored())

    /** 现在的配对;还没读出来之前也是 null,要知道读没读出来得看 [page] 是不是 Loading */
    val pairing: StateFlow<Pairing?> = stored.map { it.pairing }.stateIn(viewModelScope, SharingStarted.Eagerly, null)

    val page: StateFlow<Page> =
        combine(stored, scanning, over) { saved, scanning, over ->
            when {
                !saved.loaded -> Page.Loading
                scanning -> Page.Scan
                saved.pairing == null -> Page.Start
                over.status -> Page.Status(saved.pairing)
                over.taskId != null -> Page.TaskDetail(saved.pairing, over.taskId)
                over.board -> Page.Board(saved.pairing)
                over.conversations -> Page.Conversations(saved.pairing)
                else -> Page.Chat(saved.pairing)
            }
        }
            .distinctUntilChanged()
            .onEach { Log.i(PAIR_TAG, "页面:${it::class.simpleName}") }
            .stateIn(viewModelScope, SharingStarted.Eagerly, Page.Loading)

    val notice: StateFlow<ScanNotice?> = _notice.asStateFlow()

    /** 「现在」面板开着没有;盖着它的详情页开着时照旧是开着的 */
    val nowOpen: StateFlow<Boolean> = over.map { it.board }.stateIn(viewModelScope, SharingStarted.Eagerly, false)

    /**
     * 给界面看的连接状态:断开着就是「已断开」,不管连接那头在干什么;其余照连接报的捋一遍([steady])。
     * 换了一台 Mac 从头捋:上一台几分钟前在不在线,与这一台无关
     */
    val linkState: StateFlow<LinkState> =
        stored
            .map { it.pairing }
            .distinctUntilChangedBy { it?.token to it?.paused }
            .flatMapLatest { if (it?.paused == true) flowOf(LinkState.Disconnected) else link.state.steady(now) }
            .stateIn(viewModelScope, SharingStarted.Eagerly, link.state.value)

    private var lastCode: String? = null
    private var lastCodeAt = 0L

    /** 点了放行通知、要亮出来的那张卡;亮几秒没人理就收 */
    private val _highlight = MutableStateFlow<String?>(null)
    val highlight: StateFlow<String?> = _highlight.asStateFlow()

    private var highlightJob: Job? = null

    /** 点开推送通知要滚到的那一轮(首行行号;ADR-0061);0 = 不知道哪一轮,只回对话页。过一会儿就清 */
    private val _locate = MutableStateFlow<Long?>(null)
    val locate: StateFlow<Long?> = _locate.asStateFlow()

    private var locateJob: Job? = null

    init {
        // 配对读出来、或者换了一份:在前台就连。冷启动时「回到前台」的回调先于配对读出来,
        // 光靠 onForeground 会漏掉这一次,真机上就是停在一次也不发的「连接中」(2026-12-21 真机实测)。
        // 地址的先后变了不算换配对(那是连上之后记住的排序),不重连
        viewModelScope.launch {
            stored
                // 「没配对」只在读完了之后说:刚起步那一下的空值只是占位,不是盘上的答案
                .onEach { if (it.loaded && it.pairing == null) Log.i(PAIR_TAG, "没配对:盘上没有,或者存下的配对里地址清单是空的") }
                .map { it.pairing }
                // 去重要把「没有配对」也算进去:解除配对发的是空值,不清掉去重的键,
                // 之后重扫同一台 Mac(令牌、地址都没变)会被当成没变、不去连
                .distinctUntilChangedBy { Triple(it?.token, it?.hosts?.toSet(), it?.paused) }
                .filterNotNull()
                .collect { pairing ->
                    // 不记令牌;地址只记个数(地址可以是内网信息,机器名是给人看的)
                    Log.i(PAIR_TAG, "配对读出:${pairing.macName ?: "Mac"},${pairing.hosts.size} 个地址")
                    if (pairing.paused) {
                        link.stop()
                    } else if (foreground.value) {
                        link.start(pairing)
                    }
                }
        }
    }

    fun openScanner() {
        _notice.value = null
        scanning.value = true
    }

    /** 从对话页顶栏或菜单进「连接设备」页 */
    fun openStatus() {
        over.update { it.copy(status = true) }
    }

    /** 从「连接设备」页回到对话页 */
    fun closeStatus() {
        over.update { it.copy(status = false) }
    }

    /** 拉出「现在」面板 */
    fun openBoard() {
        over.update { it.copy(board = true) }
    }

    /** 收起「现在」面板 */
    fun closeBoard() {
        over.update { it.copy(board = false, taskId = null) }
    }

    /** 从对话页的菜单进「会话」页 */
    fun openConversations() {
        over.update { it.copy(conversations = true) }
    }

    /** 从「会话」页回到对话页 */
    fun closeConversations() {
        over.update { it.copy(conversations = false) }
    }

    /** 点开一张任务卡:进卡详情 */
    fun openTask(taskId: String) {
        over.update { it.copy(taskId = taskId) }
    }

    /** 关掉卡详情,回到来处 */
    fun closeTask() {
        over.update { it.copy(taskId = null) }
    }

    fun closeScanner() {
        scanning.value = false
        _notice.value = null
    }

    /** 扫码页每读到一串字就交进来;在相机的线程上调用也行 */
    fun onPairCode(text: String) {
        viewModelScope.launch { handlePairCode(text) }
    }

    private suspend fun handlePairCode(text: String) {
        // 相机一秒给好几帧,同一个码会连着读到:隔一小会儿只处置一次
        val at = System.currentTimeMillis()
        if (text == lastCode && at - lastCodeAt < SAME_CODE_WINDOW_MS) return
        lastCode = text
        lastCodeAt = at
        // 这几条日志只记码的结构(键、类型、长度),不记原码:里面有配对令牌
        Log.i(PAIR_TAG, "扫到一个码:${describePairCode(text)}")

        when (val outcome = parsePairPayload(text)) {
            is PairParseOutcome.Ok -> {
                val lengths = outcome.pairing.hosts.joinToString("/") { "${it.length} 个字符" }
                Log.i(PAIR_TAG, "配对码认下了:${outcome.pairing.hosts.size} 个地址($lengths)")
                // 存下来之后由上面那段看见新配对就去连
                if (store.save(outcome.pairing)) {
                    Log.i(PAIR_TAG, "配对已存盘")
                    // 换了一台 Mac,盖着的那几页还是上一台的:先收掉它们再关扫码页,中间不闪出哪一页
                    backToChat()
                    closeScanner()
                } else {
                    Log.w(PAIR_TAG, "配对没存进盘")
                    _notice.value = ScanNotice.NotSaved
                }
            }

            PairParseOutcome.NewerVersion -> {
                Log.i(PAIR_TAG, "配对码的版本比这个 app 新")
                _notice.value = ScanNotice.NewerVersion
            }

            PairParseOutcome.NotPairCode -> {
                Log.i(PAIR_TAG, "扫到的不是配对码")
                val ticket = ++noticeTicket
                _notice.value = ScanNotice.NotPairCode
                delay(NOTICE_MS)
                // 这中间要是换了别的提示(又扫到别的码),这一张就不作数了
                if (noticeTicket == ticket && _notice.value == ScanNotice.NotPairCode) _notice.value = null
            }
        }
    }

    /** 回到前台:配对过就连 */
    fun onForeground() {
        Log.i(PAIR_TAG, "回到前台,连")
        foreground.value = true
        connectIfWanted()
    }

    /** 有配对、又没断开着,就连(已经在连时等于立刻重来) */
    private fun connectIfWanted() {
        stored.value.pairing?.takeUnless { it.paused }?.let(link::start)
    }

    /** 退到后台:不占着连接 */
    fun onBackground() {
        Log.i(PAIR_TAG, "退到后台,停")
        foreground.value = false
        link.stop()
    }

    /** 点开了放行通知:不管停在哪一页都回到对话页,把那张卡亮出来,亮几秒没人理就收 */
    fun onApprovalTapped(requestId: String) {
        Log.i(PAIR_TAG, "点开放行通知,回对话页亮那张卡")
        backToChat()
        closeScanner()
        _highlight.value = requestId
        highlightJob?.cancel()
        highlightJob =
            viewModelScope.launch {
                delay(HIGHLIGHT_MS)
                if (_highlight.value == requestId) _highlight.value = null
            }
    }

    /** 立刻重来一次,重试的间隔从头算 */
    fun retry() {
        connectIfWanted()
    }

    /** 点开了「做完了」的推送通知(ADR-0061):不管停在哪一页都回到对话页,让列表滚到那一轮;过了一会儿就不再滚 */
    fun onPushTapped(turnRowId: Long) {
        Log.i(PAIR_TAG, "点开推送通知,回对话页滚到那一轮")
        backToChat()
        closeScanner()
        _locate.value = turnRowId
        locateJob?.cancel()
        locateJob =
            viewModelScope.launch {
                delay(LOCATE_MS)
                if (_locate.value == turnRowId) _locate.value = null
            }
    }

    /**
     * 断开:配对留着,但停掉连接与放行服务,不再自己连回去,直到 [connect]。
     * 停连接由上面守着配对的那一段做,放行服务由应用那头跟着配对停([VelaApplication])
     */
    fun disconnect() {
        viewModelScope.launch {
            if (!store.setPaused(true)) Log.w(PAIR_TAG, "断开没存进盘,照旧连着")
        }
    }

    /** 从「已断开」连回去 */
    fun connect() {
        viewModelScope.launch {
            if (!store.setPaused(false)) Log.w(PAIR_TAG, "连上没存进盘,还断着")
        }
    }

    fun unpair() {
        viewModelScope.launch {
            link.stop()
            // 没删掉(盘写不进去):配对还在,就照旧连着,别停在一次也不会发的「连接中」
            if (store.clear()) scanning.value = false else connectIfWanted()
            // 删完再收:从「连接设备」页直接到开始页,中间不闪一下对话页
            backToChat()
        }
    }

    /** 收起盖在对话页上的那几页 */
    private fun backToChat() {
        over.value = Over()
    }

    private var noticeTicket = 0

    private companion object {
        /** 诊断日志的 tag */
        const val PAIR_TAG = "VelaPair"

        /** 同一个码两次处置之间至少隔这么久 */
        const val SAME_CODE_WINDOW_MS = 2_000L

        /** 「不是配对码」这句话停多久 */
        const val NOTICE_MS = 3_000L

        /** 点开通知亮出的那张卡,亮多久(测试按 6 秒推进时钟) */
        const val HIGHLIGHT_MS = 6_000L

        /** 点开推送通知后多久内列表还可以滚到那一轮(刚打开时要等连上、等列表画出来) */
        const val LOCATE_MS = 15_000L
    }
}
