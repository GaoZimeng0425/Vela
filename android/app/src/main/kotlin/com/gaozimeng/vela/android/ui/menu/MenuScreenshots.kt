package com.gaozimeng.vela.android.ui.menu

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme
import com.gaozimeng.vela.android.ui.theme.VelaType
import java.time.ZoneId

/** 右上角的菜单与「会话」页,给截图回归用;时刻与时区都定死 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

/** 2024-12-17 09:46:40(上海) */
private const val NOW = 1_734_400_000_000L
private const val HOUR = 3_600_000L
private val zone = ZoneId.of("Asia/Shanghai")

private fun talk(
    id: String,
    said: String,
    hoursAgo: Int,
    count: Int,
): ResumableConversation =
    ResumableConversation
        .newBuilder()
        .setId(id)
        .setLastAtMs(NOW - hoursAgo * HOUR)
        .setFirstSaid(said)
        .setMessageCount(count)
        .build()

/** 菜单拉下来的样子;底下垫几行字,看得出它是不透的 */
@Preview(name = "Menu · Open", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ChatMenuPreview() {
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop).padding(DesignTokens.Spacing.lg.dp)) {
            Text(
                text = "底下正滚着的回复,一行接一行。".repeat(24),
                style = VelaType.body,
                color = VelaColors.primary,
            )
            ChatMenuPanel(
                deviceDetail = "测试的 Mac · 连不上 · 3 分钟前还在线",
                onOpenBoard = {},
                onOpenConversations = {},
                onOpenDevices = {},
                onStartOver = {},
                modifier = Modifier.align(Alignment.TopEnd),
            )
        }
    }
}

@Preview(name = "Conversations · By day", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ConversationsPreview() {
    VelaTheme {
        ConversationsScreen(
            resumes =
            ResumeList(
                loading = false,
                items =
                listOf(
                    talk("c-1", "把周报写了吧\n数据用这周的看板", 1, 12),
                    talk("c-2", "看看今天的安排", 3, 5),
                    talk("c-3", "下载目录里那几个安装包都是什么时候下的?一个月以前的列出来给我看看,先别删,我挑一挑再说", 20, 31),
                    talk("c-4", "帮我订周五去上海的票", 80, 8),
                ),
            ),
            macName = "测试的 Mac",
            onBack = {},
            onPick = {},
            now = NOW,
            zone = zone,
        )
    }
}

@Preview(name = "Conversations · Empty", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ConversationsEmptyPreview() {
    VelaTheme {
        ConversationsScreen(
            resumes = ResumeList(loading = false, items = emptyList()),
            macName = "测试的 Mac",
            onBack = {},
            onPick = {},
            now = NOW,
            zone = zone,
        )
    }
}
