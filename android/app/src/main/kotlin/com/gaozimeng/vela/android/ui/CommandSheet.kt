package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandRow
import com.gaozimeng.vela.android.commands.ComposerHints
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.ResumeRow
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.resumeRows
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

/**
 * 命令弹窗(第 7 步):输入条里打「/」或「$」浮在输入卡片正上方的下拉单
 * (docs/design/chat-window.md「命令弹窗」的手机版,底与输入卡片同一张玻璃)。
 * 打「/」列命令组(每行名称加一句说明,思考强度当前那档打勾);选中 /resume 原地换成旧对话列表
 * (先退回命令列表再收起,照 Mac 的两步选);打「$」列 Skills 组:还在读给一句占位,
 * 读完了没有给 Mac 同一句「没有」的提示。超过最大高度在弹窗里滚。
 */
@Composable
fun CommandSheet(
    trigger: ComposerTrigger,
    modifier: Modifier = Modifier,
    /** /resume 选中后弹窗原地换成的旧对话列表;假 = 还在命令列表 */
    showingResumes: Boolean = false,
    commands: List<CommandRow> = emptyList(),
    skills: SkillList = SkillList(loading = true, items = emptyList()),
    resumes: ResumeList = ResumeList(loading = true, items = emptyList()),
    working: Boolean = false,
    onPickCommand: (CommandKind) -> Unit = {},
    onPickSkill: (SkillCandidate) -> Unit = {},
    onPickResume: (ResumeRow) -> Unit = {},
) {
    SheetPanel(modifier.padding(bottom = DesignTokens.Spacing.xs.dp)) {
        Column(
            Modifier
                .fillMaxWidth()
                .heightIn(max = SheetMaxHeight)
                .verticalScroll(rememberScrollState()),
        ) {
            when (trigger) {
                ComposerTrigger.Commands ->
                    if (showingResumes) {
                        ResumeListContent(resumes = resumes, onPick = onPickResume)
                    } else {
                        SheetGroup(title = ComposerHints.GROUP_COMMANDS) {
                            commands.forEach { row ->
                                SheetRow(
                                    title = row.title,
                                    detail = row.detail,
                                    checked = row.current,
                                    enabled = !working,
                                    onClick = { onPickCommand(row.kind) },
                                )
                            }
                        }
                    }

                ComposerTrigger.Skills ->
                    SheetGroup(title = ComposerHints.GROUP_SKILLS) {
                        when {
                            // 上次读到的先给着(照 Mac:重读时不闪占位);占位只在没有东西可给时出
                            skills.items.isNotEmpty() ->
                                skills.items.forEach { skill ->
                                    SheetRow(
                                        title = "$" + skill.name,
                                        detail = skill.description,
                                        checked = false,
                                        enabled = !working,
                                        onClick = { onPickSkill(skill) },
                                    )
                                }

                            skills.loading -> SheetHint(ComposerHints.LOADING_SKILLS)

                            skills.failed -> SheetHint(ComposerHints.FAILED_SKILLS)

                            else -> SheetHint(ComposerHints.NO_SKILLS)
                        }
                    }
            }
        }
    }
}

/** 弹窗里的一组:小标题(命令 / Skills / 旧对话)加这一组的行 */
@Composable
private fun SheetGroup(
    title: String,
    content: @Composable () -> Unit,
) {
    Text(
        text = title,
        style = VelaType.caption,
        color = VelaColors.textTertiary,
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.xs.dp),
    )
    content()
}

/** 弹窗里的一行:名称加一句说明,都截成一行;选中的行右侧打勾 */
@Composable
private fun SheetRow(
    title: String,
    detail: String,
    checked: Boolean,
    enabled: Boolean,
    onClick: () -> Unit,
) {
    PressTarget(onClick = onClick, modifier = Modifier.fillMaxWidth(), enabled = enabled) {
        Row(
            Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f)) {
                Text(
                    text = title,
                    style = VelaType.body,
                    color = VelaColors.primary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (detail.isNotBlank()) {
                    Text(
                        text = detail,
                        style = VelaType.caption,
                        color = VelaColors.textSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            if (checked) {
                Icon(
                    imageVector = MaterialSymbols.Check,
                    contentDescription = "当前",
                    tint = VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
            }
        }
    }
}

/** 占位与提示的一行(还在读、一个都没有、读不出):不响应点 */
@Composable
private fun SheetHint(text: String) {
    Text(
        text = text,
        style = VelaType.caption,
        color = VelaColors.textTertiary,
        modifier = Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
    )
}

/** 旧对话列表(/resume 的两步选):一行是第一句原话加「时刻 · 条数」;占位只在没东西可给时出 */
@Composable
private fun ResumeListContent(
    resumes: ResumeList,
    onPick: (ResumeRow) -> Unit,
) {
    SheetGroup(title = ComposerHints.GROUP_RESUMES) {
        when {
            resumes.items.isNotEmpty() ->
                resumeRows(resumes.items).forEach { row ->
                    SheetRow(
                        title = row.title,
                        detail = row.detail,
                        checked = false,
                        enabled = true,
                        onClick = { onPick(row) },
                    )
                }

            resumes.loading -> SheetHint(ComposerHints.LOADING_RESUMES)

            resumes.failed -> SheetHint(ComposerHints.FAILED_RESUMES)

            else -> SheetHint(ComposerHints.NO_RESUMES)
        }
    }
}

/** 弹窗的最高高度:DESIGN.md 没给手机的这一档,照 Mac「超过最大高度就在弹窗里滚动」取的布局约束,不进令牌 */
private val SheetMaxHeight = 320.dp
