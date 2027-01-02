package com.gaozimeng.vela.android.ui.now

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.tasks.NowLine
import com.gaozimeng.vela.android.tasks.NowTone
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme

/** 「现在」条的几种样子,给截图回归用 */
@Preview(name = "Now · Bar states", showBackground = true, backgroundColor = 0xFF000000, widthDp = 360, heightDp = 760)
@Composable
internal fun NowBarStatesPreview() {
    VelaTheme {
        Column(Modifier.fillMaxSize().background(VelaColors.backdrop), verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp)) {
            listOf(
                NowLine("a", "把周报写了吧", "终端 从看板导出这周完成的事项", NowTone.Working, "2 件"),
                NowLine("b", "清一圈缓存", "要删掉 3 个旧目录,可以吗?", NowTone.Waiting, "等你 1"),
                NowLine("a", "把周报写了吧", "停在 14:05 · 终端 导出事项", NowTone.Stalled, "2 件"),
                NowLine("c", "订周四的会议室", "订到了 14:00,3 楼小间", NowTone.Done, ""),
                NowLine("d", "整理这三张表", "步数用尽:表格对不齐", NowTone.Failed, ""),
            ).forEach { NowBar(line = it, onOpen = {}) }
        }
    }
}

@Preview(name = "Now · Empty", showBackground = true, backgroundColor = 0xFF000000, widthDp = 360, heightDp = 400)
@Composable
internal fun NowEmptyPreview() {
    NowBlankSample(TaskState(known = true))
}

@Preview(name = "Now · Loading", showBackground = true, backgroundColor = 0xFF000000, widthDp = 360, heightDp = 400)
@Composable
internal fun NowLoadingPreview() {
    NowBlankSample(TaskState())
}

@Composable
private fun NowBlankSample(state: TaskState) {
    VelaTheme {
        NowList(
            state = state,
            now = 0L,
            onOpenTask = {},
            onStopTask = {},
            onLoadOlder = {},
            modifier = Modifier.background(VelaColors.backdrop).padding(horizontal = DesignTokens.Spacing.lg.dp),
        )
    }
}
