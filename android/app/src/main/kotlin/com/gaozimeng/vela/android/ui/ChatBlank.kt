package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.ui.components.EmptyStateCard
import com.gaozimeng.vela.android.ui.components.Skeleton
import com.gaozimeng.vela.android.ui.components.SkeletonBlock
import com.gaozimeng.vela.android.ui.components.SkeletonLines
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 对话列表空着时的那块(顶栏与输入条之间,[modifier] 已经让开它们):确实没有消息是空白页卡片,
 * 还在取是骨架屏,断开、连不上是一句说明(没取到的不能说成空)。
 */
@Composable
internal fun ChatBlank(
    known: Boolean,
    linkState: LinkState,
    health: ConversationStream.Health,
    modifier: Modifier = Modifier,
) {
    val text =
        if (!known && health == ConversationStream.Health.MacTooOld) {
            "Mac 上的 Vela 太旧,升级后才能看对话。"
        } else {
            emptyChatText(known, linkState)
        }
    Box(modifier.padding(horizontal = DesignTokens.Spacing.lg.dp)) {
        when {
            known && text != null -> EmptyStateCard(icon = MaterialSymbols.Forum, text = text)
            text == null -> ChatSkeleton(Modifier.align(Alignment.BottomCenter))
            else ->
                Text(
                    text = text,
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.align(Alignment.Center),
                )
        }
    }
}

/** 两轮的样子:靠右一个气泡,下面几行回复;贴着底,与列表摆消息的次序一样 */
@Composable
private fun ChatSkeleton(modifier: Modifier = Modifier) {
    Skeleton(label = "正在取对话", modifier = modifier.fillMaxWidth(), spacing = DesignTokens.Spacing.xxl.dp) {
        repeat(SKELETON_TURNS) {
            SkeletonBlock(BubbleHeight, DesignTokens.Radius.lg, Modifier.align(Alignment.End).width(BubbleWidth))
            SkeletonLines(listOf(0.dp, DesignTokens.Spacing.xxl.dp, 140.dp))
        }
    }
}

/** 还在取时的样子,给截图回归用 */
@Preview(name = "Chat · Loading", showBackground = true, backgroundColor = 0xFF000000, widthDp = 360, heightDp = 400)
@Composable
internal fun ChatLoadingPreview() {
    VelaTheme {
        ChatBlank(
            known = false,
            linkState = LinkState.Connecting("a:1", 1, 1),
            health = ConversationStream.Health.Live,
            modifier = Modifier.fillMaxSize(),
        )
    }
}

private const val SKELETON_TURNS = 2
private val BubbleWidth = 180.dp
private val BubbleHeight = 40.dp
