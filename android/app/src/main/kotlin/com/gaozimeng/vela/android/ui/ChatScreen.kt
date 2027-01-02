package com.gaozimeng.vela.android.ui

import android.content.ClipData
import android.os.Build
import android.os.SystemClock
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.union
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.layout
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalClipboard
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.platform.toClipEntry
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.approvals.ApprovalNotice
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.attach.ComposerAttachments
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.buildFeed
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.tasks.TaskKinship
import com.gaozimeng.vela.android.ui.components.LocalToast
import com.gaozimeng.vela.android.ui.components.ScrimBack
import com.gaozimeng.vela.android.ui.components.ToastHost
import com.gaozimeng.vela.android.ui.components.ToastHostState
import com.gaozimeng.vela.android.ui.components.recordForScrim
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.TouchTarget
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.velaEffects
import com.gaozimeng.vela.android.voice.DictationController
import com.gaozimeng.vela.android.voice.SystemDictationEngine
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/**
 * 对话页:配对过之后的主页(第 4 步起)。消息列表按轮分组铺满整屏,顶栏与输入条浮在它上面
 * (照 Mac 对话窗口的拼法,docs/design/chat-window.md);点顶栏进「连接设备」页,任务与会话从右上角的菜单进。
 *
 * 输入条([ComposerBar])的上方出一叠放行卡([ApprovalStack],docs/design/chat-window.md「手机上的对话页」):
 * 状态由进程级的放行中心镜像前台服务那条流,这里只读。输入条打「/」或「$」浮出命令弹窗;
 * 听写只写进输入框、发送才发出;点消息列表退出编辑。换挡在输入条左边的胶囊上,小卡从它往上弹出,点外面这一页来收。
 * 用户点了「断开」时输入条换成「已断开」与一粒「连上」([ComposerSlot]);只是连不上的时候照旧能打字,发出的话排着队。
 * 底下这一整叠(放行卡与输入条)怎么浮在键盘上见 [ChatBottomDock]。
 *
 * 列表里的任务卡与「现在」面板上是同一张(docs/design/chat-window.md「消息列表」):数据按任务号从任务流取([taskCard]),
 * 点开进卡详情([onOpenTask]);任务流里还没有的那件只写出是哪一件。
 *
 * 列表是反向的:最末一条钉在屏幕底,流式的新内容自己把它顶上去;用户往上翻就不动,出一粒「回到最新」,
 * 翻回底接着跟;自己发一句也回到底([FeedScroll])。翻页在接近最顶(反向列表的高号端)时触发。
 */
@Composable
fun ChatScreen(
    chat: ChatModel,
    linkState: LinkState,
    macName: String?,
    onOpenStatus: () -> Unit,
    modifier: Modifier = Modifier,
    now: Long = System.currentTimeMillis(),
    /** 命令(/ 与 $ 的弹窗、权限档与思考强度):null = 没接(预览与旧的调用点),弹窗开得动但命令不发 */
    commands: CommandModel? = null,
    approvals: ApprovalState = ApprovalState(),
    answeringIds: Set<String> = emptySet(),
    approvalNotice: ApprovalNotice? = null,
    highlightId: String? = null,
    /** 点开「做完了」的推送通知回来要滚到的那一轮(首行行号,ADR-0061);null = 没有要滚去的 */
    locateRowId: Long? = null,
    onAnswer: (String, ApprovalDecision) -> Unit = { _, _ -> },
    onDismissApprovalNotice: () -> Unit = {},
    /** 问卡([QuestionStack]):与放行卡同一处,放在它下面;给不给由调用处看有没有放行在等 */
    question: (@Composable () -> Unit)? = null,
    /** 列表里的任务卡按任务号从这里取数据(任务流手里的卡);没接(预览)就只写出是哪一件 */
    taskCard: (String) -> TaskCard? = { null },
    onOpenTask: (String) -> Unit = {},
    taskKinship: (TaskCard) -> TaskKinship = { TaskKinship.None },
    /** 被别的页盖着(对话页一直留在底下,见 ui/nav/PageStack.kt):听写停掉,听到的留在输入框里 */
    covered: Boolean = false,
    /** 顶栏右边那几粒:「⋯」菜单(ui/menu/ChatMenu.kt)。点它们不进「连接设备」页 */
    topBarActions: @Composable RowScope.() -> Unit = {},
    /** 断开着时输入条换成的那一条([DisconnectedBar])上点了「连上」 */
    onConnect: () -> Unit = {},
    /** 附件通道;null = 没接上,输入条的「+」菜单里不出「照片」「拍照」「文件」 */
    attachments: ComposerAttachments? = null,
    /** 输入条上方的「现在」条(ui/now);没接(预览)就没有 */
    nowBar: @Composable () -> Unit = {},
    /** 现在几点:消息下面写「14:32」还是「昨天 14:32」照它 */
    clock: () -> Long = System::currentTimeMillis,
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
    LaunchedEffect(covered) {
        if (covered) dictation.stop()
    }
    // 按住说话:盖住、断开时上面的停收音就连带打断了它;新来一张放行卡也打断——不能说着说着发给了别的事
    val talk = rememberTalkSession(dictation)
    InterruptOnNewApproval(talk, approvals.pending.map { it.requestId }.toSet())
    // 听写面板开着时底下那一叠长高很多:给顶栏与几行对话留位置
    val talkPhase by talk.phase.collectAsStateWithLifecycle()
    val talking = talkPhase.showsPanel

    // 退出编辑(点消息列表收起键盘)见 ComposerBar 的说明;返回键收小卡也在那里
    val focusManager = LocalFocusManager.current
    var pickerOpen by remember { mutableStateOf(false) }

    // 用户点了「断开」:输入条让给「已断开」那一条,跟着它的几样一起收
    val disconnected = linkState == LinkState.Disconnected
    LaunchedEffect(disconnected) {
        if (!disconnected) return@LaunchedEffect
        pickerOpen = false
        dictation.stop()
        focusManager.clearFocus()
    }

    // 小卡开着时身后的列表、顶栏与放行卡对读屏不存在:它看得见的只有小卡、输入条与「关闭」
    val behindPicker = if (pickerOpen) Modifier.clearAndSetSemantics {} else Modifier

    val feed = remember(chatState, pending, notice, expanded) { buildFeed(chatState, pending, notice, expanded) }
    val scope = rememberCoroutineScope()
    // 全局 toast:页里谁要报一声都往这儿发,根布局挂着 [ToastHost] 显示
    val toast = remember { ToastHostState() }
    val clipboard = LocalClipboard.current
    val scroll = rememberFeedScroll()
    val awayFromLatest by remember(scroll) { derivedStateOf { !scroll.atLatest } }

    // 浮层的身后:API 31+ 且列表有内容时才把内容记进层、真的糊开;更早的系统铺实底(ScrimBack)
    val layer = rememberGraphicsLayer()
    val blurEnabled = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && feed.isNotEmpty()

    // 浮条自己的高度(连外沿那一段渐变),列表的留白跟着它们走:停住时第一条、最后一条都不在渐变里。
    // 底下那一条量的是键盘之上的可见高度;列表铺到键盘底下,所以底部的留白要连键盘让出的那一段一起算
    val density = LocalDensity.current
    var topBarHeight by remember { mutableIntStateOf(0) }
    var inputBarHeight by remember { mutableIntStateOf(0) }
    val topClear = with(density) { topBarHeight.toDp() }
    val keyboard = WindowInsets.navigationBars.union(WindowInsets.ime)
    val bottomClear = with(density) { (inputBarHeight + keyboard.getBottom(density)).toDp() }

    // 看大图:记着是哪一张,不挂在列表那一行上——新消息把那一行顶出屏幕也不关
    val thumbnails = LocalThumbnails.current
    var viewing by rememberSaveable { mutableStateOf<String?>(null) }
    LaunchedEffect(covered) { if (covered) viewing = null }
    // 大图是盖满整屏的 Dialog:新来一张放行卡、点放行通知回来,让开。早就挂着的卡不拦着开图
    OnNewApproval(approvals.pending.map { it.requestId }.toSet()) { viewing = null }
    LaunchedEffect(highlightId, locateRowId) { if (highlightId != null || locateRowId != null) viewing = null }
    // 点开「做完了」的推送通知回来(ADR-0061):滚到那一轮。列表里还没画出这一行(刚打开、还在连)就等,最多等 [LOCATE_WAIT_MS];
    // 等不到(换了一场对话、那一轮翻不到了)就停在最新,不报错
    LaunchedEffect(locateRowId) {
        val rowId = locateRowId ?: return@LaunchedEffect
        val keys = listOf("h$rowId", "r$rowId")
        fun drawn() = keys.firstOrNull { key -> scroll.entries.any { it.key == key } }
        val deadline = SystemClock.uptimeMillis() + LOCATE_WAIT_MS
        while (drawn() == null && SystemClock.uptimeMillis() < deadline) delay(LOCATE_POLL_MS)
        drawn()?.let { scroll.jumpTo(it) }
    }
    viewing?.let { id -> thumbnails?.let { PictureViewer(id, it, onClose = { viewing = null }) } }
    val today = rememberToday(clock)

    CompositionLocalProvider(LocalToast provides toast) {
        Box(modifier.fillMaxSize().background(VelaColors.backdrop)) {
            if (chatState.rows.isEmpty() && pending.isEmpty()) {
                // 空列表说这里会出现什么(DESIGN.md「Voice & Content Strategy」的「空与错」)。
                // 居中在浮层(顶栏、放行卡与输入条)身后的那块空间里,不放行卡压在字上
                Box(Modifier.fillMaxSize().then(behindPicker).padding(bottom = bottomClear)) {
                    Text(
                        text = emptyChatText(chatState.known, linkState),
                        style = VelaType.body,
                        color = VelaColors.textSecondary,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.align(Alignment.Center).padding(DesignTokens.Spacing.xl.dp),
                    )
                }
            }
            CompositionLocalProvider(LocalToday provides today, LocalOpenPicture provides { viewing = it.thumbnailId }) {
                FeedList(
                    scroll = scroll,
                    feed = feed,
                    more = chatState.more,
                    topClear = topClear,
                    bottomClear = bottomClear,
                    onLoadOlder = chat::loadOlder,
                    onToggle = chat::toggle,
                    onDismissNotice = chat::dismissNotice,
                    onResend = chat::resend,
                    onDiscard = chat::discard,
                    // 「复制」:整条消息写进剪贴板,顶部居中报一声「已复制」
                    onCopy = { text ->
                        scope.launch { clipboard.setClipEntry(ClipData.newPlainText("消息", text).toClipEntry()) }
                        toast.show("已复制")
                    },
                    now = now,
                    taskCard = taskCard,
                    onOpenTask = onOpenTask,
                    taskKinship = taskKinship,
                    // 没连着时不给点:卡是断开前的样子,排队等连上再说就不一定对了
                    onSay = { text: String -> chat.send(text) }.takeIf { linkState is LinkState.Connected },
                    modifier = Modifier
                        .fillMaxSize()
                        .then(behindPicker)
                        .endEditingOnTap(focusManager, dictation)
                        .recordForScrim(layer, blurEnabled),
                )
            }

            // 左边缘的用户消息指示条:只占可视的对话区,顶栏、放行卡与输入条、小卡都盖在它上面
            MessageRail(
                scroll = scroll,
                feed = feed,
                onJump = { scope.launch { scroll.jumpTo(it) } },
                modifier = Modifier.fillMaxSize().then(behindPicker).padding(top = topClear, bottom = bottomClear),
            )

            LatestPill(
                visible = awayFromLatest,
                onClick = { scope.launch { scroll.glideToLatest() } },
                // 触控区比画出来的多一圈 sm:让出这一圈,画出来的底边正好停在渐变外面
                modifier = Modifier.align(Alignment.BottomCenter).then(behindPicker).padding(bottom = (bottomClear - DesignTokens.Spacing.sm.dp).coerceAtLeast(0.dp)),
            )

            ScrimBack(
                layer = layer,
                blurEnabled = blurEnabled,
                fromTop = true,
                modifier =
                Modifier
                    .align(Alignment.TopCenter)
                    .fillMaxWidth()
                    .then(behindPicker)
                    .onSizeChanged { topBarHeight = it.height },
            ) {
                ChatTopBar(
                    linkState = linkState,
                    health = health,
                    macName = macName,
                    now = now,
                    onOpenStatus = onOpenStatus,
                    actions = topBarActions,
                )
            }

            ChatBottomDock(
                layer = layer,
                blurEnabled = blurEnabled,
                bottomInset = keyboard,
                onHeight = { inputBarHeight = it },
                reserveTop = if (talking) topClear + TalkConversationRoom else 0.dp,
                waiting = approvals.pending.map { it.requestId },
                modifier = Modifier.align(Alignment.BottomCenter).fillMaxWidth(),
                approvals = {
                    ApprovalStack(
                        state = approvals,
                        answeringIds = answeringIds,
                        notice = approvalNotice,
                        highlightId = highlightId,
                        onAnswer = onAnswer,
                        onDismissNotice = onDismissApprovalNotice,
                        now = now,
                        modifier = Modifier.then(behindPicker).padding(horizontal = DesignTokens.Spacing.lg.dp),
                    )
                    question?.let { Box(behindPicker.padding(horizontal = DesignTokens.Spacing.lg.dp)) { it() } }
                },
                now = { Box(behindPicker) { nowBar() } },
                cover = { PickerBackdrop(visible = pickerOpen, onClose = { pickerOpen = false }) },
                input = {
                    ComposerSlot(disconnected = disconnected, onConnect = onConnect) {
                        ComposerBar(
                            running = chatState.running,
                            mode = chatState.permissionMode,
                            permissionOptions = chatState.permissionModes,
                            effort = chatState.effort,
                            efforts = chatState.efforts,
                            commands = commands,
                            dictation = dictation,
                            talk = talk,
                            onDictationFailed = chat::announce,
                            onSend = {
                                scroll.returnToLatest()
                                chat.send(it)
                            },
                            onStop = chat::stop,
                            pickerOpen = pickerOpen,
                            onPickerOpenChange = { pickerOpen = it },
                            onPickPermission = { commands?.setPermissionMode(it) },
                            onPickEffort = { commands?.setEffort(it) },
                            attachments =
                            attachments?.let { real ->
                                ComposerAttachments(real.uploader, real.offer) { text, files ->
                                    scroll.returnToLatest()
                                    real.send(text, files)
                                }
                            },
                        )
                    }
                },
            )

            // 全局 toast:顶层居中一粒,盖在顶栏与列表身上;小卡开着时读屏看不见它
            ToastHost(toast, Modifier.align(Alignment.TopCenter).then(behindPicker))
        }
    }
}

/** 换挡的小卡开着时盖住整页、垫在输入条底下的一层:压暗一点,点到就收。摆在底部那一叠里([ChatBottomDock] 的 cover) */
@Composable
private fun PickerBackdrop(
    visible: Boolean,
    onClose: () -> Unit,
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(velaEffects()),
        exit = fadeOut(velaEffects()),
        modifier = Modifier.coverPage(LocalWindowInfo.current.containerSize.height),
    ) {
        Box(
            Modifier
                .fillMaxSize()
                .background(VelaColors.backdrop.copy(alpha = PICKER_BACKDROP_ALPHA))
                .clickable(
                    interactionSource = remember { MutableInteractionSource() },
                    indication = null,
                    onClickLabel = "关闭",
                    onClick = onClose,
                )
                .semantics { contentDescription = "关闭" }
                .testTag("picker-scrim"),
        )
    }
}

/**
 * 从自己的位置往上、往下各铺出一整窗高([windowHeight],px),自己不占高度:不管摆在页的哪儿都盖得住整页,
 * 伸出屏幕的部分看不见。
 */
private fun Modifier.coverPage(windowHeight: Int): Modifier =
    layout { measurable, constraints ->
        val cover = measurable.measure(Constraints.fixed(constraints.maxWidth, windowHeight * 2))
        layout(cover.width, 0) { cover.place(0, -windowHeight) }
    }

/** 按住说话时顶栏底下至少还看得到这么高的对话 */
private val TalkConversationRoom = TouchTarget * 2

/** 换挡的小卡开着时,身后的页压暗多少 */
private const val PICKER_BACKDROP_ALPHA = 0.5f

/** 点开推送通知后等列表画出那一轮,最多等这么久、多久看一次(刚打开时要先连上、等首条整份) */
private const val LOCATE_WAIT_MS = 8_000L
private const val LOCATE_POLL_MS = 100L
