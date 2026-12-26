package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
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

/**
 * 胶囊按钮:一粒胶囊里的一个动作(DESIGN.md「胶囊按钮」),全应用的胶囊按钮只用这一种画法——
 * 页面上的「扫码配对」「重试」,放行卡上的「拒绝」「始终允许」「允许」,都是它。
 * 字与底同色:白字配白阶底(默认的 [VelaColors.fillHover]);有色的几粒配与字同色的淡底(放行绿、始终允许琥珀);
 * 只给当前最重要的那一个操作,底提一档([VelaColors.fillEmphasis])。一圈细边;按下整颗变淡;
 * 点不了的字退成说明文字的灰、底退回静止那一层,不响应按下。触控区由 [PressTarget] 保证。
 * 字写它做成的事(「扫码配对」「重试」),不写「好的」「确定」。
 * [wide] 占满给它的宽、也高一点:一张卡上最要紧的那一两粒,拇指不用瞄准。
 */
@Composable
fun CapsuleButton(
    text: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    background: Color = VelaColors.fillHover,
    tint: Color = VelaColors.primary,
    enabled: Boolean = true,
    icon: ImageVector? = null,
    wide: Boolean = false,
) {
    PressTarget(onClick = onClick, modifier = modifier, enabled = enabled) {
        val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
        val foreground = if (enabled) tint else VelaColors.textSecondary
        Row(
            modifier =
            Modifier
                .then(if (wide) Modifier.fillMaxWidth() else Modifier)
                .clip(shape)
                .background(if (enabled) background else VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(
                    horizontal = DesignTokens.Spacing.lg.dp,
                    vertical = if (wide) DesignTokens.Spacing.md.dp else DesignTokens.Spacing.sm.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp, Alignment.CenterHorizontally),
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
    enabled: Boolean = true,
) {
    PressTarget(onClick = onClick, modifier = modifier, enabled = enabled) {
        Icon(
            imageVector = icon,
            contentDescription = contentDescription,
            tint = if (enabled) tint else VelaColors.textTertiary,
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
