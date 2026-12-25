package com.gaozimeng.vela.android.ui.components

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 次级页的页头(连接设备、任务看板、卡详情、会话、扫码):左边返回,中间是标题与一行说明,右边可以放一个动作。
 * 全应用的次级页只用这一副:标题 20 号,说明用标记那档的字、说明文字的灰;左右留白与页里的内容对齐
 * (都是 [DesignTokens.Spacing.lg]),所以页头下面的字、卡的左边与标题在同一条线上。
 *
 * 对话页是主页,它的顶栏另有一副样子(帆形标记、Mac 的名字、连接状态,见 docs/design/chat-window.md),不在这里。
 * [onBack] 没给就不出返回(只有一种情况:老的、把「连接设备」当主页的样子,截图预览在用)。
 */
@Composable
fun PageHeader(
    title: String,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    onBack: (() -> Unit)? = null,
    action: (@Composable () -> Unit)? = null,
) {
    Row(
        modifier
            .fillMaxWidth()
            .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (onBack != null) {
            IconAction(icon = MaterialSymbols.ArrowBack, contentDescription = "返回", onClick = onBack)
            Spacer(Modifier.width(DesignTokens.Spacing.sm.dp))
        }
        Column(Modifier.weight(1f)) {
            Text(
                text = title,
                style = VelaType.title,
                color = VelaColors.primary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (subtitle != null) {
                Text(
                    text = subtitle,
                    style = VelaType.caption,
                    color = VelaColors.textSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (action != null) {
            Spacer(Modifier.width(DesignTokens.Spacing.sm.dp))
            action()
        }
    }
}
