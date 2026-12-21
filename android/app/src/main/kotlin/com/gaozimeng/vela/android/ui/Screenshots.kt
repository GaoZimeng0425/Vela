package com.gaozimeng.vela.android.ui

import androidx.compose.runtime.Composable
import androidx.compose.ui.tooling.preview.Preview
import com.gaozimeng.vela.android.ScanNotice
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.VersionInfo
import com.gaozimeng.vela.android.ui.theme.VelaTheme

/**
 * 各个页面的几种状态,给截图回归用:Roborazzi 的预览扫描把它们变成测试,基线在 src/test/resources/roborazzi。
 * 时间之类会变的东西都在这里定死。界面有意改了才重录(做法见 android/README.md)。
 * 尺寸取一台常见的手机:360 × 760dp
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

private val version = VersionInfo("0.9.0", "42", "vela.remote.v1", 1)
private const val SINCE = 1_734_400_000_000L

@Preview(name = "Start", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StartPreview() {
    VelaTheme { StartScreen(onScan = {}) }
}

@Preview(name = "Status · Connecting", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusConnectingPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connecting("192.168.1.5:7791", 2, 3),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE,
        )
    }
}

@Preview(name = "Status · Connected", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusConnectedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Connected("100.119.43.15:7791", version, SINCE, SINCE),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
            now = SINCE + 125_000L,
        )
    }
}

@Preview(name = "Status · Unreachable", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusUnreachablePreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Unreachable(tried = 2),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
        )
    }
}

@Preview(name = "Status · Token rejected", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusTokenRejectedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.TokenRejected("100.119.43.15:7791"),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
        )
    }
}

@Preview(name = "Status · Refused", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun StatusRefusedPreview() {
    VelaTheme {
        StatusScreen(
            state = LinkState.Refused("192.168.1.5:7791", "只接受来自 Tailscale 网络的连接"),
            macName = "测试的 Mac",
            onScanAgain = {},
            onRetry = {},
            onUnpair = {},
        )
    }
}

@Preview(name = "Scan · No camera permission", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanNoCameraPreview() {
    VelaTheme {
        ScanPairLayout(camera = false, notice = null, onBack = {}, onPairCode = {}, onRetry = {}, onOpenSettings = {})
    }
}

@Preview(name = "Scan · Camera off, settings only", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanSettingsOnlyPreview() {
    VelaTheme {
        ScanPairLayout(camera = false, notice = null, onBack = {}, onPairCode = {}, onRetry = null, onOpenSettings = {})
    }
}

@Preview(name = "Scan · Not a pair code", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ScanNotPairCodePreview() {
    VelaTheme {
        ScanPairLayout(
            camera = false,
            notice = ScanNotice.NotPairCode,
            onBack = {},
            onPairCode = {},
            onRetry = null,
            onOpenSettings = null,
        )
    }
}
