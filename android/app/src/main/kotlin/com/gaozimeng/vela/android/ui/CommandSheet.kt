package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithContent
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandRow
import com.gaozimeng.vela.android.commands.ComposerHints
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.ResumeRow
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.filterCommands
import com.gaozimeng.vela.android.commands.filterSkills
import com.gaozimeng.vela.android.commands.resumeRows
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.Skeleton
import com.gaozimeng.vela.android.ui.components.SkeletonLine
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType

/**
 * 命令弹窗(第 7 步):输入条里打「/」或「$」浮在输入卡片正上方的下拉单
 * (docs/design/chat-window.md「命令弹窗」的手机版,底与输入卡片同一张玻璃)。
 * 打「/」或从「+」点「命令」列命令组(人话标题加一句说明,命令词在右侧小字);选中 /resume 原地换成旧对话列表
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
    /** 按什么过滤:打字弹出的是触发符后面的字,从「+」打开的是搜索框里的字 */
    query: String = "",
    /** 非 null = 从「+」打开的:skill 多时弹窗顶上出搜索框(打字弹出的,输入框自己就是搜索框) */
    onQueryChange: ((String) -> Unit)? = null,
) {
    val scroll = rememberScrollState()
    SheetPanel(modifier.padding(bottom = DesignTokens.Spacing.xs.dp)) {
        // 只有 skill 多到一眼看不完才给搜索框;命令就四条,打字过滤照旧
        val searchable = trigger == ComposerTrigger.Skills && skills.items.size > SEARCH_FROM
        if (onQueryChange != null && searchable) SheetSearch(query, onQueryChange)
        Column(
            Modifier
                .fillMaxWidth()
                .heightIn(max = SheetMaxHeight)
                .fadeWhenMoreBelow(scroll)
                .verticalScroll(scroll),
        ) {
            when (trigger) {
                ComposerTrigger.Commands ->
                    if (showingResumes) {
                        ResumeListContent(resumes = resumes, onPick = onPickResume)
                    } else {
                        SheetGroup(title = ComposerHints.GROUP_COMMANDS) {
                            val shown = filterCommands(commands, query)
                            if (shown.isEmpty()) SheetHint(ComposerHints.NO_MATCH)
                            shown.forEach { row ->
                                SheetRow(
                                    title = row.title,
                                    detail = row.detail,
                                    word = row.word,
                                    enabled = !working,
                                    onClick = { onPickCommand(row.kind) },
                                )
                            }
                        }
                    }

                ComposerTrigger.Skills ->
                    SheetGroup(title = ComposerHints.GROUP_SKILLS) {
                        val shown = filterSkills(skills.items, query)
                        when {
                            // 上次读到的先给着(照 Mac:重读时不闪占位);占位只在没有东西可给时出
                            shown.isNotEmpty() ->
                                shown.forEach { skill ->
                                    SheetRow(
                                        title = "$" + skill.name,
                                        detail = skill.description,
                                        enabled = !working,
                                        onClick = { onPickSkill(skill) },
                                    )
                                }

                            skills.items.isNotEmpty() -> SheetHint(ComposerHints.NO_MATCH)

                            skills.loading -> SheetSkeleton(ComposerHints.LOADING_SKILLS)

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

/** 从「+」打开时弹窗顶上的搜索框。点它才弹键盘:先让人看见有哪些 */
@Composable
private fun SheetSearch(
    query: String,
    onChange: (String) -> Unit,
) {
    BasicTextField(
        value = query,
        onValueChange = onChange,
        textStyle = VelaType.body.copy(color = VelaColors.primary),
        cursorBrush = SolidColor(VelaColors.primary),
        singleLine = true,
        decorationBox = { inner ->
            Box(
                // 与下面的行同宽、同高,字对着行里的字
                Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(DesignTokens.Radius.sm.dp))
                    .background(VelaColors.fill)
                    .heightIn(min = TouchTarget)
                    .padding(horizontal = DesignTokens.Spacing.md.dp),
                contentAlignment = Alignment.CenterStart,
            ) {
                if (query.isEmpty()) Text("搜一下", style = VelaType.body, color = VelaColors.textSecondary)
                inner()
            }
        },
        modifier = Modifier.fillMaxWidth().testTag("sheet-search"),
    )
}

/** 下面还有没露出来的行时,底边渐渐没入:看得出能接着滚,露一半的那行也不像坏了 */
private fun Modifier.fadeWhenMoreBelow(scroll: ScrollState): Modifier =
    drawWithContent {
        drawContent()
        if (scroll.canScrollForward) {
            val height = DesignTokens.Spacing.xxl.dp.toPx()
            drawRect(
                brush = Brush.verticalGradient(listOf(Color.Transparent, VelaColors.backdrop), startY = size.height - height, endY = size.height),
                topLeft = Offset(0f, size.height - height),
                size = Size(size.width, height),
            )
        }
    }

/** 弹窗里的一行:名称加一句说明,都截成一行;命令词([word])在右侧用小字 */
@Composable
private fun SheetRow(
    title: String,
    detail: String,
    enabled: Boolean,
    onClick: () -> Unit,
    word: String = "",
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
            if (word.isNotEmpty()) {
                Text(text = word, style = VelaType.monoCaption, color = VelaColors.textSecondary, maxLines = 1)
            }
        }
    }
}

/** 还在读:三行的样子,每行名称一条、说明一条,与 [SheetRow] 同一套内距 */
@Composable
private fun SheetSkeleton(label: String) {
    Skeleton(label = label.removeSuffix("…")) {
        SkeletonNameWidths.forEach { name ->
            Column(
                Modifier.padding(horizontal = DesignTokens.Spacing.md.dp, vertical = DesignTokens.Spacing.sm.dp),
                verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
            ) {
                SkeletonLine(width = name)
                SkeletonLine(width = SkeletonDetailWidth)
            }
        }
    }
}

/** 占位与提示的一行(一个都没有、读不出):不响应点 */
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
                        enabled = true,
                        onClick = { onPick(row) },
                    )
                }

            resumes.loading -> SheetSkeleton(ComposerHints.LOADING_RESUMES)

            resumes.failed -> SheetHint(ComposerHints.FAILED_RESUMES)

            else -> SheetHint(ComposerHints.NO_RESUMES)
        }
    }
}

/** skill 超过这么多个才出搜索框 */
private const val SEARCH_FROM = 8

/** 弹窗的最高高度:DESIGN.md 没给手机的这一档,照 Mac「超过最大高度就在弹窗里滚动」取的布局约束,不进令牌 */
private val SheetMaxHeight = 320.dp

private val SkeletonNameWidths = listOf(96.dp, 72.dp, 112.dp)
private val SkeletonDetailWidth = 160.dp
