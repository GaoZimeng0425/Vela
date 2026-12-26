package com.gaozimeng.vela.android.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.sendBlocker
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.commands.CommandRow
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.ResumeRow
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.TriggerMatch
import com.gaozimeng.vela.android.commands.normalizeSkillMentions
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.ui.theme.velaSpatialFast
import kotlinx.coroutines.delay

/** 输入条([ComposerBar])拆出来的几件:右边那一排、两张小卡的开合、跟着键盘退出编辑、听写停下后的那一小会儿 */

/** 命令弹窗的第几步:命令列表,或 /resume 选中之后原地换成的旧对话列表 */
internal enum class SheetStage {
    Commands,

    Resumes,
}

/** 命令弹窗要的三样:skill 候选、能切回的旧对话、有没有命令在途。没接 [CommandModel](预览)时停在「在读」 */
internal data class Candidates(
    val skills: SkillList,
    val resumes: ResumeList,
    val working: Boolean,
)

@Composable
internal fun collectCandidates(commands: CommandModel?): Candidates {
    val skills = commands?.skills?.collectAsStateWithLifecycle()?.value ?: SkillList(loading = true, items = emptyList())
    val resumes = commands?.resumables?.collectAsStateWithLifecycle()?.value ?: ResumeList(loading = true, items = emptyList())
    val working = commands?.working?.collectAsStateWithLifecycle()?.value ?: false
    return Candidates(skills, resumes, working)
}

/**
 * 键盘自己收起来的时候(按返回键)也退出编辑:不然输入条展开着、光标闪着,键盘却没了。
 * 先见过键盘([imeSeen])再算——刚拿到焦点那一刻键盘还没起来,不能当成「收起了」。
 * 命令弹窗开着时先不退:收键盘多半是要看弹窗里剩下的行,返回键也还要靠它一步步退;等弹窗收了再退
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun EndEditingWithKeyboard(
    editing: Boolean,
    sheetOpen: Boolean,
    /** 传状态本身、用时现读:传值的话,清掉之后这一帧里读到的还是旧的「见过」,刚点进来就被当成收了键盘 */
    imeSeen: MutableState<Boolean>,
    onLeave: () -> Unit,
) {
    val imeVisible by rememberUpdatedState(WindowInsets.isImeVisible)
    val sheet by rememberUpdatedState(sheetOpen)
    val leave by rememberUpdatedState(onLeave)
    LaunchedEffect(editing) {
        if (!editing) return@LaunchedEffect
        imeSeen.value = false
        snapshotFlow { imeVisible to sheet }.collect { (visible, sheetUp) ->
            if (visible) {
                imeSeen.value = true
            } else if (imeSeen.value && !sheetUp) {
                leave()
            }
        }
    }
}

/**
 * 听写刚停下的那一小会儿,右边几粒都不算数:声纹条缩回圆、几粒挪位,发送与停止正好到了原来是麦克风的地方。
 * 识别会自己结束,想点一下停止的那一下这时才落下来,不能算成发送、停掉这一轮或重新开听
 */
@Composable
internal fun rememberSettling(listening: Boolean): Boolean {
    val haptics = rememberHaptics()
    var heardJustNow by remember { mutableStateOf(false) }
    LaunchedEffect(listening) {
        // 开始听、停止听各轻轻一下:识别自己结束的也算,手机可能不在眼前
        if (listening) {
            haptics.tick()
            heardJustNow = true
        } else {
            if (heardJustNow) haptics.tick()
            delay(SETTLE_AFTER_LISTENING_MS)
            heardJustNow = false
        }
    }
    return heardJustNow && !listening
}

/** 输入条右边那一排:停止、(在听时的)发送、麦克风、发送 */
@Composable
internal fun ComposerActions(
    running: Boolean,
    showStopRecordingSend: Boolean,
    showSend: Boolean,
    settling: Boolean,
    onStop: () -> Unit,
    send: @Composable () -> Unit,
    mic: @Composable () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        ActionSlot(visible = running) {
            ComposerCircleButton(
                icon = MaterialSymbols.StopCircle,
                contentDescription = "停止",
                onClick = { if (!settling) onStop() },
                modifier = Modifier.testTag("composer-stop"),
            )
        }
        // 在听时麦克风留在最右、发送在它左边:第一个字一出来发送键就有了,放在麦克风原来的位置上,
        // 想点一下停止的那一下会把听到一半的话发出去
        ActionSlot(visible = showStopRecordingSend) { send() }
        mic()
        ActionSlot(visible = showSend) { send() }
    }
}

/** 右边一排里会来会走的一粒(停止、发送):宽度连着变,左右的几粒跟着让,不跳 */
@Composable
private fun ActionSlot(
    visible: Boolean,
    content: @Composable () -> Unit,
) {
    AnimatedVisibility(
        visible = visible,
        enter = expandHorizontally(velaSpatialFast(), clip = false) + fadeIn(velaEffects()) + scaleIn(velaSpatialFast()),
        exit = shrinkHorizontally(velaSpatialFast(), clip = false) + fadeOut(velaEffects()) + scaleOut(velaSpatialFast()),
    ) { content() }
}

/** 命令弹窗(打字弹出的、从「+」点开的同一个)的开合 */
@Composable
internal fun CommandSheetPop(
    open: Boolean,
    browsing: Boolean,
    skillsCard: Boolean,
    typed: TriggerMatch?,
    showingResumes: Boolean,
    rows: List<CommandRow>,
    candidates: Candidates,
    query: String,
    onQueryChange: (String) -> Unit,
    onPickCommand: (CommandKind) -> Unit,
    onPickSkill: (SkillCandidate) -> Unit,
    onPickResume: (ResumeRow) -> Unit,
) {
    // 收回去的那一小会儿触发词与小卡已经换了:照最后那一份画完
    var shownTrigger by remember { mutableStateOf<ComposerTrigger>(ComposerTrigger.Commands) }
    var shownBrowsing by remember { mutableStateOf(false) }
    if (open) {
        shownBrowsing = browsing
        shownTrigger =
            when {
                !browsing -> typed?.trigger ?: shownTrigger
                skillsCard -> ComposerTrigger.Skills
                else -> ComposerTrigger.Commands
            }
    }
    PopFromBar(visible = open, origin = SheetOrigin) {
        CommandSheet(
            trigger = shownTrigger,
            showingResumes = showingResumes,
            commands = rows,
            skills = candidates.skills,
            resumes = candidates.resumes,
            working = candidates.working,
            query = if (shownBrowsing) query else typed?.query.orEmpty(),
            onQueryChange = if (shownBrowsing) onQueryChange else null,
            onPickCommand = { if (open) onPickCommand(it) },
            onPickSkill = { if (open) onPickSkill(it) },
            onPickResume = { if (open) onPickResume(it) },
            modifier = Modifier.padding(bottom = DesignTokens.Spacing.xs.dp).testTag("composer-sheet"),
        )
    }
}

/** 「+」菜单的开合:三个附件入口点了先收菜单,再去开系统的选择器 */
@Composable
internal fun PlusMenuPop(
    visible: Boolean,
    pickers: AttachmentPickers?,
    onClose: () -> Unit,
    onCommands: () -> Unit,
    onSkills: () -> Unit,
) {
    fun closing(open: () -> Unit): () -> Unit =
        {
            onClose()
            open()
        }
    PopFromBar(visible = visible, origin = PickerOrigin) {
        PlusMenu(
            pickers = pickers?.let { it.copy(photos = closing(it.photos), camera = closing(it.camera), files = closing(it.files)) },
            onCommands = onCommands,
            onSkills = onSkills,
            modifier = Modifier.padding(bottom = DesignTokens.Spacing.sm.dp),
        )
    }
}

/** 换挡小卡的开合 */
@Composable
internal fun PickerPop(
    visible: Boolean,
    content: @Composable () -> Unit,
) {
    PopFromBar(visible = visible, origin = PickerOrigin, content = content)
}

/**
 * 发一句话:skill 点名写回「$名字」;有附件就连附件一起走附件通道(只有附件没有字也发),发完从草稿里拿掉。
 * 附件还在传或没传上的回假、说一句为什么,什么都不发。
 */
internal fun submitMessage(
    said: String,
    skillNames: List<String>,
    attachments: ComposerAttachments?,
    tray: List<DraftAttachment>,
    onSend: (String) -> Unit,
    onBlocked: (String) -> Unit,
): Boolean {
    val body = normalizeSkillMentions(said, skillNames)
    if (attachments == null || tray.isEmpty()) {
        onSend(body)
        return true
    }
    sendBlocker(tray)?.let {
        onBlocked(it)
        return false
    }
    attachments.send(body.trim(), tray)
    attachments.uploader.consume(tray.map { it.id }.toSet())
    return true
}

/** 命令弹窗从输入条的上沿正中长出来 */
private val SheetOrigin = TransformOrigin(0.5f, 1f)

/** 菜单与换挡小卡从左下角长出来:「+」与胶囊的正上方 */
private val PickerOrigin = TransformOrigin(0.1f, 1f)

/** 听写停下后多久之内,点发送、停止与麦克风不算数。够盖住「看见它停了、手已经落下去」与连点两下,又短到不耽误接着发 */
private const val SETTLE_AFTER_LISTENING_MS = 600L
