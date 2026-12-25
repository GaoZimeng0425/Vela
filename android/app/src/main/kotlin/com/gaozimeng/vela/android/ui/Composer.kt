package com.gaozimeng.vela.android.ui

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.attach.sendBlocker
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.commandRows
import com.gaozimeng.vela.android.commands.effortCommand
import com.gaozimeng.vela.android.commands.filterCommands
import com.gaozimeng.vela.android.commands.filterSkills
import com.gaozimeng.vela.android.commands.findTrigger
import com.gaozimeng.vela.android.commands.insertMention
import com.gaozimeng.vela.android.commands.matchingCommands
import com.gaozimeng.vela.android.commands.replaceTrailingToken
import com.gaozimeng.vela.android.commands.sheetTrigger
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.ui.components.rememberHaptics
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.DictationState
import com.gaozimeng.vela.android.voice.MIC_DENIED_TEXT
import com.gaozimeng.vela.android.voice.TalkSession

/**
 * 手机端的输入条(2026-12-23 用户要求照 Claude 手机应用的 Composer 复刻,在那台手机上按像素量过):
 *
 * - **收起**(输入框没有焦点):一粒药丸,高 [ComposerCollapsedHeight]。最左边是「+」,挨着是权限档胶囊,中间是输入框(占位「说点什么…」),
 *   右边是圆按钮:麦克风(没字时它是实心的那一粒——点一下就开始听写),有字时多一粒实心的发送,有一轮在跑时多一粒停止。
 * - **展开**(输入框拿到焦点,或在听写——听到的字要看得全):长成两层(圆角不变,见 [ComposerCornerRadius]),上层是输入框,下层是「+」、权限档胶囊与右边那几粒。摆法与怎么连着变在 [ComposerSurface]。
 *   输入框是同一个节点,只挪位置,焦点不丢。
 * - **退出编辑**:点消息列表就收起([endEditingOnTap]),键盘收起时也收(按了返回键那一类);命令弹窗开着时
 *   收键盘不算退出,把地方让给弹窗。
 * - **命令弹窗**:打「/」或「$」浮在输入条正上方,后面接着打字就过滤;打字弹出的只在编辑时开。
 * - **「+」菜单**([PlusMenu]):照片、拍照、文件、命令、Skill。后两项打开同一个弹窗,顶上带搜索框,不往草稿里写东西。
 *   菜单、从它点开的弹窗、换挡小卡是同一个位置的小卡,同一时刻只开一张,开没开归对话页([pickerOpen])。
 * - **附件**([attachments],没接上是 null):附件块排在输入框上方,发送时一起带走;执行命令不带走。
 * - **换挡**(2026-12-24 用户定):权限档胶囊收起、展开都在最左边写着现在哪一档,点它从胶囊往上弹出小卡([ComposerPicker]),
 *   选了就收;返回键、再点一下胶囊、点回输入框也收。点外面收由对话页接([pickerOpen] 归它管)。换挡不退出编辑。
 *
 * 圆按钮画出来 [ComposerButtonSize] 大,点得到的范围照 [TouchTarget]。数都从刻度与触控区推,见各常量。
 */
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
    /** 按住说话的那一次。对话页传自己的那份进来(放行卡弹出时它要打断) */
    talk: TalkSession = rememberTalkSession(dictation),
    /** 听写没听成(没权限、没听清、没有识别服务),给一句人话 */
    onDictationFailed: (String) -> Unit,
    onSend: (String) -> Unit,
    onStop: () -> Unit,
    /** 有小卡开着没有;开合的状态归对话页,它要在小卡开着时接住点在外面的那一下。开的是哪张在 [ComposerCard] */
    pickerOpen: Boolean,
    onPickerOpenChange: (Boolean) -> Unit,
    onPickPermission: (PermissionMode) -> Unit,
    onPickEffort: (Effort) -> Unit,
    modifier: Modifier = Modifier,
    /** 预览与测试用:一出来输入框里就有的字 */
    initialText: String = "",
    /** 预览与测试用:一出来就让输入框拿到焦点,画的是展开的样子 */
    autofocus: Boolean = false,
    /** 附件通道;null = 没接上,菜单里不出「照片」「拍照」「文件」 */
    attachments: ComposerAttachments? = null,
    /** 预览与测试用:[pickerOpen] 为真时一出来开的是哪张 */
    initialCard: ComposerCard = ComposerCard.Picker,
) {
    // 连光标一起记:听写、命令、skill 改了字之后光标放到末尾,接着打字才接在后面
    var field by rememberSaveable(stateSaver = TextFieldValue.Saver) {
        mutableStateOf(TextFieldValue(initialText, TextRange(initialText.length)))
    }
    val text = field.text

    /** 输入框有没有焦点:有就是「在编辑」,输入条展开 */
    var editing by remember { mutableStateOf(false) }

    // 打字弹出的弹窗:末尾那个词以「/」「$」开头就开;点过返回、或弹窗收了,记住这次不看它,再打新字才再看
    var dismissed by remember { mutableStateOf(false) }
    var stage by remember { mutableStateOf(SheetStage.Commands) }
    var card by remember { mutableStateOf(initialCard) }

    /** 从「+」打开的弹窗里搜索框的字 */
    var query by remember { mutableStateOf("") }
    val browsing = pickerOpen && (card == ComposerCard.Commands || card == ComposerCard.Skills)

    val candidates = collectCandidates(commands)
    val skills = candidates.skills
    val rows = remember { commandRows() }
    val match = findTrigger(text)
    val matchesSomething =
        match != null &&
            when (match.trigger) {
                ComposerTrigger.Commands -> stage == SheetStage.Resumes || filterCommands(rows, match.query).isNotEmpty()

                // 一个 skill 都没有时照样开,让它说「还没有」;有 skill 但一个都对不上就不挡着
                ComposerTrigger.Skills ->
                    match.query.isEmpty() || skills.items.isEmpty() && skills.loading || filterSkills(skills.items, match.query).isNotEmpty()
            }
    val typing = editing && matchesSomething && !dismissed && !pickerOpen
    val open = typing || browsing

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
    val haptics = rememberHaptics()

    fun closeCard() {
        if (pickerOpen) onPickerOpenChange(false)
    }

    fun openCard(next: ComposerCard) {
        card = next
        stage = SheetStage.Commands
        query = ""
        onPickerOpenChange(true)
    }
    // 小卡收了(点外面也走这里),从菜单进的弹窗下次从头来
    LaunchedEffect(pickerOpen) {
        if (!pickerOpen && card != ComposerCard.Picker) stage = SheetStage.Commands
    }
    val tray = attachments?.let { rememberDraftAttachments(it.uploader, onDictationFailed) }.orEmpty()
    val pickers = attachments?.let { rememberAttachmentPickers(it.uploader, onDictationFailed).copy(offer = it.offer) }

    // 发一句话(键盘上的发送与按住说话松手都走这里);回假 = 附件还没准备好,什么都没发
    val submit: (String) -> Boolean = { said ->
        submitMessage(said, skills.items.map { it.name }, attachments, tray, onSend, onDictationFailed)
    }

    // 弹窗开着时返回键先退回命令列表(/resume 的两步选照 Mac:Esc 先退回,再按才收起),再按才收弹窗;
    // 没有弹窗、还在编辑时返回键退出编辑。键盘开着的那一下返回被系统拿去收键盘了,到不了这里,见下面盯着键盘那一段
    BackHandler(enabled = open) {
        when {
            stage == SheetStage.Resumes -> stage = SheetStage.Commands
            browsing -> closeCard()
            else -> dismissed = true
        }
    }

    LaunchedEffect(autofocus) {
        if (autofocus) focusRequester.requestFocus()
    }

    var imeSeen by remember { mutableStateOf(false) }
    EndEditingWithKeyboard(
        editing = editing,
        sheetOpen = open,
        imeSeen = imeSeen,
        onImeSeen = { imeSeen = it },
        onLeave = {
            // 换挡的小卡开着时,这一下返回是冲着它来的,一起收
            closeCard()
            dictation.stop()
            focusManager.clearFocus()
        },
    )

    BindTalkField(talk, dictation, read = { field.text }, write = { setText(it) }, onSend = submit, onFailed = onDictationFailed)
    val phase by talk.phase.collectAsStateWithLifecycle()
    TalkEffects(talk)
    // 面板在按住够久之后才出:点一下的不闪一下面板
    val talking = phase.showsPanel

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

    // 执行一条命令。[fromDraft] = 命令词是打在输入框里的,执行完从草稿里删掉;从「+」菜单点的不碰草稿,也不带走附件
    fun runCommand(
        kind: CommandKind,
        fromDraft: Boolean,
    ) {
        // 输入框里的命令词要换掉了,还在听的那一次不能再把它写回来
        if (fromDraft) dictation.discard()
        if (kind == CommandKind.Resume) {
            // 两步选:弹窗原地换成旧对话列表;收着的药丸上按发送的,先回到编辑,弹窗才开得出来
            stage = SheetStage.Resumes
            if (!editing && !browsing) focusRequester.requestFocus()
            return
        }
        when (kind) {
            CommandKind.StartOver -> {
                haptics.heavy()
                commands?.startOver()
            }

            CommandKind.Compact -> commands?.compact()

            CommandKind.Reload -> commands?.reload()

            is CommandKind.SetEffort -> commands?.setEffort(kind.effort)

            CommandKind.Resume -> Unit
        }
        if (fromDraft) setText(replaceTrailingToken(field.text, ""))
        closeCard()
    }

    // 选了一个 skill:打字弹出的把触发词换成「$名字 」,从菜单点的插在光标处;都不发送,照 Mac
    val pickSkill: (SkillCandidate) -> Unit = { skill ->
        val mention = "$${skill.name} "
        dictation.discard()
        if (browsing) {
            val next = insertMention(field.text, field.selection.min, field.selection.max, mention)
            setField(TextFieldValue(next.text, TextRange(next.cursor)))
            closeCard()
            focusRequester.requestFocus()
        } else {
            setText(replaceTrailingToken(field.text, mention))
        }
        // 接着要打字:键盘收过的把它叫回来,别因为弹窗收了就退出编辑
        imeSeen = false
        keyboard?.show()
    }

    // 占位字有多宽(跟着系统字号变):收起时胶囊再长也给它留够
    val measurer = rememberTextMeasurer()
    val hintWidth = remember(measurer) { measurer.measure(COMPOSER_HINT, VelaType.body).size.width }

    val hasText = text.isNotBlank()
    val current = permissionOptions.firstOrNull { it.mode == mode }

    // 只盯「在不在听」:音量一秒变好几十次,那个只让声纹条自己重画
    val dictationState = dictation.state.collectAsStateWithLifecycle()
    val listening by remember(dictationState) { derivedStateOf { dictationState.value is DictationState.Listening } }

    val settling = rememberSettling(listening)

    // 收起还是展开;两种样子之间怎么连着变在 ComposerSurface。有附件时保持展开,附件块才摆得开
    val active = editing || listening || talking
    val tall = active || tray.isNotEmpty()
    // 没有弹窗、小卡时返回键退出编辑、停下听写。三条返回互相错开,不靠谁挂在后面
    BackHandler(enabled = active && !open && !pickerOpen) {
        dictation.stop()
        focusManager.clearFocus()
    }
    // 菜单、换挡小卡开着时返回键先收它,编辑照旧
    BackHandler(enabled = pickerOpen && !browsing) { onPickerOpenChange(false) }

    val hasContent = hasText || tray.isNotEmpty()
    // 末尾是一条命令时发送键执行它,附件传没传完都点得了
    val typedEffort = if (dismissed) null else effortCommand(text, efforts)
    val typedCommand = if (dismissed) null else matchingCommands(text, rows).firstOrNull()
    val sendable = typedEffort != null || typedCommand != null || sendBlocker(tray) == null

    val sendButton: @Composable () -> Unit = {
        ComposerCircleButton(
            icon = MaterialSymbols.ArrowUpward,
            contentDescription = if (sendable) "发送" else sendBlocker(tray).orEmpty(),
            onClick = onClick@{
                // 发出去之后这一粒还在缩回去的那一小会儿,再点一下不能发一句空的
                if (settling || !hasContent) return@onClick
                closeCard()
                // 末尾那个词正好是一条命令时,发送键照 Mac 的回车:执行那条命令,不把「/new」当一句话发出去
                // ——点了别处、缩成药丸之后也一样;按返回收掉过弹窗的照常发送,同 Mac 上按 Esc 之后回车照发
                when {
                    typedEffort != null -> {
                        dictation.discard()
                        setText(text.substring(0, typedEffort.start))
                        // 没写哪一档的,打开换挡小卡让人挑
                        typedEffort.effort?.let { commands?.setEffort(it) } ?: openCard(ComposerCard.Picker)
                    }

                    typedCommand != null -> runCommand(typedCommand, fromDraft = true)

                    else -> {
                        // 在听着发的,停听那一下已经震过
                        if (!listening) haptics.tick()
                        dictation.discard()
                        if (submit(text)) setText("")
                    }
                }
            },
            filled = true,
            enabled = sendable,
            modifier = Modifier.testTag("composer-send"),
        )
    }

    // 键盘让出的那一段不在这里垫:整叠(放行卡、命令弹窗、输入条)由 ChatBottomDock 一起垫在键盘之上。
    // 底下留一档 lg,离键盘(或屏幕底)这么远
    Column(modifier.fillMaxWidth().padding(BottomBarMargins)) {
        // 命令弹窗、「+」菜单与换挡的小卡摆在输入条正上方,不占高度(floatAbove):开合时输入条和身后的消息都不挪位。
        // 高度不够时输入条先拿够自己的(它不带 weight),小卡用剩下的、在里面滚
        Box(Modifier.weight(1f, fill = false).floatAbove()) {
            CommandSheetPop(
                open = open,
                browsing = browsing,
                skillsCard = card == ComposerCard.Skills,
                typed = match,
                showingResumes = stage == SheetStage.Resumes,
                rows = rows,
                candidates = candidates,
                query = query,
                onQueryChange = { query = it },
                onPickCommand = { runCommand(it, fromDraft = !browsing) },
                onPickSkill = pickSkill,
                onPickResume = { row ->
                    commands?.resume(row.id)
                    if (!browsing) {
                        dictation.discard()
                        setText(replaceTrailingToken(field.text, ""))
                    }
                    closeCard()
                },
            )
            PlusMenuPop(
                visible = pickerOpen && card == ComposerCard.Menu,
                pickers = pickers,
                onClose = { closeCard() },
                onCommands = { openCard(ComposerCard.Commands) },
                onSkills = { openCard(ComposerCard.Skills) },
            )
            PickerPop(pickerOpen && card == ComposerCard.Picker) {
                ComposerPicker(
                    mode = mode,
                    permissionOptions = permissionOptions,
                    effort = effort,
                    efforts = efforts,
                    onPickPermission = {
                        onPickerOpenChange(false)
                        onPickPermission(it)
                    },
                    onPickEffort = {
                        onPickerOpenChange(false)
                        onPickEffort(it)
                    },
                    modifier = Modifier.padding(bottom = DesignTokens.Spacing.sm.dp),
                )
            }
        }
        ComposerSurface(
            tall = tall,
            hintWidth = hintWidth,
            plus = {
                if (talking) {
                    Box(Modifier)
                } else {
                    ComposerCircleButton(
                        icon = MaterialSymbols.Add,
                        contentDescription = "添加附件、命令或 skill",
                        onClick = {
                            if (pickerOpen && card != ComposerCard.Picker) {
                                closeCard()
                            } else {
                                dictation.stop()
                                openCard(ComposerCard.Menu)
                            }
                        },
                        modifier = Modifier.testTag("composer-plus"),
                    )
                }
            },
            tray = {
                if (attachments != null && tray.isNotEmpty()) {
                    AttachmentTray(tray, onRemove = attachments.uploader::remove, onRetry = attachments.uploader::retry)
                }
            },
            chip = {
                // 名字从 Mac 来;还没连上过就写「权限档」,点开说为什么选不了。听写面板开着时让开
                if (talking) {
                    Box(Modifier)
                } else {
                    ComposerChip(
                        text = current?.label.orEmpty().ifBlank { "权限档" },
                        tint = permissionTint(mode),
                        onClick = { if (pickerOpen && card == ComposerCard.Picker) closeCard() else openCard(ComposerCard.Picker) },
                        modifier = Modifier.testTag("composer-chip"),
                    )
                }
            },
            actions = {
                ComposerActions(
                    running = running && !talking,
                    showStopRecordingSend = hasContent && listening && !talking,
                    showSend = hasContent && !listening && !talking,
                    settling = settling,
                    onStop = {
                        haptics.heavy()
                        onStop()
                    },
                    send = sendButton,
                    mic = {
                        DictationCircle(
                            dictation = dictation,
                            talk = talk,
                            enabled = !settling,
                            onListen = { closeCard() },
                            // 没字时麦克风是实心的那一粒:收起着的输入条上,点它就能说
                            filled = !hasContent,
                            onToggle = {
                                closeCard()
                                dictation.toggle(field.text)
                            },
                            onPermissionDenied = { onDictationFailed(MIC_DENIED_TEXT) },
                            modifier = Modifier.testTag("composer-mic"),
                        )
                    },
                )
            },
            field = {
                Box {
                    ComposerField(
                        value = field,
                        onValueChange = {
                            // 光标动、候选词换不算改字
                            if (it.text != text) {
                                talk.typed()
                                dictation.edited(it.text)
                                closeCard()
                            }
                            setField(it)
                        },
                        // 收起时只露一行;展开后最多长到这么多行,再多的在里面滚
                        maxLines = if (tall) COMPOSER_MAX_LINES else 1,
                        // 点输入框是要打字了,换挡的小卡让开
                        onTouch = { closeCard() },
                        modifier =
                        Modifier
                            // 面板开着时只是看不见:焦点与键盘不动
                            .alpha(if (talking) 0f else 1f)
                            .onFocusChanged {
                                editing = it.isFocused
                                // 退出编辑就从头来:下次点回来先看到命令列表,不接着上次的旧对话列表。
                                // 焦点让给弹窗里的搜索框不算
                                if (!it.isFocused && !pickerOpen) stage = SheetStage.Commands
                            }
                            .focusRequester(focusRequester)
                            .testTag("composer-field"),
                    )
                    if (talking) {
                        TalkPanel(phase = phase, text = text, dictation = dictation, onSend = talk::finish, onCancel = talk::cancel)
                    }
                }
            },
        )
    }
}

/** 输入条展开后输入框最多长到这么多行 */
private const val COMPOSER_MAX_LINES = 6
