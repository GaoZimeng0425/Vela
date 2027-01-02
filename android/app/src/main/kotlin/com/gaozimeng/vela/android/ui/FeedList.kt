package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyItemScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.FeedStartInset
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

/** 翻页的边界:离最顶还有这么多条就先取 */
private const val PAGE_EDGE_ITEMS = 8

/** 对话页的消息列表。怎么滚、怎么动在 [FeedScroll];每一条怎么画在 [FeedItemView] */
@Composable
internal fun FeedList(
    scroll: FeedScroll,
    feed: List<FeedItem>,
    more: Boolean,
    topClear: Dp,
    bottomClear: Dp,
    onLoadOlder: () -> Unit,
    onToggle: (Long) -> Unit,
    onDismissNotice: () -> Unit,
    onResend: (String) -> Unit,
    onDiscard: (String) -> Unit,
    /** 点消息下面那枚「复制」:整条消息的文字交给上面(对话页写进剪贴板、报一声「已复制」) */
    onCopy: (String) -> Unit = {},
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
    onSay: ((String) -> Unit)? = null,
) {
    val scope = rememberCoroutineScope()

    // 接近最顶(反向列表的高号端)且还有更早的:往前翻一页(翻页期间不重复触发,守卫在 ChatModel)
    LaunchedEffect(scroll, feed.size, more) {
        snapshotFlow { scroll.list.layoutInfo.visibleItemsInfo.maxOfOrNull { it.index } ?: 0 }
            .distinctUntilChanged()
            .collect { highest ->
                if (more && highest >= feed.size - PAGE_EDGE_ITEMS) onLoadOlder()
            }
    }

    // 缩没了的几条拿掉之后再摆一次
    var settled by remember { mutableIntStateOf(0) }
    val entries = remember(scroll, feed, settled) { scroll.update(feed) }
    SideEffectOnce(entries) { if (scroll.beforeLayout()) scope.launch { scroll.glideToLatest() } }
    LaunchedEffect(entries) { if (scroll.settleFolds()) settled += 1 }

    // 挪位的动效只给「少了一条、换了次序」用。三种时候不做,做了反而是错的:有一条正在写(每来一段都把上面的往上顶,
    // 追着走会和它叠字)、几条正在长开或缩回去(位置由高度决定)、底下的留白在变(键盘起落,要同一帧跟着走)
    val clear = remember { LastClear() }
    val still = clear.value == bottomClear
    SideEffectOnce(bottomClear) { clear.value = bottomClear }
    val slides = still && !scroll.folding && entries.none { it.item is FeedItem.Draft }

    LazyColumn(
        state = scroll.list,
        reverseLayout = true,
        contentPadding =
        PaddingValues(
            start = FeedStartInset,
            end = DesignTokens.Spacing.lg.dp,
            top = topClear,
            bottom = bottomClear,
        ),
        modifier = modifier,
    ) {
        // 反向列表:第 0 条钉在屏幕底,所以喂「新 → 旧」
        val newestFirst = entries.asReversed()
        itemsIndexed(newestFirst, key = { _, it -> it.key }) { index, entry ->
            Unfolding(entry, moving(entry.item, slides, landing = scroll.landing)) {
                FeedItemView(
                    item = entry.item,
                    continuing = continuesTurn(newestFirst.getOrNull(index + 1)?.item),
                    onToggle = { id ->
                        scroll.anchorTo(entry.key)
                        onToggle(id)
                    },
                    // 点「进行中」那行:滚回底
                    onResumeFollow = { scope.launch { scroll.glideToLatest() } },
                    onDismissNotice = onDismissNotice,
                    onResend = onResend,
                    onDiscard = onDiscard,
                    onCopy = onCopy,
                    now = now,
                    taskCard = taskCard,
                    onOpenTask = onOpenTask,
                    taskKinship = taskKinship,
                    onSay = onSay,
                )
            }
        }
    }
}

/** 上一次的底部留白:只拿来比有没有变,不引起重画 */
private class LastClear {
    var value: Dp = Dp.Unspecified
}

/** [key] 换了的那一次组合做完、还没量之前做一次 */
@Composable
private fun SideEffectOnce(
    key: Any,
    effect: () -> Unit,
) {
    val done = remember { arrayOfNulls<Any>(1) }
    SideEffect {
        if (done[0] !== key && done[0] != key) {
            done[0] = key
            effect()
        }
    }
}

/**
 * 一条新来、挪位、走掉时怎么动。正在写的那条整个不动画(每来一段都变);自己说的话与它的占位不淡入淡出:
 * 占位撤下、真行顶上是同一句话,淡一下就成了闪。写着的那条写完换成真的行([landing])同理,回复不淡入。
 */
private fun LazyItemScope.moving(
    item: FeedItem,
    slides: Boolean,
    landing: Boolean,
): Modifier {
    if (item is FeedItem.Draft) return Modifier
    val kind = (item as? FeedItem.RowItem)?.row?.kindCase
    val said = item is FeedItem.Pending || kind == Row.KindCase.USER
    val landed = landing && kind == Row.KindCase.ASSISTANT
    return Modifier.animateItem(
        fadeInSpec = if (said || landed) null else velaEffects(),
        placementSpec = if (slides) velaSpatial() else null,
        fadeOutSpec = if (said) null else velaEffects(),
    )
}

/** 跟着组头长开、缩回去的那几条:高度连着变,从上沿往下展开 */
@Composable
private fun Unfolding(
    entry: FeedEntry,
    modifier: Modifier,
    content: @Composable () -> Unit,
) {
    val fold = entry.fold
    Box(modifier) {
        if (fold == null) {
            content()
        } else {
            AnimatedVisibility(
                visibleState = fold,
                enter = expandVertically(velaSpatial(), expandFrom = Alignment.Top) + fadeIn(velaEffects()),
                exit = shrinkVertically(velaSpatial(), shrinkTowards = Alignment.Top) + fadeOut(velaEffects()),
            ) { content() }
        }
    }
}

/** 「回到最新」:翻上去之后浮在输入条上方正中的一粒。身后有字滚过,底是实的 */
@Composable
internal fun LatestPill(
    visible: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(velaEffects()) + scaleIn(velaSpatialFast(), initialScale = LATEST_PILL_SCALE),
        exit = fadeOut(velaEffects()) + scaleOut(velaSpatialFast(), targetScale = LATEST_PILL_SCALE),
        modifier = modifier,
    ) {
        PressTarget(onClick = onClick, modifier = Modifier.testTag("feed-latest")) {
            val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
            Row(
                Modifier
                    .clip(shape)
                    .background(VelaColors.backdrop)
                    .background(VelaColors.fillActive)
                    .border(Hairline, VelaColors.glassEdge, shape)
                    .padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
                horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = MaterialSymbols.ExpandMore,
                    contentDescription = null,
                    tint = VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
                Text(text = "回到最新", style = VelaType.label, color = VelaColors.primary)
            }
        }
    }
}

/** 「回到最新」出来与收走时缩到多小 */
private const val LATEST_PILL_SCALE = 0.8f
