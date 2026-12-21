package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CapsuleFill
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.IconAction
import com.gaozimeng.vela.android.ui.components.StatusDot
import com.gaozimeng.vela.android.ui.components.Tone
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 连接状态页:从对话页顶栏进的次级页(第 4 步起)。机器名、状态点与一句话说明、连到的是哪个地址、
 * Mac 上 Vela 的版本;按状态给「重试」或「重新配对」。解除配对在右上角,先在原处问一句,不用弹窗。
 * [onBack] 给了就在左上角出返回(从对话页进来时),没给是老的主页样子。
 */
@Composable
fun StatusScreen(
    state: LinkState,
    macName: String?,
    onScanAgain: () -> Unit,
    onRetry: () -> Unit,
    onUnpair: () -> Unit,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    onBack: (() -> Unit)? = null,
) {
    // 配对还在、连接却停了:只出现在退到后台的那一瞬,按「连接中」显示
    val label =
        if (state == LinkState.Unpaired) {
            LinkLabel("连接中", "正在连 Mac", Tone.Busy)
        } else {
            linkLabel(state, now)
        }
    var confirmingUnpair by remember { mutableStateOf(false) }

    Column(
        modifier
            .fillMaxSize()
            .statusBarsPadding()
            .padding(DesignTokens.Spacing.xl.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            if (onBack != null) {
                IconAction(
                    icon = MaterialSymbols.ArrowBack,
                    contentDescription = "回到对话",
                    onClick = onBack,
                )
                Spacer(Modifier.width(DesignTokens.Spacing.xs.dp))
            }
            Column(Modifier.weight(1f)) {
                Text(text = "Mac", style = VelaType.caption, color = VelaColors.textTertiary)
                Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                Text(text = macName ?: "Mac", style = VelaType.title, color = VelaColors.primary)
            }
            Spacer(Modifier.width(DesignTokens.Spacing.sm.dp))
            IconAction(
                icon = MaterialSymbols.LinkOff,
                contentDescription = "解除配对",
                onClick = { confirmingUnpair = true },
            )
        }

        if (confirmingUnpair) {
            Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
            Text(
                text = "解除配对后,这台手机要重新扫码才能连上 Mac。",
                style = VelaType.body,
                color = VelaColors.textSecondary,
            )
            Spacer(Modifier.height(DesignTokens.Spacing.md.dp))
            Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                CapsuleButton(text = "取消", onClick = { confirmingUnpair = false })
                CapsuleButton(text = "解除配对", onClick = onUnpair, tint = VelaColors.red)
            }
        }

        Spacer(Modifier.height(DesignTokens.Spacing.xl.dp))
        Row(verticalAlignment = Alignment.CenterVertically) {
            StatusDot(tone = label.tone)
            Spacer(Modifier.width(DesignTokens.Spacing.sm.dp))
            Text(text = label.title, style = VelaType.lead, color = VelaColors.primary)
        }
        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
        Text(text = label.detail, style = VelaType.body, color = VelaColors.textSecondary)

        when (state) {
            is LinkState.TokenRejected -> {
                ActionRow("重新配对", MaterialSymbols.QrCodeScanner, onScanAgain, CapsuleFill.Emphasis)
            }

            is LinkState.Unreachable, is LinkState.Refused -> {
                ActionRow("重试", MaterialSymbols.Refresh, onRetry, CapsuleFill.Quiet)
            }

            else -> Unit
        }

        if (state is LinkState.Connected) {
            Spacer(Modifier.height(DesignTokens.Spacing.xl.dp))
            GlassCard(Modifier.fillMaxWidth()) {
                InfoRow("地址", state.address)
                InfoRow("Vela 版本", "${state.version.appVersion}(构建 ${state.version.build})")
                InfoRow("契约", "${state.version.contract} · 第 ${state.version.contractRevision} 版")
            }
        }
    }
}

@Composable
private fun ActionRow(
    text: String,
    icon: ImageVector,
    onClick: () -> Unit,
    fill: CapsuleFill,
) {
    Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
    CapsuleButton(text = text, onClick = onClick, icon = icon, fill = fill)
}

@Composable
private fun InfoRow(label: String, value: String) {
    Row(Modifier.padding(vertical = DesignTokens.Spacing.sm.dp)) {
        Text(
            text = label,
            style = VelaType.body,
            color = VelaColors.textSecondary,
            modifier = Modifier.weight(1f),
        )
        Text(
            text = value,
            style = VelaType.body,
            color = VelaColors.primary,
            textAlign = TextAlign.End,
            modifier = Modifier.weight(2f),
        )
    }
}
