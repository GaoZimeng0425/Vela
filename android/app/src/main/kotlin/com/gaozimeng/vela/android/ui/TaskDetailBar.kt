package com.gaozimeng.vela.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.instantText
import com.gaozimeng.vela.android.tasks.taskExcerpt
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import kotlinx.coroutines.delay

/**
 * 捎给主 Agent 的一句:一条普通消息,写明是哪件任务,由它转给干活的那个
 * (现在的契约不能直接对任务说话,docs/research/mobile-prd.md 5.3)。
 */
internal fun noteMessage(
    card: TaskCard,
    note: String,
): String {
    // 只带名字的话,开头相同的几件会捎错:带长一段说明,再加派出的时刻
    val sent = if (card.dispatchedAtMs > 0) "(${instantText(card.dispatchedAtMs)} 派出)" else ""
    // 自己的话放最前:气泡里先看到说了什么,是哪件任务放后面一行
    return "捎句话:${note.trim()}\n给任务「${taskExcerpt(card)}」$sent"
}

/**
 * 详情页底下:「停止…」(点两下)与「捎句话…」。点「捎句话…」就地换成一行输入框,发出走对话页那条发话与排队
 * ([onNote]),发完说一声。[online] 与 [disconnected](用户点了「断开」)只决定那一声怎么说。[onTop] 为假时返回键不归它。
 */
@Composable
internal fun TaskDetailBar(
    card: TaskCard,
    onStop: (() -> Unit)?,
    stopping: Boolean,
    online: Boolean,
    onNote: ((String) -> Unit)?,
    onTop: Boolean,
    disconnected: Boolean,
    modifier: Modifier = Modifier,
) {
    val stop = onStop?.takeIf { isUnfinished(card.column) }
    if (stop == null && onNote == null) return
    var writing by rememberSaveable { mutableStateOf(false) }
    var draft by rememberSaveable { mutableStateOf("") }
    var said by remember { mutableStateOf<String?>(null) }
    LaunchedEffect(said) {
        if (said == null) return@LaunchedEffect
        delay(SAID_MS)
        said = null
    }
    BackHandler(enabled = writing && onTop) { writing = false }

    Column(
        modifier
            .fillMaxWidth()
            .windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.ime))
            .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        said?.let { Text(text = it, style = VelaType.caption, color = VelaColors.textSecondary) }
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
        ) {
            if (writing && onNote != null) {
                NoteField(draft = draft, onChange = { draft = it }, modifier = Modifier.weight(1f))
                CapsuleButton(
                    text = "发出",
                    onClick = {
                        if (draft.isNotBlank()) {
                            onNote(noteMessage(card, draft))
                            said =
                                when {
                                    disconnected -> "已断开,点「连上」后发"
                                    online -> "交给 Vela 了,由它转给这件任务"
                                    else -> "连不上,先排着,连上就发"
                                }
                            draft = ""
                            writing = false
                        }
                    },
                    background = VelaColors.fillEmphasis,
                )
            } else {
                if (stop != null) {
                    StopTwice(step = rememberTwoStep(), enabled = !stopping, onStop = stop, icon = MaterialSymbols.StopCircle) { press ->
                        CapsuleButton(text = "停止…", onClick = press, enabled = !stopping, icon = MaterialSymbols.StopCircle)
                    }
                }
                if (onNote != null) {
                    CapsuleButton(text = "捎句话…", onClick = { writing = true }, wide = true, modifier = Modifier.weight(1f))
                }
            }
        }
    }
}

@Composable
private fun NoteField(
    draft: String,
    onChange: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    val shape = RoundedCornerShape(DesignTokens.Radius.xl.dp)
    Box(
        modifier
            .heightIn(min = TouchTarget)
            .clip(shape)
            .background(VelaColors.fill)
            .padding(horizontal = DesignTokens.Spacing.lg.dp, vertical = DesignTokens.Spacing.sm.dp),
        contentAlignment = Alignment.CenterStart,
    ) {
        if (draft.isEmpty()) Text(text = "想让它知道什么…", style = VelaType.body, color = VelaColors.textTertiary)
        BasicTextField(
            value = draft,
            onValueChange = onChange,
            textStyle = VelaType.body.copy(color = VelaColors.primary),
            cursorBrush = SolidColor(VelaColors.primary),
            maxLines = NOTE_MAX_LINES,
            modifier = Modifier.fillMaxWidth().focusRequester(focus).testTag("note-field"),
        )
    }
}

private const val NOTE_MAX_LINES = 4

/** 「发完说一声」停多久 */
private const val SAID_MS = 3_000L
