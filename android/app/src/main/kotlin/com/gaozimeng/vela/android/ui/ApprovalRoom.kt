package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 对话页上放行那一叠占的地方(docs/design/chat-window.md「手机上的对话页」的「浮层的身后」)。
 * 规矩是整条命令没摆在眼前就点不到「放行」:
 * - 平时放不下就在里面滚,从头看起:看得见按钮时,它上面的命令已经过了眼。叠里的卡一变(走了一张、来了一张)
 *   回到顶,不停在上一张留下的位置上、只剩下一张的下半截。
 * - 按住说话时([talking])放不下就收成一行,不带按钮;说完原样展开,按钮重新停稳才算数([AnswerGate])。
 *
 * [ids] 是在等的那几张的请求编号。
 */
@Composable
internal fun ApprovalRoom(
    ids: List<String>,
    talking: Boolean,
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.() -> Unit,
) {
    val scroll = rememberScrollState()
    LaunchedEffect(ids) { scroll.scrollTo(0) }
    val folded by rememberFolded(scroll, talking && ids.isNotEmpty())
    Column(modifier) {
        if (folded) FoldedApprovals(ids.size)
        Column(
            Modifier
                // 收起时卡照样在(展开后接着是原来那几张),只是挪到屏外:点不着,读屏也看不见;
                // 挪回来等于按钮换了位置,冷却从头走
                .then(if (folded) Modifier.parkedAside().clearAndSetSemantics {} else Modifier)
                .verticalScroll(scroll),
            content = content,
        )
    }
}

/** 说着话、卡又放不下(滚得动就是放不下) */
@Composable
private fun rememberFolded(
    scroll: ScrollState,
    mayFold: Boolean,
) = remember(scroll, mayFold) {
    // 还没量过时 maxValue 是 Int.MAX_VALUE,不算
    derivedStateOf { mayFold && scroll.maxValue > 0 && scroll.maxValue != Int.MAX_VALUE }
}

@Composable
private fun FoldedApprovals(count: Int) {
    Text(
        text = "有 $count 件等你放行,说完再看",
        style = VelaType.body,
        color = VelaColors.amber,
        modifier =
        Modifier
            .fillMaxWidth()
            .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp)
            .testTag("approval-folded"),
    )
}

/** 照常量,摆到自己右边两个身位外,不占高度 */
private fun Modifier.parkedAside(): Modifier =
    layout { measurable, constraints ->
        val placeable = measurable.measure(constraints)
        layout(constraints.maxWidth, 0) { placeable.place(constraints.maxWidth * 2, 0) }
    }
