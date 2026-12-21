package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.StatusDotSize
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/** 胶囊按钮的两种底 */
enum class CapsuleFill {
    /** 可点或次一级的一层 */
    Quiet,

    /** 只给当前最重要的那一个操作 */
    Emphasis,
}

/**
 * 胶囊按钮:一粒胶囊里的一个动作(DESIGN.md「胶囊按钮」)。白字、白阶底、一圈细边;
 * 按下整颗变淡;点不了的字变灰、不响应按下。触控区由 [PressTarget] 保证。
 * 字写它做成的事(「扫码配对」「重试」),不写「好的」「确定」。
 */
@Composable
fun CapsuleButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    fill: CapsuleFill = CapsuleFill.Quiet,
    enabled: Boolean = true,
    icon: ImageVector? = null,
    tint: Color = VelaColors.primary,
) {
    PressTarget(onClick = onClick, modifier = modifier, enabled = enabled) {
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        val background =
            when {
                !enabled -> VelaColors.fill
                fill == CapsuleFill.Emphasis -> VelaColors.fillEmphasis
                else -> VelaColors.fillHover
            }
        val foreground = if (enabled) tint else VelaColors.textSecondary
        Row(
            modifier =
            Modifier
                .clip(shape)
                .background(background)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(
                    horizontal = DesignTokens.Spacing.lg.dp,
                    vertical = DesignTokens.Spacing.sm.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
        ) {
            if (icon != null) {
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = foreground,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                )
            }
            Text(text = text, style = VelaType.label, color = foreground)
        }
    }
}

/** 图标按钮:只有一枚图标(返回、设置)。按了会怎样写进 [contentDescription],读屏念得出来(手机上没有悬停提示) */
@Composable
fun IconAction(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    tint: Color = VelaColors.textSecondary,
) {
    PressTarget(onClick = onClick, modifier = modifier) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = tint,
            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
        )
    }
}

/** 状态点 的色调:做成了 / 正在进行 / 出错 / 空闲 */
enum class Tone {
    Ok,
    Busy,
    Failed,
    Idle,
}

/** 状态点:一粒 7dp 的圆(DESIGN.md「状态点」)。绿是做成了、橙是正在进行、红是出错、灰是空闲 */
@Composable
fun StatusDot(tone: Tone, modifier: Modifier = Modifier) {
    val color =
        when (tone) {
            Tone.Ok -> VelaColors.green
            Tone.Busy -> VelaColors.orange
            Tone.Failed -> VelaColors.red
            Tone.Idle -> VelaColors.textTertiary
        }
    Box(
        modifier
            .size(StatusDotSize)
            .background(color, CircleShape),
    )
}
