package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.wrapContentHeight
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 对话页上放行那一叠占的地方(docs/design/chat-window.md「手机上的对话页」的「浮层的身后」)。
 * 规矩是整条命令没摆在眼前就点不到「允许」:
 * - 平时放不下就在里面滚,从头看起:看得见按钮时,它上面的命令已经过了眼。叠里的卡一变(走了一张、来了一张)
 *   回到顶,不停在上一张留下的位置上、只剩下一张的下半截。
 * - 按住说话时([talking])、键盘升着时放不下就收成一行,不带按钮;说完、收了键盘原样展开,按钮重新停稳才算数
 *   ([AnswerGate])。键盘的那一行点一下就收键盘;说话时的那一行不接点击。
 * - 底部升起的那一叠([foldWhileTyping])键盘升着时一律收成一行:它正好压在别的页的「发出」上。
 *
 * [ids] 是在等的那几张的请求编号。
 */
@Composable
internal fun ApprovalRoom(
    ids: List<String>,
    talking: Boolean,
    modifier: Modifier = Modifier,
    /** 键盘升着就收,不看放不放得下:底部升起的那一叠压在别的页的按钮上(ui/nav/ApprovalDock.kt) */
    foldWhileTyping: Boolean = false,
    content: @Composable ColumnScope.() -> Unit,
) {
    val scroll = rememberScrollState()
    LaunchedEffect(ids) { scroll.scrollTo(0) }
    val typing by rememberKeyboardUp()
    val crowded by rememberFolded(scroll, (talking || typing) && ids.isNotEmpty())
    val folded = crowded || (foldWhileTyping && typing && ids.isNotEmpty())
    val focus = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    Column(modifier) {
        if (folded) {
            val putKeyboardAway = {
                focus.clearFocus()
                keyboard?.hide()
                Unit
            }
            FoldedApprovals(ids.size, onOpen = putKeyboardAway.takeUnless { talking })
        }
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

@Composable
private fun rememberKeyboardUp(): State<Boolean> {
    val ime = WindowInsets.ime
    val density = LocalDensity.current
    // 升降时每帧都在变,只在「有没有」翻面时重组
    return remember(ime, density) { derivedStateOf { ime.getBottom(density) > 0 } }
}

/** 说着话或打着字、卡又放不下(滚得动就是放不下) */
@Composable
private fun rememberFolded(
    scroll: ScrollState,
    mayFold: Boolean,
) = remember(scroll, mayFold) {
    // 还没量过时 maxValue 是 Int.MAX_VALUE,不算
    derivedStateOf { mayFold && scroll.maxValue > 0 && scroll.maxValue != Int.MAX_VALUE }
}

@Composable
private fun FoldedApprovals(
    count: Int,
    /** 点这一行收键盘;说话时为 null */
    onOpen: (() -> Unit)?,
) {
    FoldedLine("有 $count 件等你放行," + if (onOpen == null) "说完再看" else "收起键盘再看", onOpen, "approval-folded")
}

/** 收成的那一行:放行卡与问卡共用 */
@Composable
internal fun FoldedLine(
    text: String,
    onOpen: (() -> Unit)?,
    tag: String,
) {
    Text(
        text = text,
        style = VelaType.body,
        color = VelaColors.amber,
        modifier =
        Modifier
            .fillMaxWidth()
            .then(if (onOpen == null) Modifier else Modifier.clickable(onClick = onOpen).heightIn(min = TouchTarget))
            .wrapContentHeight()
            // 能点的那一行本来就有一个触控区高、字居中:不再加上下内边距,横屏只挤得出三十来 dp 时字不被裁
            .padding(
                horizontal = DesignTokens.Spacing.lg.dp,
                vertical = if (onOpen == null) DesignTokens.Spacing.sm.dp else 0.dp,
            )
            .testTag(tag),
    )
}

/** 照常量,摆到自己右边两个身位外,不占高度 */
private fun Modifier.parkedAside(): Modifier =
    layout { measurable, constraints ->
        val placeable = measurable.measure(constraints)
        layout(constraints.maxWidth, 0) { placeable.place(constraints.maxWidth * 2, 0) }
    }
