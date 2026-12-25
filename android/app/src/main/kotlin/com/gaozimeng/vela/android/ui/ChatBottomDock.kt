package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.ScrimBack
import com.gaozimeng.vela.android.ui.theme.ScrimFade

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
 * - **高度不够时**(键盘开着、放行卡又多):输入条先拿够自己的高度,放行卡用剩下的,放不下就在那一叠里滚;
 *   没有卡时放行那一块不占高度。命令弹窗、换挡的小卡不在这一叠里占高度,从输入条往上浮着画(floatAbove)。这靠的是 Compose 的 Column 先量不带 weight 的子项、再量带 weight 的:
 *   输入条不带,所以先拿到完整的约束;放行那一块带 weight。给 [input] 也套 weight 会让这个次序失效。
 * - [reserveTop]:顶上至少留出这么多不占(按住说话时给顶栏与几行对话)。放行那一叠因此放不下时滚到底,按钮留在屏上。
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
    input: @Composable () -> Unit = {},
) {
    val fade = with(LocalDensity.current) { ScrimFade.roundToPx() }
    val approvalsScroll = rememberScrollState()
    LaunchedEffect(reserveTop > 0.dp, approvalsScroll.maxValue) {
        if (reserveTop > 0.dp) approvalsScroll.scrollTo(approvalsScroll.maxValue)
    }
    ScrimBack(layer = layer, blurEnabled = blurEnabled, fromTop = false, modifier = modifier.padding(top = reserveTop)) {
        Column(
            Modifier
                .fillMaxWidth()
                .windowInsetsPadding(bottomInset)
                .onSizeChanged { onHeight(it.height + fade) },
        ) {
            Column(
                Modifier
                    .weight(1f, fill = false)
                    .verticalScroll(approvalsScroll),
                content = approvals,
            )
            now()
            cover()
            input()
        }
    }
}
