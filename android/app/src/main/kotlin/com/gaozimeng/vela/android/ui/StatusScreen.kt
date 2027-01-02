package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.GlassCard
import com.gaozimeng.vela.android.ui.components.PageHeader
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.StatusDot
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import kotlinx.coroutines.delay

/**
 * 「连接设备」页:从对话页顶栏进的次级页。连着哪台 Mac、现在怎么样、断开或连上;扫码换一台;解除配对。
 * 断开与解除配对是两回事:断开留着配对,随时连回来;解除配对连手机上存的对话一起删,在原处点两下才算。
 * 地址、版本、契约这些查问题才看的,收在底下默认收起的「诊断」里。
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
    onDisconnect: () -> Unit = {},
    onConnect: () -> Unit = {},
    /** 配对里存着的地址,没连上时「诊断」里列它们 */
    hosts: List<String> = emptyList(),
    diagnosticsOpen: Boolean = false,
) {
    Column(
        modifier
            .fillMaxSize()
            .statusBarsPadding(),
    ) {
        PageHeader(title = "连接设备", onBack = onBack)
        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f)
                .verticalScroll(rememberScrollState())
                .navigationBarsPadding()
                .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
            verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp),
        ) {
            GlassCard(Modifier.fillMaxWidth()) {
                DeviceStatus(macName, linkLabel(state, now))
                Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                    DeviceActions(state, onConnect, onDisconnect, onRetry, onScanAgain)
                }
            }
            ActionCard("换一台 Mac", "扫另一台 Mac「手机」页的二维码。手机上存着的对话、没发出去的话会删除") {
                CapsuleButton(text = "扫码换一台…", onClick = onScanAgain, icon = MaterialSymbols.QrCodeScanner)
            }
            ActionCard(
                "解除配对",
                "删除手机上的配对、存着的对话和没发出去的话。" +
                    "要让 Mac 也不认这台手机,在 Mac 的「手机」页换令牌",
            ) {
                UnpairButton(onUnpair)
            }
            Diagnostics(state, hosts, diagnosticsOpen)
        }
    }
}

/** 哪台 Mac、状态点与一句标题、一句说明 */
@Composable
private fun DeviceStatus(
    macName: String?,
    label: LinkLabel,
) {
    Text(text = macName ?: "Mac", style = VelaType.lead, color = VelaColors.primary)
    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
    Row(
        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        StatusDot(tone = label.tone)
        Text(text = label.title, style = VelaType.bodyStrong, color = VelaColors.primary)
    }
    Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
    Text(text = label.detail, style = VelaType.body, color = VelaColors.textSecondary)
    Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
}

/** 这个状态下能做的事,最要紧的那个底提一档 */
@Composable
private fun DeviceActions(
    state: LinkState,
    onConnect: () -> Unit,
    onDisconnect: () -> Unit,
    onRetry: () -> Unit,
    onScanAgain: () -> Unit,
) {
    when (state) {
        LinkState.Disconnected -> CapsuleButton(text = "连上", onClick = onConnect, background = VelaColors.fillEmphasis)

        is LinkState.TokenRejected ->
            CapsuleButton(
                text = "重新扫码…",
                onClick = onScanAgain,
                icon = MaterialSymbols.QrCodeScanner,
                background = VelaColors.fillEmphasis,
            )

        is LinkState.Unreachable, is LinkState.Refused -> {
            CapsuleButton(text = "重试", onClick = onRetry, icon = MaterialSymbols.Refresh)
            CapsuleButton(text = "断开", onClick = onDisconnect)
        }

        LinkState.Unpaired, is LinkState.Connecting, is LinkState.Connected -> CapsuleButton(text = "断开", onClick = onDisconnect)
    }
}

/** 一件事一张卡:叫什么、会怎样、一粒按钮 */
@Composable
private fun ActionCard(
    title: String,
    explanation: String,
    action: @Composable () -> Unit,
) {
    GlassCard(Modifier.fillMaxWidth()) {
        Text(text = title, style = VelaType.bodyStrong, color = VelaColors.primary)
        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
        Text(text = explanation, style = VelaType.body, color = VelaColors.textSecondary)
        Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
        action()
    }
}

/** 点一下变成「真的解除」,再点才算;一会儿没点就变回来 */
@Composable
private fun UnpairButton(onUnpair: () -> Unit) {
    var armed by remember { mutableStateOf(false) }
    LaunchedEffect(armed) {
        if (armed) {
            delay(UNPAIR_ARMED_MS)
            armed = false
        }
    }
    CapsuleButton(
        text = if (armed) "真的解除" else "解除配对…",
        onClick = { if (armed) onUnpair() else armed = true },
        icon = MaterialSymbols.LinkOff,
        tint = VelaColors.red,
    )
}

/** 查问题才看的几样,默认收起 */
@Composable
private fun Diagnostics(
    state: LinkState,
    hosts: List<String>,
    initiallyOpen: Boolean,
) {
    var open by remember { mutableStateOf(initiallyOpen) }
    PressTarget(onClick = { open = !open }, modifier = Modifier.fillMaxWidth()) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(text = "诊断", style = VelaType.body, color = VelaColors.textSecondary, modifier = Modifier.weight(1f))
            Icon(
                imageVector = if (open) MaterialSymbols.ExpandMore else MaterialSymbols.ChevronRight,
                contentDescription = if (open) "收起诊断" else "展开诊断",
                tint = VelaColors.textTertiary,
                modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
            )
        }
    }
    if (!open) return
    GlassCard(Modifier.fillMaxWidth()) {
        if (state is LinkState.Connected) {
            InfoRow("连着的地址", state.address)
            InfoRow("Vela 版本", "${state.version.appVersion}(构建 ${state.version.build})")
            InfoRow("契约", "${state.version.contract} · 第 ${state.version.contractRevision} 版")
        } else {
            InfoRow("会试的地址", hosts.joinToString("\n").ifEmpty { "没有" })
        }
    }
}

@Composable
private fun InfoRow(
    label: String,
    value: String,
) {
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

/** 「真的解除」等多久没人点就变回去 */
private const val UNPAIR_ARMED_MS = 3_000L
