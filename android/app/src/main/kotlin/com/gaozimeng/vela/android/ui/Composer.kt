package com.gaozimeng.vela.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.commandRows
import com.gaozimeng.vela.android.commands.matchingCommands
import com.gaozimeng.vela.android.commands.replaceTrailingToken
import com.gaozimeng.vela.android.commands.sheetTrigger
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.motion
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState
import com.gaozimeng.vela.android.voice.MIC_DENIED_TEXT
import kotlinx.coroutines.delay

/**
 * 手机端的输入条(2026-12-23 用户要求照 Claude 手机应用的 Composer 复刻,在那台手机上按像素量过):
 *
 * - **收起**(输入框没有焦点):一粒药丸,高 [ComposerCollapsedHeight]。左边一粒「+」,中间是输入框(占位「说点什么…」),
 *   右边是圆按钮:麦克风(没字时它是实心的那一粒——点一下就开始听写),有字时多一粒实心的发送,有一轮在跑时多一粒停止。
 * - **展开**(输入框拿到焦点,或在听写——听到的字要看得全):长成两层,圆角收到 {rounded.xl},上层是输入框,下层是「+」、权限档胶囊与右边那几粒。
 *   输入框是同一个节点,只挪位置,焦点不丢。
 * - **退出编辑**:点消息列表就收起([endEditingOnTap]),键盘收起时也收(按了返回键那一类);命令弹窗开着时
 *   收键盘不算退出,把地方让给弹窗。
 * - **命令弹窗**:打「/」或「$」浮在输入条正上方;只在编辑时开。
 * - **「权限与强度」**:「+」与权限档胶囊都去开那张面板([ComposerPickerSheet]),面板由对话页画在最上层。
 *
 * 圆按钮画出来 [ComposerButtonSize] 大,点得到的范围照 [TouchTarget]。数都从刻度与触控区推,见各常量。
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun ComposerBar(
    running: Boolean,
    mode: PermissionMode,
    permissionOptions: List<PermissionModeOption>,
    effort: Effort,
    efforts: List<EffortOption>,
    /** 命令(/ 与 $ 的弹窗):null = 没接(预览与测试),弹窗开得动但命令不发 */
    commands: CommandModel?,
    dictation: DictationController,
    /** 听写没听成(没权限、没听清、没有识别服务),给一句人话 */
    onDictationFailed: (String) -> Unit,
    onSend: (String) -> Unit,
    onStop: () -> Unit,
    onOpenPicker: () -> Unit,
    modifier: Modifier = Modifier,
    /** 预览与测试用:一出来输入框里就有的字 */
    initialText: String = "",
    /** 预览与测试用:一出来就让输入框拿到焦点,画的是展开的样子 */
    autofocus: Boolean = false,
) {
    // 连光标一起记:听写、命令、skill 改了字之后光标放到末尾,接着打字才接在后面
    var field by rememberSaveable(stateSaver = TextFieldValue.Saver) {
        mutableStateOf(TextFieldValue(initialText, TextRange(initialText.length)))
    }
    val text = field.text

    /** 输入框有没有焦点:有就是「在编辑」,输入条展开 */
    var editing by remember { mutableStateOf(false) }

    // 弹窗的开合:末尾那个词以「/」或「$」开头就开;点过返回、或弹窗收了,记住这次不看它,再打新字才再看
    var dismissed by remember { mutableStateOf(false) }
    var stage by remember { mutableStateOf(SheetStage.Commands) }
    val trigger = sheetTrigger(text)
    val open = editing && trigger != null && !dismissed

    // 触发词与现在的 field 比,不与上面那个 trigger 比:听写的回调只在开头接一次,手里的 trigger 是旧的
    fun setField(next: TextFieldValue) {
        if (sheetTrigger(next.text) != sheetTrigger(field.text)) {
            dismissed = false
            stage = SheetStage.Commands
        }
        field = next
    }

    fun setText(next: String) = setField(TextFieldValue(next, TextRange(next.length)))

    val focusManager = LocalFocusManager.current
    val focusRequester = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current

    // 弹窗开着时返回键先退回命令列表(/resume 的两步选照 Mac:Esc 先退回,再按才收起),再按才收弹窗;
    // 没有弹窗、还在编辑时返回键退出编辑。键盘开着的那一下返回被系统拿去收键盘了,到不了这里,见下面盯着键盘那一段
    BackHandler(enabled = open) {
        if (stage == SheetStage.Resumes) {
            stage = SheetStage.Commands
        } else {
            dismissed = true
        }
    }

    LaunchedEffect(autofocus) {
        if (autofocus) focusRequester.requestFocus()
    }

    // 键盘自己收起来的时候(按返回键)也退出编辑:不然输入条展开着、光标闪着,键盘却没了。
    // 先见过键盘([imeSeen])再算——刚拿到焦点那一刻键盘还没起来,不能当成「收起了」。
    // 命令弹窗开着时先不退:收键盘多半是要看弹窗里剩下的行,返回键也还要靠它一步步退;等弹窗收了再退
    val imeVisible by rememberUpdatedState(WindowInsets.isImeVisible)
    val sheetOpen by rememberUpdatedState(open)
    var imeSeen by remember { mutableStateOf(false) }
    LaunchedEffect(editing) {
        if (!editing) return@LaunchedEffect
        imeSeen = false
        snapshotFlow { imeVisible to sheetOpen }.collect { (visible, sheet) ->
            if (visible) {
                imeSeen = true
            } else if (imeSeen && !sheet) {
                dictation.stop()
                focusManager.clearFocus()
            }
        }
    }

    // 弹窗弹出时读一遍候选(照 Mac:弹出时就在后台读;CommandModel 里留有上次的结果,先给旧的)
    LaunchedEffect(open) {
        if (open) commands?.refreshCandidates()
    }
    DisposableEffect(dictation) {
        dictation.onText = { setText(it) }
        dictation.onFailed = { onDictationFailed(it) }
        onDispose {
            dictation.onText = null
            dictation.onFailed = null
        }
    }

    val skills =
        commands?.skills?.let { flow ->
            val value by flow.collectAsStateWithLifecycle()
            value
        } ?: SkillList(loading = true, items = emptyList())
    val resumes =
        commands?.resumables?.let { flow ->
            val value by flow.collectAsStateWithLifecycle()
            value
        } ?: ResumeList(loading = true, items = emptyList())
    val working =
        commands?.working?.let { flow ->
            val value by flow.collectAsStateWithLifecycle()
            value
        } ?: false

    // 选中一条命令之后做的事:弹窗里点一行、或弹窗开着时按发送键(照 Mac 的回车),都走这里
    val runCommand: (CommandKind) -> Unit = { kind ->
        // 输入框里的命令词要换掉了,还在听的那一次不能再把它写回来
        dictation.discard()
        when (kind) {
            CommandKind.Resume -> {
                // 两步选:输入框里的词留着,弹窗原地换成旧对话列表;收着的药丸上按的,先回到编辑,弹窗才开得出来
                stage = SheetStage.Resumes
                if (!editing) focusRequester.requestFocus()
            }

            is CommandKind.SetEffort -> {
                commands?.setEffort(kind.effort)
                setText(replaceTrailingToken(text, ""))
            }

            CommandKind.StartOver -> {
                commands?.startOver()
                setText(replaceTrailingToken(text, ""))
            }

            CommandKind.Compact -> {
                commands?.compact()
                setText(replaceTrailingToken(text, ""))
            }

            CommandKind.Reload -> {
                commands?.reload()
                setText(replaceTrailingToken(text, ""))
            }
        }
    }

    val hasText = text.isNotBlank()
    val current = permissionOptions.firstOrNull { it.mode == mode }

    // 只盯「在不在听」:音量一秒变好几十次,那个只让声纹条自己重画
    val dictationState = dictation.state.collectAsStateWithLifecycle()
    val listening by remember(dictationState) { derivedStateOf { dictationState.value is DictationState.Listening } }

    // 听写刚停下的那一小会儿,右边几粒都不算数:声纹条缩回圆、几粒挪位,发送与停止正好到了原来是麦克风的地方。
    // 识别会自己结束,想点一下停止的那一下这时才落下来,不能算成发送、停掉这一轮或重新开听
    var heardJustNow by remember { mutableStateOf(false) }
    LaunchedEffect(listening) {
        if (listening) {
            heardJustNow = true
        } else {
            delay(SETTLE_AFTER_LISTENING_MS)
            heardJustNow = false
        }
    }
    val settling = heardJustNow && !listening

    // 收起与展开之间连着变(动效用 state-change 那一档):高度、圆角、输入框从按钮那一行升到上面
    val tall = editing || listening
    // 没有弹窗时返回键退出编辑、停下听写
    BackHandler(enabled = tall && !open) {
        dictation.stop()
        focusManager.clearFocus()
    }
    val corner by animateDpAsState(if (tall) DesignTokens.Radius.xl.dp else ComposerCollapsedHeight / 2, motion(DesignTokens.Motion.stateChange), label = "corner")
    val height by animateDpAsState(if (tall) ComposerExpandedHeight else ComposerCollapsedHeight, motion(DesignTokens.Motion.stateChange), label = "height")
    val fieldStart by animateDpAsState(if (tall) DesignTokens.Spacing.md.dp else ComposerCollapsedFieldStart, motion(DesignTokens.Motion.stateChange), label = "fieldStart")
    // 展开时抬过整行按钮(连它底下那一档):几行字的时候也不压着按钮的触控区
    val fieldLift by animateDpAsState(if (tall) TouchTarget + DesignTokens.Spacing.xs.dp else DesignTokens.Spacing.xs.dp, motion(DesignTokens.Motion.stateChange), label = "fieldLift")
    // 收起时输入框与按钮同一行,右边让开按钮;展开时输入框独占上面,只留一档边
    val fieldEnd =
        if (tall) {
            DesignTokens.Spacing.md.dp
        } else {
            DesignTokens.Spacing.xs.dp + TouchTarget * (1 + (if (hasText) 1 else 0) + (if (running) 1 else 0))
        }
    val shape = RoundedCornerShape(corner)

    val sendButton: @Composable () -> Unit = {
        ComposerCircleButton(
            icon = MaterialSymbols.ArrowUpward,
            contentDescription = "发送",
            onClick = onClick@{
                if (settling) return@onClick
                // 末尾那个词正好是一条命令时,发送键照 Mac 的回车:执行那条命令,不把「/new」当一句话发出去
                // ——点了别处、缩成药丸之后也一样;按返回收掉过弹窗的、对不上的照常发送,同 Mac 上按 Esc 之后回车照发
                val matched =
                    if (!dismissed && trigger == ComposerTrigger.Commands) matchingCommands(text, commandRows(effort, efforts)) else emptyList()
                when {
                    matched.isEmpty() -> {
                        dictation.discard()
                        onSend(text)
                        setText("")
                    }
                    // 对上好几行(/effort 后面没写档位)就执行排在最前的那一行,同 Mac 的回车挑高亮的那一行
                    else -> runCommand(matched.first())
                }
            },
            filled = true,
            modifier = Modifier.testTag("composer-send"),
        )
    }

    // 键盘让出的那一段不在这里垫:整叠(放行卡、命令弹窗、输入条)由 ChatBottomDock 一起垫在键盘之上。
    // 底下留一档 lg,离键盘(或屏幕底)这么远
    Column(
        modifier
            .fillMaxWidth()
            .padding(
                start = DesignTokens.Spacing.lg.dp,
                end = DesignTokens.Spacing.lg.dp,
                // 上面叠着放行卡时隔开一档
                top = DesignTokens.Spacing.sm.dp,
                bottom = DesignTokens.Spacing.lg.dp,
            ),
    ) {
        // 命令弹窗开在输入条上方:高度不够时输入条先拿够自己的,弹窗用剩下的、在里面滚
        if (open) {
            Box(Modifier.weight(1f, fill = false)) {
                CommandSheet(
                    trigger = trigger,
                    showingResumes = stage == SheetStage.Resumes,
                    commands = commandRows(effort, efforts),
                    skills = skills,
                    resumes = resumes,
                    working = working,
                    onPickCommand = runCommand,
                    onPickSkill = { skill ->
                        // skill 点名:把触发词换成「$名字 」(带空格),不发送,照 Mac
                        dictation.discard()
                        setText(replaceTrailingToken(text, "$${skill.name} "))
                        // 接着要打字:键盘收过的把它叫回来,别因为弹窗收了就退出编辑
                        imeSeen = false
                        keyboard?.show()
                    },
                    onPickResume = { row ->
                        dictation.discard()
                        commands?.resume(row.id)
                        setText(replaceTrailingToken(text, ""))
                    },
                    modifier = Modifier.padding(bottom = DesignTokens.Spacing.xs.dp).testTag("composer-sheet"),
                )
            }
        }
        Box(
            Modifier
                .fillMaxWidth()
                .heightIn(min = height)
                .clip(shape)
                .background(VelaColors.fill)
                .border(Hairline, VelaColors.glassEdge, shape)
                .drawBehind {
                    // 卡顶受光那一条(GlassCard 同一张方子)
                    val inset = HighlightInset.toPx()
                    drawLine(
                        color = VelaColors.glassHighlight,
                        start = Offset(inset, Hairline.toPx() / 2),
                        end = Offset(size.width - inset, Hairline.toPx() / 2),
                        strokeWidth = Hairline.toPx(),
                    )
                }
                .testTag("composer-surface"),
        ) {
            // 按钮那一行:收起、展开都在底下
            Row(
                Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .padding(horizontal = DesignTokens.Spacing.xs.dp, vertical = DesignTokens.Spacing.xs.dp)
                    .height(TouchTarget),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                ComposerCircleButton(
                    icon = MaterialSymbols.Add,
                    contentDescription = "权限与强度",
                    onClick = onOpenPicker,
                    modifier = Modifier.testTag("composer-add"),
                )
                // 胶囊只用几粒按钮剩下的宽度,放不下就截字:系统字体调大时不能把发送键挤窄
                Box(Modifier.weight(1f)) {
                    // 写全名:外面那层 Row 也带一个同名的,在 Box 里直接写会认到它
                    androidx.compose.animation.AnimatedVisibility(
                        visible = tall && current != null,
                        enter = fadeIn(motion(DesignTokens.Motion.stateChange)) + expandHorizontally(motion(DesignTokens.Motion.stateChange)),
                        exit = fadeOut(motion(DesignTokens.Motion.stateChange)) + shrinkHorizontally(motion(DesignTokens.Motion.stateChange)),
                    ) {
                        ComposerChip(
                            text = current?.label.orEmpty().ifBlank { "权限档" },
                            tint = permissionTint(mode),
                            onClick = onOpenPicker,
                            modifier =
                            Modifier
                                .padding(start = DesignTokens.Spacing.sm.dp)
                                .testTag("composer-chip"),
                        )
                    }
                }
                if (running) {
                    ComposerCircleButton(
                        icon = MaterialSymbols.StopCircle,
                        contentDescription = "停止",
                        onClick = { if (!settling) onStop() },
                        modifier = Modifier.testTag("composer-stop"),
                    )
                }
                // 在听时麦克风留在最右、发送在它左边:第一个字一出来发送键就有了,放在麦克风原来的位置上,
                // 想点一下停止的那一下会把听到一半的话发出去
                if (hasText && listening) sendButton()
                DictationCircle(
                    dictation = dictation,
                    // 没字时麦克风是实心的那一粒:收起着的输入条上,点它就能说
                    filled = !hasText,
                    onToggle = { if (!settling) dictation.toggle(text) },
                    onPermissionDenied = { onDictationFailed(MIC_DENIED_TEXT) },
                    modifier = Modifier.testTag("composer-mic"),
                )
                if (hasText && !listening) sendButton()
            }
            // 输入框:收起时叠在按钮那一行里(字从「+」右边开始),展开时升到上面单独一层
            Box(
                Modifier
                    .fillMaxWidth()
                    .padding(start = fieldStart, end = fieldEnd, top = DesignTokens.Spacing.xs.dp, bottom = fieldLift),
            ) {
                BasicTextField(
                    value = field,
                    onValueChange = {
                        // 光标动、候选词换不算改字
                        if (it.text != text) dictation.edited(it.text)
                        setField(it)
                    },
                    textStyle = VelaType.body.copy(color = VelaColors.primary),
                    cursorBrush = SolidColor(VelaColors.primary),
                    // 收起时只露一行;展开后最多长到这么多行,再多的在里面滚
                    maxLines = if (tall) COMPOSER_MAX_LINES else 1,
                    // 占位画在输入框里面:读屏念到的是同一个东西,点到占位也就是点到输入框
                    decorationBox = { inner ->
                        Box(contentAlignment = Alignment.CenterStart) {
                            if (text.isEmpty()) {
                                Text(text = "说点什么…", style = VelaType.body, color = VelaColors.textTertiary, maxLines = 1)
                            }
                            inner()
                        }
                    },
                    modifier =
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = TouchTarget)
                        .onFocusChanged {
                            editing = it.isFocused
                            // 退出编辑就从头来:下次点回来先看到命令列表,不接着上次的旧对话列表
                            if (!it.isFocused) stage = SheetStage.Commands
                        }
                        .focusRequester(focusRequester)
                        .testTag("composer-field"),
                )
            }
        }
    }
}

/** 收起时的输入条多高:一粒药丸,一行触控区加上下各一档 xs(48 + 4 × 2 = 56)。参照上量到的就是 56 */
internal val ComposerCollapsedHeight: Dp = TouchTarget + DesignTokens.Spacing.xs.dp * 2

/** 收起时字从哪儿开始:让开「+」的触控区再隔一档 sm(4 + 48 + 8 = 60)。参照上量到的就是 60 */
internal val ComposerCollapsedFieldStart: Dp = DesignTokens.Spacing.xs.dp + TouchTarget + DesignTokens.Spacing.sm.dp

/**
 * 展开时的输入条多高:收起的高度再加一行输入框(那一行也按触控区算高)。
 * 参照上量到 102,这里 104:四周留白只能取 4dp 一档,多出来的 2dp 看不出来,不为它往刻度里加新的一档
 */
internal val ComposerExpandedHeight: Dp = ComposerCollapsedHeight + TouchTarget

/** 输入条里一粒圆按钮画出来多大:触控区让一圈 md(48 − 12 = 36)。参照上量到的就是 36 */
internal val ComposerButtonSize: Dp = TouchTarget - DesignTokens.Spacing.md.dp

/** 在听时麦克风那一粒从圆拉成长条(DESIGN.md「语音按钮」),宽两粒圆:十二根声纹条摊得开,不被圆边切掉 */
internal val ComposerListeningWidth: Dp = ComposerButtonSize * 2

/** 输入条展开后输入框最多长到这么多行 */
private const val COMPOSER_MAX_LINES = 6

/** 听写停下后多久之内,点发送、停止与麦克风不算数。够盖住「看见它停了、手已经落下去」与连点两下,又短到不耽误接着发 */
private const val SETTLE_AFTER_LISTENING_MS = 600L

/** 命令弹窗的第几步:命令列表,或 /resume 选中之后原地换成的旧对话列表 */
private enum class SheetStage {
    Commands,

    Resumes,
}
