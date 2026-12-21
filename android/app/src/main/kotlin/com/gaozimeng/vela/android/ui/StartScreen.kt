package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.CapsuleFill
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.icons.SailMark
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/** 开始页上帆形标记的高:间距刻度最大一档的四倍 */
private val MarkHeight = DesignTokens.Spacing.xxl.dp * 4

/** 帆的长宽比(画布 470 × 530) */
private const val MARK_ASPECT_RATIO = 47f / 53f

/** 开始页:还没配对。帆形标记、一句说明、一个「扫码配对」 */
@Composable
fun StartScreen(
    onScan: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier
            .fillMaxSize()
            .padding(DesignTokens.Spacing.xl.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(
            imageVector = SailMark,
            contentDescription = null,
            tint = VelaColors.primary,
            modifier =
            Modifier
                .height(MarkHeight)
                .aspectRatio(MARK_ASPECT_RATIO),
        )
        Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
        Text(text = "Vela", style = VelaType.title, color = VelaColors.primary)
        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
        Text(text = "用手机遥控 Mac 上的 Vela", style = VelaType.bodyStrong, color = VelaColors.primary)
        Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
        Text(
            text = "在 Mac 上打开 Vela 设置的「手机」页,扫那里的二维码。配对一次就行,换网络不用重新配对。",
            style = VelaType.body,
            color = VelaColors.textSecondary,
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.height(DesignTokens.Spacing.xl.dp))
        CapsuleButton(
            text = "扫码配对",
            onClick = onScan,
            fill = CapsuleFill.Emphasis,
            icon = MaterialSymbols.QrCodeScanner,
        )
    }
}
