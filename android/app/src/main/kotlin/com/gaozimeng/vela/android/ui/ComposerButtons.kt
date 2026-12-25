package com.gaozimeng.vela.android.ui

import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.PRESSED_ALPHA
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.ui.theme.velaSpatial

/** 输入条([ComposerBar])下面那一行里的几粒:圆按钮、权限档胶囊(麦克风在 MicButton.kt) */

/** 一粒圆按钮:36dp 的圆里一枚图标。[filled] = 实心(底是 primary,图标用页面底色),给当前最主要的那个动作 */
@Composable
internal fun ComposerCircleButton(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    filled: Boolean = false,
    /** 假 = 此刻点不了:整粒变淡 */
    enabled: Boolean = true,
) {
    PressTarget(onClick = onClick, modifier = modifier.alpha(if (enabled) 1f else PRESSED_ALPHA / 2), enabled = enabled) {
        ComposerCircle(filled = filled) {
            Icon(
                imageVector = icon,
                contentDescription = contentDescription,
                tint = if (filled) VelaColors.backdrop else VelaColors.primary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
            )
        }
    }
}

/** 圆按钮的底:[filled] 实心;[listening] 换成录音色、拉成长条 */
@Composable
internal fun ComposerCircle(
    filled: Boolean,
    listening: Boolean = false,
    content: @Composable BoxScope.() -> Unit,
) {
    val width by animateDpAsState(if (listening) ComposerListeningWidth else ComposerButtonSize, velaSpatial(), label = "width")
    Box(
        Modifier
            .padding(horizontal = (TouchTarget - ComposerButtonSize) / 2)
            .testTag(COMPOSER_FACE)
            .size(width = width, height = ComposerButtonSize)
            .clip(CircleShape)
            .background(
                when {
                    listening -> VelaColors.recording
                    filled -> VelaColors.primary
                    else -> VelaColors.fillHover
                },
            )
            .then(if (filled) Modifier else Modifier.border(Hairline, VelaColors.glassEdge, CircleShape)),
        contentAlignment = Alignment.Center,
        content = content,
    )
}

/** 权限档胶囊:收起、展开都在输入条最左边,一直写着现在哪一档(离开了标准档就用颜色提醒);点它开合换挡的小卡 */
@Composable
internal fun ComposerChip(
    text: String,
    tint: Color,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
    PressTarget(onClick = onClick, modifier = modifier.semantics { contentDescription = "权限与强度,现在是$text" }) {
        Box(
            Modifier
                .testTag(COMPOSER_FACE)
                .height(ComposerButtonSize)
                .clip(shape)
                .background(VelaColors.fillHover)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(horizontal = DesignTokens.Spacing.md.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text = text, style = VelaType.label, color = tint, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** 看得见的那一圈(圆、胶囊)的测试标记:边距量的是它,不是外面那圈透明的触控区 */
internal const val COMPOSER_FACE = "composer-face"

/** 输入条里一粒圆按钮画出来多大:触控区让一圈 md(48 − 12 = 36)。参照上量到的就是 36 */
internal val ComposerButtonSize: Dp = TouchTarget - DesignTokens.Spacing.md.dp

/** 在听时麦克风那一粒从圆拉成长条(DESIGN.md「语音按钮」),宽两粒圆:十二根声纹条摊得开,不被圆边切掉 */
internal val ComposerListeningWidth: Dp = ComposerButtonSize * 2
