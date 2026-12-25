package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatial

/**
 * 输入条的位置:平时是 [composer];用户点了「断开」就换成 [DisconnectedBar],连上再换回来。
 * 两样淡入淡出、高度连着变,半路能折返。写到一半的草稿替输入条存着,换回来还在。
 */
@Composable
internal fun ComposerSlot(
    disconnected: Boolean,
    onConnect: () -> Unit,
    composer: @Composable () -> Unit,
) {
    val drafts = rememberSaveableStateHolder()
    AnimatedContent(
        targetState = disconnected,
        contentAlignment = Alignment.BottomCenter,
        transitionSpec = {
            // 不裁:命令弹窗与换挡的小卡摆在输入条外面
            fadeIn(velaEffects()) togetherWith fadeOut(velaEffects()) using SizeTransform(clip = false) { _, _ -> velaSpatial() }
        },
        label = "composerSlot",
    ) { off ->
        if (off) DisconnectedBar(onConnect) else drafts.SaveableStateProvider(COMPOSER_KEY) { composer() }
    }
}

/** 断开着时顶替输入条的那一条:收起的输入条同一粒药丸,左边说「已断开」,右边一粒「连上」 */
@Composable
private fun DisconnectedBar(onConnect: () -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .padding(BottomBarMargins)
            .barSurface(RoundedCornerShape(ComposerCollapsedHeight / 2))
            .testTag("disconnected-bar")
            .heightIn(min = ComposerCollapsedHeight)
            .padding(start = DesignTokens.Spacing.lg.dp, end = DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text = "已断开", style = VelaType.body, color = VelaColors.textSecondary, modifier = Modifier.weight(1f))
        CapsuleButton(text = "连上", onClick = onConnect, background = VelaColors.fillEmphasis)
    }
}

private const val COMPOSER_KEY = "composer"
