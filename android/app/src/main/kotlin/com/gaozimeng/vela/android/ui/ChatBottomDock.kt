package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.ScrimBack
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.ScrimFade
import com.gaozimeng.vela.android.ui.theme.TouchTarget

/**
 * 对话页底部那一叠,浮在列表上、贴着屏幕底(docs/design/chat-window.md「手机上的对话页」的「浮层的身后」):
 * 放行卡([approvals])在上,「现在」条([now])居中,输入条([input])在下,整条身后是 [ScrimBack]。
 *
 * - **键盘**:整叠垫在键盘之上,垫的高度取键盘([WindowInsets.ime])与导航栏([WindowInsets.navigationBars])
 *   里较高的那个([bottomInset]),只在这里垫一次。窗口在清单里声明了 adjustResize(AndroidManifest.xml),
 *   系统不动窗口、不整窗上推,键盘的高度只从这里进布局——不声明的话系统按默认多半会自己把窗口推上去一次
 *   (Compose 的视图在系统眼里不是可滚动容器),这里再垫一次,输入条就被顶起两倍键盘高度
 *   (2026-12-23 用户报的「键盘弹出时输入条上滑了很长一段距离」)。
 *   垫在身后那一层的里面:输入条以下直到屏幕底都有实底,导航条旁边不会露出半行字。
 * - **高度不够时**(键盘开着、放行卡又多):输入条先拿够自己的高度,放行卡用剩下的,放不下就在那一叠里滚([ApprovalRoom]);
 *   没有卡时放行那一块不占高度。命令弹窗、换挡的小卡不在这一叠里占高度,从输入条往上浮着画(floatAbove)。这靠的是 Compose 的 Column 先量不带 weight 的子项、再量带 weight 的:
 *   输入条不带,所以先拿到完整的约束;放行那一块带 weight。给 [input] 也套 weight 会让这个次序失效。
 * - [reserveTop]:顶上至少留出这么多不占(按住说话时给顶栏与几行对话)。放行那一叠因此放不下时收成一行、不带按钮([ApprovalRoom])。
 * - [cover]:画在放行卡与身后那一层之上、输入条之下,自己不占高度([coverPage])。换挡的小卡开着时压暗整页用它:
 *   放在这一叠外面的话,盖不住这一叠,输入条四周会比别处亮一块。
 * - [onHeight]:量出来的高度,连外沿那一小段渐变([ScrimFade])、不含键盘让出的那一段;列表的底部留白跟着它走。
 */
@Composable
internal fun ChatBottomDock(
    onHeight: (Int) -> Unit,
    modifier: Modifier = Modifier,
    layer: GraphicsLayer? = null,
    blurEnabled: Boolean = false,
    bottomInset: WindowInsets = WindowInsets.navigationBars.union(WindowInsets.ime),
    approvals: @Composable ColumnScope.() -> Unit = {},
    /** 输入条上方常驻的那一行(「现在」条);换挡的小卡开着时与别的一起压暗 */
    now: @Composable () -> Unit = {},
    cover: @Composable () -> Unit = {},
    reserveTop: Dp = 0.dp,
    /** 在等的那几张放行的请求编号([ApprovalRoom]) */
    waiting: List<String> = emptyList(),
    input: @Composable () -> Unit = {},
) {
    val fade = with(LocalDensity.current) { ScrimFade.roundToPx() }
    ScrimBack(layer = layer, blurEnabled = blurEnabled, fromTop = false, modifier = modifier.padding(top = reserveTop)) {
        DockLayout(
            bottomInset = bottomInset,
            approvalsWaiting = waiting.isNotEmpty(),
            talking = reserveTop > 0.dp,
            modifier =
            Modifier
                .fillMaxWidth()
                .windowInsetsPadding(bottomInset)
                .onSizeChanged { onHeight(it.height + fade) },
            approvals = {
                ApprovalRoom(ids = waiting, talking = reserveTop > 0.dp, content = approvals)
            },
            now = now,
            cover = cover,
            input = input,
        )
    }
}

/** 输入条与放行卡之间对地方的两句话 */
internal class ApprovalRoomKept {
    /** 输入条要给上面的放行卡让出多高(px);输入条量自己时扣掉它,小卡能用的高度不受影响 */
    var px by mutableIntStateOf(0)

    /** 输入条量完写在这里:它为此把附件块压矮了 */
    var squeezed = false

    /** 放行卡的按钮量完写在这里:命令露够一行、几粒按钮整个摆得下要多高(px)。四粒一行一个时比三行触控区高得多 */
    private val cards = mutableStateMapOf<String, Int>()

    /** 一叠里要得最多的那张:各记各的,后量的、走掉的都不顶掉别人 */
    val card: Int get() = cards.values.maxOrNull() ?: 0

    fun need(
        id: String,
        height: Int,
    ) {
        if (cards[id] != height) cards[id] = height
    }

    fun gone(id: String) {
        cards.remove(id)
    }
}

internal val LocalApprovalRoomKept = compositionLocalOf<ApprovalRoomKept?> { null }

/**
 * 放行卡、「现在」条、输入条从上到下摆,输入条先量、放行卡用剩下的。高度不够时([available] 不写死机型、不看横竖屏):
 * 放行卡在等、或键盘升着时先收掉「现在」条;放行卡在等就给它留一块,输入条在余下的高度里压附件块、再不够就在里面滚([ComposerSurface])
 */
@Composable
private fun DockLayout(
    bottomInset: WindowInsets,
    approvalsWaiting: Boolean,
    talking: Boolean,
    approvals: @Composable () -> Unit,
    now: @Composable () -> Unit,
    cover: @Composable () -> Unit,
    input: @Composable () -> Unit,
    modifier: Modifier = Modifier,
) {
    val navigation = WindowInsets.navigationBars
    val kept = remember { ApprovalRoomKept() }
    CompositionLocalProvider(LocalApprovalRoomKept provides kept) {
        Layout(contents = listOf(approvals, now, cover, input), modifier = modifier) { (rooms, nows, covers, inputs), constraints ->
            val width = constraints.maxWidth
            var left = constraints.maxHeight
            val typing = bottomInset.getBottom(this) > navigation.getBottom(this)
            val loose = constraints.copy(minWidth = 0, minHeight = 0)
            val nowLines = nows.map { it.measure(loose) }
            val nowHeight = nowLines.sumOf { it.height }
            // 放行卡整张摆着时,「现在」条让不让要看输入条实际多高,量完才知道;别的时候先定,键盘升着按估的高度
            val cardUp = approvalsWaiting && !talking && !typing
            var showNow = !typing || left >= nowHeight + (RoomyInput + TouchTarget).roundToPx()
            if (showNow && !cardUp) left -= nowHeight
            kept.px =
                when {
                    !approvalsWaiting || talking -> 0

                    // 打着字时卡收成一行,只在输入条压到最矮之后还有空时给它留
                    typing -> (left - TightInput.roundToPx()).coerceIn(0, TouchTarget.roundToPx())

                    // 命令露够一整行又点得到「放行」:起码三行触控区,按钮叠得高的按量到的给
                    else -> maxOf((TouchTarget * ROWS_KEPT).roundToPx(), kept.card)
                }
            val below = (covers + inputs).map { it.measure(loose.copy(maxHeight = left.coerceAtLeast(0))) }
            left -= below.sumOf { it.height }
            if (cardUp) {
                showNow = !kept.squeezed && left >= nowHeight + kept.px
                if (showNow) left -= nowHeight
            }
            val above = rooms.map { it.measure(loose.copy(maxHeight = left.coerceAtLeast(0))) }
            val rows = above + (if (showNow) nowLines else emptyList()) + below
            layout(width, rows.sumOf { it.height }) {
                var y = 0
                rows.forEach {
                    it.place(0, y)
                    y += it.height
                }
            }
        }
    }
}

/** 放行卡整张摆着时给它留几行触控区 */
private const val ROWS_KEPT = 3

/** 带附件、没压过的输入条连外边大约多高:有这么多,「现在」条照常在 */
private val RoomyInput = ComposerExpandedHeight + TileSize + TouchTarget

/** 附件块压成一行之后的输入条连外边多高 */
private val TightInput = ComposerExpandedHeight + ComposerButtonSize + DesignTokens.Spacing.xs.dp + DesignTokens.Spacing.xl.dp
