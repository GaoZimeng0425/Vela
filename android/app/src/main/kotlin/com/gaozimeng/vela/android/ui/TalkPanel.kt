package com.gaozimeng.vela.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState
import com.gaozimeng.vela.android.voice.TalkField
import com.gaozimeng.vela.android.voice.TalkPhase
import com.gaozimeng.vela.android.voice.TalkSession

/** 听写面板出来了没有:按够久才出,点一下的不闪一下 */
internal val TalkPhase.showsPanel: Boolean
    get() = this is TalkPhase.Holding || this is TalkPhase.Locked || this is TalkPhase.Finishing

/** 按住说话时输入条里长出来的听写面板:边说边出的字、跟着音量动的声纹、松手会怎样 */
@Composable
internal fun TalkPanel(
    phase: TalkPhase,
    text: String,
    dictation: DictationController,
    onSend: () -> Unit,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val finishing = phase as? TalkPhase.Finishing
    val cancelling = (phase as? TalkPhase.Holding)?.cancelArmed == true || finishing?.waiter?.cancelArmed == true
    val scroll = rememberScrollState()
    // 长话只露最后几行:字一多就跟到底
    LaunchedEffect(text, scroll.maxValue) { scroll.scrollTo(scroll.maxValue) }
    Column(
        // 面板自己接住点击,不漏给身下看不见的输入框
        modifier.fillMaxWidth().pointerInput(Unit) { detectTapGestures {} }.testTag("talk-panel"),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp),
    ) {
        Box(Modifier.fillMaxWidth().heightIn(min = TouchTarget, max = TouchTarget * 3).verticalScroll(scroll)) {
            Text(
                text = text.ifEmpty { "在听…" },
                style = VelaType.lead,
                color = if (cancelling || text.isEmpty()) VelaColors.textSecondary else VelaColors.primary,
                modifier = Modifier.fillMaxWidth().padding(top = DesignTokens.Spacing.sm.dp).testTag("talk-text"),
            )
        }
        LiveBars(dictation, color = if (cancelling) VelaColors.red else VelaColors.primary)
        if (phase is TalkPhase.Locked) {
            Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp)) {
                TalkPill("取消", filled = false, onClick = onCancel, modifier = Modifier.testTag("talk-cancel"))
                TalkPill("发出", filled = true, onClick = onSend, modifier = Modifier.testTag("talk-send"))
            }
        } else {
            TalkHint(
                lines =
                when {
                    cancelling -> listOf("松开取消")
                    finishing?.waiting == true -> listOf("正在发上一句,马上听")
                    finishing != null -> listOf("正在发出…")
                    else -> listOf("松开发出 · 上滑取消", "左滑锁定")
                },
                color = if (cancelling) VelaColors.red else VelaColors.textSecondary,
            )
        }
    }
}

/** 面板底下那句提示:一行放得下就用「 · 」连成一行,放不下(窄屏、大字)按 [lines] 分行,词不从中间断开 */
@Composable
private fun TalkHint(
    lines: List<String>,
    color: Color,
) {
    val measurer = rememberTextMeasurer()
    BoxWithConstraints(Modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        val joined = lines.joinToString(" · ")
        val fits = measurer.measure(joined, VelaType.label).size.width <= constraints.maxWidth
        Text(
            text = if (fits) joined else lines.joinToString("\n"),
            style = VelaType.label,
            color = color,
            textAlign = TextAlign.Center,
        )
    }
}

/** 只有它盯着音量:一秒变几十次,别带着整块面板重画 */
@Composable
private fun LiveBars(
    dictation: DictationController,
    color: Color,
) {
    val state by dictation.state.collectAsStateWithLifecycle()
    VoiceBars(level = (state as? DictationState.Listening)?.level ?: 0f, color = color, count = PANEL_BAR_COUNT)
}

@Composable
private fun TalkPill(
    text: String,
    filled: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(DesignTokens.Radius.full.dp)
    PressTarget(onClick = onClick, modifier = modifier) {
        Box(
            Modifier
                .height(ComposerButtonSize)
                .background(if (filled) VelaColors.primary else VelaColors.fillHover, shape)
                .border(Hairline, VelaColors.glassEdge, shape)
                .padding(horizontal = DesignTokens.Spacing.xl.dp),
            contentAlignment = Alignment.Center,
        ) {
            Text(text = text, style = VelaType.label, color = if (filled) VelaColors.backdrop else VelaColors.primary, maxLines = 1)
        }
    }
}

/** 音量条,越响抬得越高(两端矮、中间高的一副底子)。麦克风里十二根,面板里二十四根 */
@Composable
internal fun VoiceBars(
    level: Float,
    modifier: Modifier = Modifier,
    color: Color = VelaColors.primary,
    count: Int = MIC_BAR_COUNT,
) {
    Row(modifier, verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(BAR_GAP)) {
        repeat(count) { index ->
            val shape01 = 1f - kotlin.math.abs(index - (count - 1) / 2f) / ((count - 1) / 2f)
            val lift = level * (0.4f + 0.6f * shape01)
            val jitter = if (index % 2 == 0) 1f else 0.85f
            val height = BAR_MIN_HEIGHT + (BAR_MAX_HEIGHT - BAR_MIN_HEIGHT) * (lift * jitter).coerceIn(0f, 1f)
            Box(
                Modifier
                    .size(width = BAR_WIDTH, height = height)
                    .background(color, RoundedCornerShape(DesignTokens.Radius.full.dp)),
            )
        }
    }
}

/** 麦克风里那一排的测试标记 */
internal fun Modifier.testTagVoiceBars(): Modifier = testTag("composer-voice-bars")

/** 按住说话在界面这一层要看着的:切后台、通知栏拉下就打断 */
@Composable
internal fun TalkEffects(talk: TalkSession) {
    LifecycleEventEffect(Lifecycle.Event.ON_PAUSE) { talk.interrupt() }
    val window = LocalWindowInfo.current
    LaunchedEffect(talk) {
        var focused = false
        snapshotFlow { window.isWindowFocused }.collect {
            if (focused && !it) talk.interrupt()
            focused = it
        }
    }
}

/** 跟着这一页走的按住说话:它的计时挂在组合的协程上 */
@Composable
internal fun rememberTalkSession(dictation: DictationController): TalkSession {
    val scope = rememberCoroutineScope()
    return remember(dictation) { TalkSession(dictation, scope) }
}

/** 放行卡新来一张时做一件事;一上来就挂着的、走掉的都不算。[ids] 是还在等的那几张 */
@Composable
internal fun OnNewApproval(
    ids: Set<String>,
    action: () -> Unit,
) {
    var seen by remember { mutableStateOf(ids) }
    val act by rememberUpdatedState(action)
    LaunchedEffect(ids) {
        if (!seen.containsAll(ids)) act()
        seen = ids
    }
}

/** 放行卡新来一张就打断:不能说着说着发给了别的事。[ids] 是还在等的那几张 */
@Composable
internal fun InterruptOnNewApproval(
    talk: TalkSession,
    ids: Set<String>,
) {
    OnNewApproval(ids, talk::interrupt)
}

/**
 * 把输入框那几样接给按住说话:读当下的字、发出、换回草稿、说原因。
 * [read]、[write] 只在开头接一次,要读得到当下的值(状态委托),同听写的回调。
 */
@Composable
internal fun BindTalkField(
    talk: TalkSession,
    dictation: DictationController,
    read: () -> String,
    write: (String) -> Unit,
    /** 回假 = 这会儿发不出(附件没传完),字留在输入框里 */
    onSend: (String) -> Boolean,
    onFailed: (String) -> Unit,
) {
    val send by rememberUpdatedState(onSend)
    val fail by rememberUpdatedState(onFailed)
    DisposableEffect(talk) {
        talk.field =
            object : TalkField {
                override val text get() = read()

                override fun send() {
                    val said = read()
                    dictation.discard()
                    if (send(said)) write("")
                }

                override fun restore(draft: String) = write(draft)

                override fun fail(reason: String) = fail.invoke(reason)
            }
        onDispose {
            talk.close()
            talk.field = null
        }
    }
}

private const val MIC_BAR_COUNT = 12
private const val PANEL_BAR_COUNT = 24
private val BAR_MIN_HEIGHT = 2.dp
private val BAR_MAX_HEIGHT = 14.dp
private val BAR_WIDTH = 2.dp
private val BAR_GAP = 1.5.dp
