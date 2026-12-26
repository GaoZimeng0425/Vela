package com.gaozimeng.vela.android.ui

import androidx.compose.animation.core.MutableTransitionState
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.interaction.DragInteraction
import androidx.compose.foundation.lazy.LazyListItemInfo
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import kotlin.math.abs

/** 离底超过这么远就算翻上去了:不再自动跟着新内容走,并给出「回到最新」(docs/research/mobile-prd.md 第 6 节) */
val LatestThreshold: Dp = 56.dp

/** 一次展开的行超过这么多就不逐行长高,直接摆好再淡入:从零高长起来的那一拍要把它们全部排一遍版 */
internal const val UNFOLD_LIMIT = 12

/** 列表项的稳定键:行用行号,组用组号,末尾的本地几样各一个 */
internal fun feedKey(item: FeedItem): Any =
    when (item) {
        is FeedItem.RowItem -> "r${item.row.id}"
        is FeedItem.TurnHeader -> "h${item.turnId}"
        is FeedItem.ToolGroup -> "g${item.groupId}"
        is FeedItem.Draft -> "draft"
        FeedItem.Running -> "running"
        is FeedItem.Pending -> "p${item.send.requestId}"
        is FeedItem.Notice -> "notice"
    }

/** 这一条是不是展开着的组头;别的都是假 */
private fun FeedItem.isUnfolded(): Boolean =
    when (this) {
        is FeedItem.TurnHeader -> expanded
        is FeedItem.ToolGroup -> expanded
        else -> false
    }

/** 列表上的一条。[fold]:跟着某个组头展开、收起的那几条,高度连着变;别的行没有 */
internal class FeedEntry(
    val item: FeedItem,
    val fold: MutableTransitionState<Boolean>? = null,
) {
    val key: Any = feedKey(item)

    /** 正在缩回去:组头已经收了,等高度走完才真的拿掉 */
    val leaving: Boolean get() = fold?.targetState == false

    val folding: Boolean get() = fold != null && !fold.isIdle
}

/**
 * 列表上现在该摆哪几条(旧 → 新)。[shown] 是上一次摆的,[feed] 是新拼出来的;
 * [toggled] = 这一次是点了组头:多出来的几条从零高长开,少掉的几条留在原处缩回去、走完才拿掉
 * (只留 [onScreen] 里看得见的,看不见的直接拿掉);不是点组头的增减照直换。
 */
internal fun mergeEntries(
    shown: List<FeedEntry>,
    feed: List<FeedItem>,
    toggled: Boolean,
    onScreen: Set<Any>,
): List<FeedEntry> {
    val before = shown.associateBy { it.key }
    val grows = toggled && feed.count { feedKey(it) !in before } <= UNFOLD_LIMIT
    val merged = ArrayList<FeedEntry>(feed.size)
    feed.mapTo(merged) { item ->
        val old = before[feedKey(item)]
        when {
            // 缩到一半又点开:从当下的高度接着长回来
            old != null -> FeedEntry(item, old.fold?.also { it.targetState = true })
            grows -> FeedEntry(item, MutableTransitionState(false).apply { targetState = true })
            else -> FeedEntry(item)
        }
    }

    val now = feed.mapTo(HashSet()) { feedKey(it) }
    shown.forEachIndexed { index, entry ->
        if (entry.key in now) return@forEachIndexed
        val stays = if (entry.leaving) entry.folding else toggled && entry.key in onScreen
        if (!stays) return@forEachIndexed
        val fold = (entry.fold ?: MutableTransitionState(true)).apply { targetState = false }
        // 接在原来的上一条后面;上一条也是留下来缩的,这时已经先放回去了
        val previous = shown.getOrNull(index - 1)?.key
        merged.add(merged.indexOfFirst { it.key == previous } + 1, FeedEntry(entry.item, fold))
    }
    return merged
}

/**
 * 消息列表怎么滚、怎么动。列表是反向的:第 0 条钉在屏幕底。
 *
 * - **跟不跟**([following]):停在底时跟着新内容走;手指一拖就不跟,拖回离底 [LatestThreshold] 以内又跟上。
 *   按「有没有在跟」记,不按当下的位置算:滚向新内容的半路上又来一条,位置还没到底,照样算在跟。
 * - **点开、收起一轮或一个工具组**:点的那一行留在原处,底下的东西往下让(DESIGN.md「开合只有一种做法」)。
 *   反向的列表自己会把组头往上顶,所以高度变着的每一帧都把它按回原来的位置。
 * - **翻上去在看、最末一条还在写**:那一条往下长,看着的字不动。
 */
@Stable
internal class FeedScroll(val list: LazyListState, private val threshold: Int) {
    /** 跟着新内容走 */
    var following by mutableStateOf(true)
        private set

    /** 这一次是写着的那条写完了、换成真的行:同一段字已经在屏上,再淡入一次就成了闪 */
    var landing = false
        private set

    /** 现在摆在列表上的(旧 → 新),连同正在缩回去的 */
    var entries: List<FeedEntry> = emptyList()
        private set

    /** 有几条正在长开或缩回去:这期间位置由高度决定,不另做挪位的动效 */
    val folding: Boolean get() = entries.any { it.folding }

    private var feed: List<FeedItem> = emptyList()
    private var dragging = false

    /** 下一次变化之后滚到底,不管现在翻在哪儿:自己刚发了一句 */
    private var returning = false

    /** 正在自己滚(不是手指)的有几趟:这期间离底远不算「翻上去了」。新的一趟会打断旧的,所以要数,不能只记开关 */
    private var glides = 0

    /** 说好了要滚、还没开始 */
    private var glideDue = false

    /** 点的那个组头,与它的底边离列表起点(屏幕底)多远 */
    private class Anchor(val key: Any, val offset: Int)

    private var anchor: Anchor? = null

    val nearLatest: Boolean
        get() = list.firstVisibleItemIndex == 0 && list.firstVisibleItemScrollOffset <= threshold

    /** 停在底:跟着新内容走,或离底不远。不算停在底时才出「回到最新」 */
    val atLatest: Boolean
        get() = following || nearLatest

    /** 自己发了一句:翻在哪儿都回到底 */
    fun returnToLatest() {
        returning = true
    }

    /** 点了一个组头:记住它在哪儿 */
    fun anchorTo(key: Any) {
        anchor = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }?.let { Anchor(key, it.offset) }
    }

    /** 拼出新的一份列表就来一次(组合里调):算出该摆哪几条 */
    fun update(next: List<FeedItem>): List<FeedEntry> {
        // 同一份再来:刚拿掉缩完的几条
        if (next === feed) return entries
        val target = anchor?.key
        val toggled =
            target != null &&
                feed.firstOrNull { feedKey(it) == target }?.isUnfolded() != next.firstOrNull { feedKey(it) == target }?.isUnfolded()
        // 点了却什么都没开合:那一行不用按着
        if (!toggled && !folding) anchor = null
        entries = mergeEntries(entries, next, toggled, onScreen = list.layoutInfo.visibleItemsInfo.mapTo(HashSet()) { it.key })
        landing = feed.any { it is FeedItem.Draft } && next.none { it is FeedItem.Draft }
        feed = next
        return entries
    }

    /**
     * 新的一份摆上去、还没量之前来一次:此刻列表手里还是上一次量出来的位置。
     * 回 true 说明最末来了新的一条、又在跟着走,该滚过去([glideToLatest])。
     */
    fun beforeLayout(): Boolean {
        val held = anchor
        if (held != null) {
            hold(held)
            return false
        }
        val first = list.layoutInfo.visibleItemsInfo.firstOrNull() ?: return false
        val arrived = first.index == 0 && first.key != entries.lastOrNull()?.key
        if (returning || (following && (arrived || first.index != 0))) {
            returning = false
            following = true
            glideDue = true
            return true
        }
        if (!following && !arrived) keepReading(first)
        return false
    }

    /** 翻上去在看,最末那条还在写:它的上沿不动,新写的字往下长 */
    private fun keepReading(first: LazyListItemInfo) {
        if (first.index != 0 || entries.size < 2 || list.isScrollInProgress) return
        if (entries.last().item !is FeedItem.Draft) return
        list.requestScrollToItem(1, -(first.offset + first.size))
    }

    private fun hold(held: Anchor) {
        // 手指来滚了:放开,听手指的
        if (list.isScrollInProgress) {
            anchor = null
            return
        }
        val index = entries.indexOfLast { it.key == held.key }
        if (index >= 0) list.requestScrollToItem(entries.lastIndex - index, -held.offset)
    }

    /**
     * 等长开、缩回去的几条走完,高度变着的每一帧都把点的那一行按回原处;走完把缩没了的从列表上拿掉。
     * 列表变了要再摆一次就回 true。最多等 [FOLD_LIMIT_NANOS]:没排到屏上的几条自己不会走完。
     */
    suspend fun settleFolds(): Boolean {
        if (anchor == null && !folding) return false
        var began = 0L
        do {
            val spent =
                withFrameNanos { now ->
                    if (began == 0L) began = now
                    anchor?.let(::hold)
                    now - began
                }
        } while (folding && spent < FOLD_LIMIT_NANOS)
        anchor = null
        val settled = entries.filterNot { it.leaving }.map { if (it.folding) FeedEntry(it.item) else it }
        if (settled == entries) return false
        entries = settled
        return true
    }

    /** 滚到最新的一条 */
    suspend fun glideToLatest() {
        glides += 1
        glideDue = false
        following = true
        try {
            // 新来的那一条先量出来再滚:没量之前看着像已经在底了
            withFrameNanos {}
            if (list.firstVisibleItemIndex > NEARBY_ITEMS) list.scrollToItem(NEARBY_ITEMS)
            // 前面还有几条没量过,一次滚不准就接着滚;次数有上限
            repeat(MAX_GLIDES) {
                val left = distanceToLatest()
                if (left <= 0f) return
                list.animateScrollBy(-left, velaSpatial())
            }
            list.scrollToItem(0)
        } finally {
            glides -= 1
        }
    }

    /** 可视范围顶上(顶栏底下)那一条的键,只认 [known] 的;在 derivedStateOf 里读 */
    fun topKey(known: (Any) -> Boolean): Any? {
        val info = list.layoutInfo
        // 差不到一个像素的不算:停在顶上的那一条上面还挨着上一条
        return info.visibleItemsInfo.lastOrNull { it.offset < info.topLine - 1 && known(it.key) }?.key
    }

    /**
     * 跳到列表上 [key] 那一条,让它的上沿停在可视范围顶上;离得远先跳近、只走最后一段。
     * 这是翻去看历史:不再跟着新内容走;够不到顶上、停在离底不远处的(最后一轮)照旧跟着。
     * 系统关了动画时 Compose 自己让它直接到位。
     */
    suspend fun jumpTo(key: Any) {
        if (indexOf(key) == null) return
        glides += 1
        anchor = null
        glideDue = false
        returning = false
        following = false
        try {
            var assumed = if (onScreen(key) == null) approach(key) else 0f
            for (attempt in 0 until MAX_GLIDES) {
                // 量不到的时候按跳近那一步摆的距离走
                val left = aboveTop(key) ?: assumed
                assumed = 0f
                if (abs(left) < 1f || list.animateScrollBy(left, velaSpatial()) == 0f) break
            }
        } finally {
            glides -= 1
        }
        following = nearLatest
    }

    /** 不在屏上的:先摆到离终点半屏的地方,从它来的那个方向。回还要走多远(px) */
    private suspend fun approach(key: Any): Float {
        val index = indexOf(key) ?: return 0f
        val older = index > list.firstVisibleItemIndex
        list.scrollToItem(index)
        val size = onScreen(key)?.size ?: return 0f
        val line = list.layoutInfo.topLine
        val travel = if (older) line / 2 else -line / 2
        list.scrollToItem(indexOf(key) ?: return 0f, -(line - size + travel))
        return travel.toFloat()
    }

    // 找屏上的、要滚去的那一条都按键现找:跳到一半最末来了新行,下标就全往后挪了

    /** 这个键现在排第几(从屏幕底数);列表上没有了是 null */
    private fun indexOf(key: Any): Int? {
        val at = entries.indexOfLast { it.key == key }
        return if (at < 0) null else entries.lastIndex - at
    }

    private fun onScreen(key: Any): LazyListItemInfo? = list.layoutInfo.visibleItemsInfo.firstOrNull { it.key == key }

    /** 这一条的上沿还高出可视范围顶上多少(px);不在屏上是 null */
    private fun aboveTop(key: Any): Float? = onScreen(key)?.let { (it.offset + it.size - list.layoutInfo.topLine).toFloat() }

    /** 可视范围顶上离列表起点(屏幕底)多远 */
    private val LazyListLayoutInfo.topLine: Int get() = viewportEndOffset - afterContentPadding

    /** 离底多远(px);底下还没量过的几条按看得见的平均高度估 */
    private fun distanceToLatest(): Float {
        val items = list.layoutInfo.visibleItemsInfo
        val first = items.firstOrNull() ?: return 0f
        val average = items.sumOf { it.size } / items.size.toFloat()
        return first.index * average - first.offset
    }

    /** 看着手指:拖起来就不跟,停在离底不远处又跟上 */
    suspend fun watchFinger() {
        list.interactionSource.interactions.collect { interaction ->
            when (interaction) {
                is DragInteraction.Start -> {
                    dragging = true
                    following = false
                }

                is DragInteraction.Stop, is DragInteraction.Cancel -> {
                    dragging = false
                    if (nearLatest) following = true
                }
            }
        }
    }

    /** 看着位置。不等停下再算:松手时还在底附近、惯性把它带出去的半路上来一条新的,那时就已经不跟了 */
    suspend fun watchPosition() {
        snapshotFlow { nearLatest to list.isScrollInProgress }.collect { (near, _) ->
            when {
                dragging || glideDue || glides > 0 -> Unit
                else -> following = near
            }
        }
    }

    private companion object {
        /** 翻得很远时先跳到离底这么多条的地方再滚,不把中间几十屏都滚一遍 */
        const val NEARBY_ITEMS = 8

        const val MAX_GLIDES = 4

        const val FOLD_LIMIT_NANOS = 1_000_000_000L
    }
}

@Composable
internal fun rememberFeedScroll(): FeedScroll {
    val list = rememberLazyListState()
    val threshold = with(LocalDensity.current) { LatestThreshold.roundToPx() }
    val scroll = remember(list, threshold) { FeedScroll(list, threshold) }
    LaunchedEffect(scroll) { scroll.watchFinger() }
    LaunchedEffect(scroll) { scroll.watchPosition() }
    return scroll
}
