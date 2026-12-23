package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.commandRows
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme

/**
 * 第 7 步的几块浮层与控件(命令弹窗、权限档下拉单、语音按钮),给截图回归用:
 * Roborazzi 的预览扫描把它们变成测试,基线在 src/test/resources/roborazzi。
 * 会变的都在这里定死。命令弹窗浮在输入卡片正上方,预览里垫在与对话页输入条同样的水平留白上。
 */

private const val PHONE_WIDTH_DP = 360
private const val PHONE_HEIGHT_DP = 760

private val efforts =
    listOf(
        EffortOption.newBuilder().setEffort(Effort.EFFORT_LOW).setLabel("低").build(),
        EffortOption.newBuilder().setEffort(Effort.EFFORT_HIGH).setLabel("高").build(),
        EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大").build(),
    )

private fun skill(
    name: String,
    description: String,
): SkillCandidate = SkillCandidate.newBuilder().setName(name).setDescription(description).build()

private fun resumable(
    id: String,
    firstSaid: String,
    timeLabel: String,
    count: Int,
): ResumableConversation =
    ResumableConversation
        .newBuilder()
        .setId(id)
        .setTimeLabel(timeLabel)
        .setFirstSaid(firstSaid)
        .setMessageCount(count)
        .build()

/** 命令弹窗浮在页面底(与对话页输入条同样的水平留白) */
@Composable
private fun SheetAtBottom(content: @Composable () -> Unit) {
    VelaTheme {
        Box(Modifier.fillMaxSize().background(VelaColors.backdrop), contentAlignment = Alignment.BottomCenter) {
            Column(Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp)) {
                content()
            }
        }
    }
}

@Preview(name = "Composer · Command sheet", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun CommandSheetPreview() {
    SheetAtBottom {
        CommandSheet(
            trigger = ComposerTrigger.Commands,
            commands = commandRows(Effort.EFFORT_HIGH, efforts),
        )
    }
}

/** /resume 选中后原地换成的旧对话列表 */
@Preview(name = "Composer · Resume list", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun ResumeListPreview() {
    SheetAtBottom {
        CommandSheet(
            trigger = ComposerTrigger.Commands,
            showingResumes = true,
            resumes =
            ResumeList(
                loading = false,
                items =
                listOf(
                    resumable("c-1", "把周报写了吧\n数据用这周的看板", "12月19日 14:03", 12),
                    resumable("c-2", "看看今天的安排", "12月18日 09:41", 5),
                ),
            ),
        )
    }
}

/** $ 的 skill 候选 */
@Preview(name = "Composer · Skills", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun SkillsPreview() {
    SheetAtBottom {
        CommandSheet(
            trigger = ComposerTrigger.Skills,
            skills =
            SkillList(
                loading = false,
                items =
                listOf(
                    skill("weekly", "把周报写好,带上看板这周的数"),
                    skill("tidy", "清一圈缓存,把角落的临时文件也扫掉"),
                    skill("standup", "汇总昨天的进展,给一句站的短报"),
                ),
            ),
        )
    }
}

/** Mac 第一次还没读完:占位 */
@Preview(name = "Composer · Skills loading", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun SkillsLoadingPreview() {
    SheetAtBottom {
        CommandSheet(trigger = ComposerTrigger.Skills, skills = SkillList(loading = true, items = emptyList()))
    }
}

/** 读完了,一个都没有 */
@Preview(name = "Composer · Skills empty", showBackground = true, backgroundColor = 0xFF000000, widthDp = PHONE_WIDTH_DP, heightDp = PHONE_HEIGHT_DP)
@Composable
internal fun SkillsEmptyPreview() {
    SheetAtBottom {
        CommandSheet(trigger = ComposerTrigger.Skills, skills = SkillList(loading = false, items = emptyList()))
    }
}
