package com.gaozimeng.vela.android.ui

import android.os.Build
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.approvals.ApprovalNotice
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.FeedItem
import com.gaozimeng.vela.android.chat.buildFeed
import com.gaozimeng.vela.android.commands.CommandKind
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.commands.ComposerTrigger
import com.gaozimeng.vela.android.commands.ResumeList
import com.gaozimeng.vela.android.commands.SkillList
import com.gaozimeng.vela.android.commands.commandRows
import com.gaozimeng.vela.android.commands.matchingCommands
import com.gaozimeng.vela.android.commands.replaceTrailingToken
import com.gaozimeng.vela.android.commands.sheetTrigger
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
import com.gaozimeng.vela.android.ui.components.PressTarget
import com.gaozimeng.vela.android.ui.components.ScrimBack
import com.gaozimeng.vela.android.ui.components.StatusDot
import com.gaozimeng.vela.android.ui.components.recordForScrim
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.icons.SailMark
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.HighlightInset
import com.gaozimeng.vela.android.ui.theme.InputFadeHeight
import com.gaozimeng.vela.android.ui.theme.TopFadeHeight
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.SystemDictationEngine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.launch

/**
 * 对话页:配对过之后的主页(第 4 步起)。消息列表按轮分组铺满整屏,顶栏与输入条浮在它上面
 * (照 Mac 对话窗口的拼法,docs/design/chat-window.md);连接状态页与任务看板从顶栏进。
 *
 * 输入卡片的上方出一叠放行卡([ApprovalStack],docs/design/chat-window.md「手机上的对话页」):
 * 状态由进程级的放行中心镜像前台服务那条流,这里只读。输入条打「/」或「$」浮出命令弹窗,
 * 左边是语音按钮与权限档选择器(第 7 步),听写只写进输入框、发送才发出。
 *
 * 列表是反向的:最末一条钉在屏幕底,流式的新内容自己把它顶上去(Mac 的做法:自动滚动不加动画),
 * 用户往上翻就不动,翻回底接着跟;点「进行中」那行也是滚回底。翻页在接近最顶(反向列表的高号端)时触发。
 */
@Composable
fun ChatScreen(
    chat: ChatModel,
    linkState: LinkState,
    macName: String?,
    onOpenStatus: () -> Unit,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    onOpenBoard: () -> Unit = {},
    /** 命令(/ 与 $ 的弹窗、权限档与思考强度):null = 没接(预览与旧的调用点),弹窗开得动但命令不发 */
    commands: CommandModel? = null,
    approvals: ApprovalState = ApprovalState(),
    answeringIds: Set<String> = emptySet(),
    approvalNotice: ApprovalNotice? = null,
    highlightId: String? = null,
    onAnswer: (String, ApprovalDecision) -> Unit = { _, _ -> },
    onDismissApprovalNotice: () -> Unit = {},
) {
    val chatState by chat.chat.collectAsStateWithLifecycle()
    val pending by chat.pending.collectAsStateWithLifecycle()
    val notice by chat.notice.collectAsStateWithLifecycle()
    val expanded by chat.expanded.collectAsStateWithLifecycle()
    val health by chat.health.collectAsStateWithLifecycle()

    // 听写:识别在系统的语音识别里,结果只写进输入框,发送才发出(ADR-0036 第 3.4 节,照 Mac)
    val context = LocalContext.current
    val dictation =
        remember { DictationController(SystemDictationEngine(context.applicationContext)) }
    DisposableEffect(dictation) {
        onDispose { dictation.shutdown() }
    }

    val feed = remember(chatState, pending, notice, expanded) { buildFeed(chatState, pending, notice, expanded) }

    // 浮层的身后:API 31+ 且列表有内容时才把内容记进层、真的糊开;更早的系统退成短渐变
    val layer = rememberGraphicsLayer()
    val blurEnabled = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && feed.isNotEmpty()

    // 浮条自己的高度,列表的留白跟着它们走(最后一条与输入条之间留一道空,照 Mac)
    val density = LocalDensity.current
    var topBarHeight by remember { mutableIntStateOf(0) }
    var inputBarHeight by remember { mutableIntStateOf(0) }
    val topClear =
        remember(topBarHeight) { with(density) { (topBarHeight + DesignTokens.Spacing.sm.dp.toPx()).toDp() } }
    val bottomClear =
        remember(inputBarHeight) { with(density) { (inputBarHeight + DesignTokens.Spacing.md.dp.toPx()).toDp() } }

    Box(modifier.fillMaxSize().background(VelaColors.backdrop)) {
        if (chatState.rows.isEmpty() && pending.isEmpty()) {
            // 空列表说这里会出现什么(DESIGN.md「Voice & Content Strategy」的「空与错」)。
            // 居中在浮层(顶栏、放行卡与输入条)身后的那块空间里,不放行卡压在字上
            Box(Modifier.fillMaxSize().padding(bottom = bottomClear)) {
                Text(
                    text = "还没有消息。在 Mac 上说一句,或在这里说一句,就开始了。",
                    style = VelaType.body,
                    color = VelaColors.textSecondary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.align(Alignment.Center).padding(DesignTokens.Spacing.xl.dp),
                )
            }
        }
        FeedList(
            feed = feed,
            more = chatState.more,
            topClear = topClear,
            bottomClear = bottomClear,
            onLoadOlder = chat::loadOlder,
            onToggle = chat::toggle,
            onDismissNotice = chat::dismissNotice,
            modifier =
            Modifier
                .fillMaxSize()
                .recordForScrim(layer, blurEnabled),
        )

        ScrimBack(
            layer = layer,
            blurEnabled = blurEnabled,
            fromTop = true,
            modifier =
            Modifier
                .align(Alignment.TopCenter)
                .fillMaxWidth()
                .heightIn(min = TopFadeHeight)
                .onSizeChanged { topBarHeight = it.height },
        ) {
            ChatTopBar(
                linkState = linkState,
                health = health,
                macName = macName,
                now = now,
                onOpenStatus = onOpenStatus,
                onOpenBoard = onOpenBoard,
            )
        }

        ScrimBack(
            layer = layer,
            blurEnabled = blurEnabled,
            fromTop = false,
            modifier =
            Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
                .heightIn(min = InputFadeHeight)
                .onSizeChanged { inputBarHeight = it.height },
        ) {
            Column {
                ApprovalStack(
                    state = approvals,
                    answeringIds = answeringIds,
                    notice = approvalNotice,
                    highlightId = highlightId,
                    onAnswer = onAnswer,
                    onDismissNotice = onDismissApprovalNotice,
                    now = now,
                    modifier = Modifier.padding(horizontal = DesignTokens.Spacing.lg.dp),
                )
                ChatInputBar(
                    running = chatState.running,
                    mode = chatState.permissionMode,
                    permissionOptions = chatState.permissionModes,
                    effort = chatState.effort,
                    efforts = chatState.efforts,
                    commands = commands,
                    dictation = dictation,
                    onDictationDenied = { chat.announce("没有麦克风权限,听写用不了。") },
                    onSend = chat::send,
                    onStop = chat::stop,
                )
            }
        }
    }
}

/** 翻页的边界:离最顶还有这么多条就先取 */
private const val PAGE_EDGE_ITEMS = 8

@Composable
private fun FeedList(
    feed: List<FeedItem>,
    more: Boolean,
    topClear: Dp,
    bottomClear: Dp,
    onLoadOlder: () -> Unit,
    onToggle: (Long) -> Unit,
    onDismissNotice: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val listState = rememberLazyListState()
    val scope = rememberCoroutineScope()

    // 接近最顶(反向列表的高号端)且还有更早的:往前翻一页(翻页期间不重复触发,守卫在 ChatModel)
    LaunchedEffect(listState, feed.size, more) {
        snapshotFlow { listState.layoutInfo.visibleItemsInfo.maxOfOrNull { it.index } ?: 0 }
            .distinctUntilChanged()
            .collect { highest ->
                if (more && highest >= feed.size - PAGE_EDGE_ITEMS) onLoadOlder()
            }
    }

    LazyColumn(
        state = listState,
        reverseLayout = true,
        contentPadding =
        PaddingValues(
            start = DesignTokens.Spacing.lg.dp,
            end = DesignTokens.Spacing.lg.dp,
            top = topClear,
            bottom = bottomClear,
        ),
        modifier = modifier,
    ) {
        // 反向列表:第 0 条钉在屏幕底,所以喂「新 → 旧」;流式的新内容自己把它顶上去
        items(feed.asReversed(), key = ::feedKey) { item ->
            FeedItemView(
                item = item,
                onToggle = onToggle,
                // 点「进行中」那行:滚回底(用户点头的,带动画)
                onResumeFollow = { scope.launch { listState.animateScrollToItem(0) } },
                onDismissNotice = onDismissNotice,
            )
        }
    }
}

/** 列表项的稳定键:行用行号,组用组号,末尾的本地几样各一个 */
private fun feedKey(item: FeedItem): Any =
    when (item) {
        is FeedItem.RowItem -> "r${item.row.id}"
        is FeedItem.TurnHeader -> "h${item.turnId}"
        is FeedItem.ToolGroup -> "g${item.groupId}"
        is FeedItem.Draft -> "draft"
        FeedItem.Running -> "running"
        is FeedItem.Pending -> "p${item.send.requestId}"
        is FeedItem.Notice -> "notice"
    }

/**
 * 顶栏:帆形标记、机器名、状态点与一句话;整条点得动,进连接状态页。
 * 右边多一枚看板的图标按钮(第 7 步接进导航):点它进任务看板,不再进连接状态页。
 */
@Composable
private fun ChatTopBar(
    linkState: LinkState,
    health: ConversationStream.Health,
    macName: String?,
    now: Long,
    onOpenStatus: () -> Unit,
    modifier: Modifier = Modifier,
    onOpenBoard: () -> Unit = {},
) {
    val label = chatStatusLabel(linkState, health, now)
    Box(modifier.fillMaxWidth().statusBarsPadding()) {
        PressTarget(onClick = onOpenStatus, modifier = Modifier.fillMaxWidth()) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .padding(
                        horizontal = DesignTokens.Spacing.lg.dp,
                        vertical = DesignTokens.Spacing.sm.dp,
                    ),
                horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.md.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = SailMark,
                    contentDescription = null,
                    tint = VelaColors.primary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconLg)),
                )
                Column(Modifier.weight(1f)) {
                    Text(
                        text = macName ?: "Mac",
                        style = VelaType.title,
                        color = VelaColors.primary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        StatusDot(tone = label.tone)
                        Text(
                            text = label.detail,
                            style = VelaType.caption,
                            color = VelaColors.textSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                PressTarget(onClick = onOpenBoard) {
                    Icon(
                        imageVector = MaterialSymbols.Checklist,
                        contentDescription = "任务看板",
                        tint = VelaColors.textSecondary,
                        modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                    )
                }
                Icon(
                    imageVector = MaterialSymbols.ChevronRight,
                    contentDescription = "连接状态",
                    tint = VelaColors.textTertiary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconSm)),
                )
            }
        }
    }
}

/** 命令弹窗的第几步:命令列表,或 /resume 选中之后原地换成的旧对话列表 */
private enum class SheetStage {
    Commands,

    Resumes,
}

/**
 * 输入条(第 7 步):左边是语音按钮与权限档选择器,中间多行输入框,发送在最右,有一轮在跑时
 * 它左边多一个停止(照 Mac 的次序)。键盘回车换行、不发送。打「/」或「$」时输入卡片正上方
 * 浮出命令弹窗([CommandSheet]);听写把结果写进输入框,一段一段追加,不自动发送。
 */
@Composable
private fun ChatInputBar(
    running: Boolean,
    mode: PermissionMode,
    permissionOptions: List<PermissionModeOption>,
    effort: Effort,
    efforts: List<EffortOption>,
    commands: CommandModel?,
    dictation: DictationController,
    onDictationDenied: () -> Unit,
    onSend: (String) -> Unit,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var text by rememberSaveable { mutableStateOf("") }

    // 弹窗的开合:末尾那个词以「/」或「$」开头就开;点过返回、或弹窗收了,记住这次不看它,再打新字才再看
    var dismissed by remember { mutableStateOf(false) }
    var stage by remember { mutableStateOf(SheetStage.Commands) }
    val trigger = sheetTrigger(text)
    val open = trigger != null && !dismissed

    fun setText(next: String) {
        if (sheetTrigger(next) != trigger) {
            dismissed = false
            stage = SheetStage.Commands
        }
        text = next
    }

    // 弹窗开着时返回键先退回命令列表(/resume 的两步选照 Mac:Esc 先退回,再按才收起),再按才收弹窗
    BackHandler(enabled = open) {
        if (stage == SheetStage.Resumes) {
            stage = SheetStage.Commands
        } else {
            dismissed = true
        }
    }

    // 弹窗弹出时读一遍候选(照 Mac:弹出时就在后台读;CommandModel 里留有上次的结果,先给旧的)
    LaunchedEffect(open) {
        if (open) commands?.refreshCandidates()
    }
    DisposableEffect(dictation) {
        dictation.onText = { setText(it) }
        dictation.onFailed = { onDictationDenied() }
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
    val dictationState by dictation.state.collectAsStateWithLifecycle()

    val shape = RoundedCornerShape(DesignTokens.Radius.xl.dp)
    // 选中一条命令之后做的事:弹窗里点一行、或弹窗开着时按发送键(照 Mac 的回车),都走这里
    val runCommand: (CommandKind) -> Unit = { kind ->
        when (kind) {
            CommandKind.Resume -> {
                // 两步选:输入框里的词留着,弹窗原地换成旧对话列表
                stage = SheetStage.Resumes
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

    Column(
        modifier
            .fillMaxWidth()
            .navigationBarsPadding()
            .imePadding()
            .padding(
                horizontal = DesignTokens.Spacing.lg.dp,
                vertical = DesignTokens.Spacing.sm.dp,
            ),
    ) {
        if (open && trigger != null) {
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
                    setText(replaceTrailingToken(text, "$${skill.name} "))
                },
                onPickResume = { row ->
                    commands?.resume(row.id)
                    setText(replaceTrailingToken(text, ""))
                },
            )
        }
        Row(
            Modifier
                .fillMaxWidth()
                .background(VelaColors.fill, shape)
                .border(Hairline, VelaColors.glassEdge, shape)
                .drawBehind {
                    // 卡顶受光那一条(GlassCard 同一张方子,圆角是输入卡的 xl)
                    val inset = HighlightInset.toPx()
                    drawLine(
                        color = VelaColors.glassHighlight,
                        start = Offset(inset, Hairline.toPx() / 2),
                        end = Offset(size.width - inset, Hairline.toPx() / 2),
                        strokeWidth = Hairline.toPx(),
                    )
                }
                .padding(
                    horizontal = DesignTokens.Spacing.md.dp,
                    vertical = DesignTokens.Spacing.xs.dp,
                ),
            horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.xs.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            VoiceButton(
                state = dictationState,
                onToggle = { dictation.toggle(text) },
                onPermissionDenied = onDictationDenied,
            )
            PermissionModeSelector(
                mode = mode,
                options = permissionOptions,
                onPick = { picked -> commands?.setPermissionMode(picked) },
            )
            Box(Modifier.weight(1f)) {
                if (text.isEmpty()) {
                    Text(
                        text = "说点什么…",
                        style = VelaType.body,
                        color = VelaColors.textTertiary,
                        maxLines = 1,
                    )
                }
                BasicTextField(
                    value = text,
                    onValueChange = { setText(it) },
                    textStyle = VelaType.body.copy(color = VelaColors.primary),
                    cursorBrush = SolidColor(VelaColors.primary),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            if (running) {
                PressTarget(onClick = onStop) {
                    Icon(
                        imageVector = MaterialSymbols.Stop,
                        contentDescription = "停止",
                        tint = VelaColors.textSecondary,
                        modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                    )
                }
            }
            PressTarget(
                onClick = {
                    if (text.isNotBlank()) {
                        // 命令弹窗开着、末尾那个词正好是它列出的一条命令时,发送键照 Mac 的回车:执行那条命令,
                        // 不把「/new」当一句话发出去;对上好几行(/effort 后面没写档位)就执行排在最前的那一行;
                        // 弹窗收着(按过返回)或对不上的照常发送——同 Mac 上按 Esc 收掉弹窗之后回车照发
                        val matched =
                            if (open && trigger == ComposerTrigger.Commands) matchingCommands(text, commandRows(effort, efforts)) else emptyList()
                        when {
                            matched.isEmpty() -> {
                                onSend(text)
                                setText("")
                            }
                            // 对上好几行(/effort 后面没写档位)就执行排在最前的那一行,同 Mac 的回车挑高亮的那一行
                            else -> runCommand(matched.first())
                        }
                    }
                },
                enabled = text.isNotBlank(),
            ) {
                Icon(
                    imageVector = MaterialSymbols.Send,
                    contentDescription = "发送",
                    tint = if (text.isNotBlank()) VelaColors.primary else VelaColors.textTertiary,
                    modifier = Modifier.size(iconSize(DesignTokens.Typography.iconMd)),
                )
            }
        }
    }
}
