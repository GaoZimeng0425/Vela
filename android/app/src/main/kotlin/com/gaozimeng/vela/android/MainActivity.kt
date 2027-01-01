package com.gaozimeng.vela.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.attach.GrpcAttachmentUploader
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.questions.QuestionActions
import com.gaozimeng.vela.android.questions.QuestionCenter
import com.gaozimeng.vela.android.questions.QuestionView
import com.gaozimeng.vela.android.service.ApprovalWatchService
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.ui.ApprovalNoticeHaptics
import com.gaozimeng.vela.android.ui.LocalThumbnails
import com.gaozimeng.vela.android.ui.ScanPairScreen
import com.gaozimeng.vela.android.ui.StartScreen
import com.gaozimeng.vela.android.ui.StatusScreen
import com.gaozimeng.vela.android.ui.TaskDetailScreen
import com.gaozimeng.vela.android.ui.menu.ConversationsRoute
import com.gaozimeng.vela.android.ui.nav.ApprovalDock
import com.gaozimeng.vela.android.ui.nav.PageStack
import com.gaozimeng.vela.android.ui.nav.approvalsOnOwnCards
import com.gaozimeng.vela.android.ui.nav.forDock
import com.gaozimeng.vela.android.ui.nav.hasOwnApprovals
import com.gaozimeng.vela.android.ui.theme.VelaTheme

class MainActivity : ComponentActivity() {
    /** 放行通知的权限(Android 13 起):配对完成后的对话页请求一次;不给就只是不弹通知 */
    private val notificationPermission =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            Log.i(NOTICE_TAG, "通知权限${if (granted) "给了" else "没给"}(不给就只是不弹通知,服务照常跑)")
        }

    /** 这个进程里问过一次就不再问 */
    private var notificationsAsked = false

    private val model: AppViewModel by viewModels {
        viewModelFactory {
            initializer {
                val app = application as VelaApplication
                AppViewModel(app.pairingStore, app.link, app.foreground)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val app = application as VelaApplication
        // 点开通知(冷启动):带着请求编号进来,对话页把那张卡亮出来。
        // 转屏之类的重建还带着原来的 intent,那不是又点了一次;应用开着时点的走 onNewIntent
        if (savedInstanceState == null) {
            openFromNotification(intent)
        }
        setContent {
            VelaTheme {
                CompositionLocalProvider(LocalThumbnails provides app.thumbnails) {
                    VelaApp(
                        model = model,
                        chat = app.chat,
                        tasks = app.taskBoard,
                        commands = app.commands,
                        attachments = app.attachments,
                        approvals = app.approvals,
                        questions = app.questions,
                        onChatPage = { ensureNotificationPermission() },
                        onPulseApprovals = app::pulseApprovals,
                    )
                }
            }
        }
    }

    /** 点开通知(App 还开着):带着新的请求编号或行号进来 */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        openFromNotification(intent)
    }

    /** 点通知进来带的两样:放行通知带请求编号(亮那张卡),推送通知带那一轮首行的行号(滚到那一轮,ADR-0061) */
    private fun openFromNotification(intent: Intent?) {
        intent?.getStringExtra(ApprovalWatchService.EXTRA_APPROVAL_ID)?.let(model::onApprovalTapped)
        // 提问通知同一个走法:回对话页、把那张卡亮出来
        intent?.getStringExtra(ApprovalWatchService.EXTRA_QUESTION_ID)?.let(model::onApprovalTapped)
        if (intent?.hasExtra(ApprovalWatchService.EXTRA_PUSH_ROW_ID) == true) {
            model.onPushTapped(intent.getLongExtra(ApprovalWatchService.EXTRA_PUSH_ROW_ID, 0L))
        }
    }

    /** 切到后台、锁屏、关掉之前:还能撤回的放行立刻发出(转屏不算离开) */
    override fun onStop() {
        if (!isChangingConfigurations) (application as VelaApplication).approvals.flush()
        super.onStop()
    }

    private fun ensureNotificationPermission() {
        if (notificationsAsked) return
        notificationsAsked = true
        if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }

    private companion object {
        const val NOTICE_TAG = "VelaApproval"
    }
}

/**
 * 根:照现在是哪一页摆出那一叠页([PageStack],对话页一直垫在底下),并跟着前后台开关连接。
 * 停在对话页以外的页上时,放行从底部升起来([ApprovalDock])。
 */
@Composable
fun VelaApp(
    model: AppViewModel,
    chat: ChatModel,
    tasks: TaskBoardModel,
    commands: CommandModel,
    approvals: ApprovalCenter,
    onChatPage: () -> Unit = {},
    onPulseApprovals: () -> Unit = {},
    /** 附件通道;null = 没接上(测试) */
    attachments: GrpcAttachmentUploader? = null,
    /** 提问中心;null = 没接上(测试) */
    questions: QuestionCenter? = null,
) {
    val page by model.page.collectAsStateWithLifecycle()
    val pairing by model.pairing.collectAsStateWithLifecycle()
    val approvalState by approvals.visible.collectAsStateWithLifecycle()
    // 对话列表里的任务卡按任务号到这里取(与看板同一份数据):没结束的、最近结束的、翻出来的更早的
    val taskState by tasks.tasks.collectAsStateWithLifecycle()
    val taskDetails by tasks.details.collectAsStateWithLifecycle()

    val approvalNotice by approvals.notice.collectAsStateWithLifecycle()

    val questionCenter = questions ?: rememberIdleQuestions()
    val questionView by questionCenter.view.collectAsStateWithLifecycle()
    val question = questionToShow(questionView, approvalState)

    ForegroundEffects(model, onPulseApprovals)
    ApprovalNoticeHaptics(approvalNotice)

    // 配对完成后的对话页:请求一次通知权限(Android 13 起)
    LaunchedEffect(page is Page.Chat) {
        if (page is Page.Chat) onChatPage()
    }

    val trail = rememberSaveable(saver = PageTrail.Saver) { PageTrail() }
    val keys = remember(page, pairing != null) { trail.goTo(page, paired = pairing != null) }
    val stack = remember(keys, page, pairing) { stackOf(keys, page, pairing) }

    // 页头的返回、系统的返回键、往右拖回去,都走这一个
    val goBack: () -> Unit = {
        when (page) {
            is Page.Conversations -> model.closeConversations()
            Page.Scan -> model.closeScanner()
            is Page.Status -> model.closeStatus()
            is Page.Board -> model.closeBoard()
            // 从一件任务的详情点进另一件:一件一件退回来
            is Page.TaskDetail -> taskBeneath(keys)?.let(model::openTask) ?: model.closeTask()
            Page.Loading, Page.Start, is Page.Chat -> Unit
        }
    }

    Box(Modifier.fillMaxSize()) {
        PageStack(pages = stack, onBack = goBack) { current, onTop ->
            VelaPage(
                page = current,
                onTop = onTop,
                model = model,
                chat = chat,
                tasks = tasks,
                commands = commands,
                attachments = attachments,
                approvals = approvals,
                question = question,
                questionActions = questionCenter,
                onBack = goBack,
            )
        }

        val dockShown = remember { mutableSetOf<String>() }
        val onDock = !hasOwnApprovals(page)
        val onCards =
            approvalsOnOwnCards(
                page = page,
                // 扣着撤回的那张还占着它那张任务卡
                pending = approvalState.held.map { it.card } + approvalState.pending,
                onBoard = taskState.cards.mapTo(HashSet()) { it.taskId },
                known = taskDetails.keys + (taskState.cards + taskState.olderFinished).map { it.taskId },
            )
        // 结局在哪儿出,看它最后挂在哪儿:挂回自己任务卡上的、回对话页出的,底部都不再冒那一句
        if (onDock) dockShown -= onCards else dockShown.clear()
        val dock = approvalState.forDock(onCards, dockShown)
        if (onDock) dockShown += dock.pending.map { it.requestId } + dock.held.map { it.card.requestId }
        ApprovalDock(
            state = dock,
            visible = onDock,
            answeringIds = approvals.answering.collectAsStateWithLifecycle().value,
            notice = approvalNotice,
            onAnswer = approvals::answer,
            onDismissNotice = approvals::dismissNotice,
            highlightId = model.highlight.collectAsStateWithLifecycle().value,
            question = question,
            questionActions = questionCenter,
        )
    }
}

/** 没接提问中心(测试)时用一个永远空着的 */
@Composable
private fun rememberIdleQuestions(): QuestionCenter {
    val scope = rememberCoroutineScope()
    return remember { QuestionCenter(scope) }
}

/** 有放行在等(含还能撤回的)时先出放行,问卡让开;放行答完再出 */
private fun questionToShow(
    view: QuestionView,
    approvals: ApprovalState,
): QuestionView? = view.takeIf { !it.isEmpty && approvals.pending.isEmpty() && approvals.held.isEmpty() }

/** 回到前台就连(顺带补一次放行服务),退到后台就不占连接。放在组合里而不是 Activity 里:以后接别的入口时这里不用动 */
@Composable
private fun ForegroundEffects(
    model: AppViewModel,
    onPulseApprovals: () -> Unit,
) {
    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner, model) {
        val observer =
            LifecycleEventObserver { _, event ->
                when (event) {
                    Lifecycle.Event.ON_START -> {
                        model.onForeground()
                        onPulseApprovals()
                    }

                    Lifecycle.Event.ON_STOP -> model.onBackground()
                    else -> Unit
                }
            }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }
}

/** 一页的内容。[onTop] 为假时它被盖着:照样留着,只是相机、听写、本地提示都停 */
@Composable
private fun VelaPage(
    page: Page,
    onTop: Boolean,
    model: AppViewModel,
    chat: ChatModel,
    tasks: TaskBoardModel,
    commands: CommandModel,
    attachments: GrpcAttachmentUploader?,
    approvals: ApprovalCenter,
    question: QuestionView?,
    questionActions: QuestionActions,
    onBack: () -> Unit,
) {
    val linkState by model.linkState.collectAsStateWithLifecycle()
    val approvalState by approvals.visible.collectAsStateWithLifecycle()
    val answering by approvals.answering.collectAsStateWithLifecycle()
    when (page) {
        Page.Loading -> Unit
        Page.Start -> StartScreen(onScan = model::openScanner)
        Page.Scan ->
            ScanPairScreen(
                notice = model.notice.collectAsStateWithLifecycle().value,
                onBack = onBack,
                onPairCode = model::onPairCode,
                active = onTop,
            )

        // 「现在」面板盖在对话页上:两种页走同一处,开合面板时对话页不重建
        is Page.Chat, is Page.Board ->
            ChatPage(
                pairing = (page as? Page.Chat)?.pairing ?: (page as Page.Board).pairing,
                onTop = onTop,
                model = model,
                chat = chat,
                tasks = tasks,
                commands = commands,
                attachments = attachments,
                approvals = approvals,
                question = question,
                questionActions = questionActions,
            )

        is Page.Status ->
            StatusScreen(
                state = linkState,
                macName = page.pairing.macName,
                onScanAgain = model::openScanner,
                onRetry = model::retry,
                onUnpair = model::unpair,
                onBack = onBack,
                onDisconnect = model::disconnect,
                onConnect = model::connect,
                hosts = page.pairing.hosts,
            )

        // 一件任务的卡详情(从「现在」面板或对话里的卡进):那张卡挂着的放行也在这里答
        is Page.TaskDetail -> {
            val pending = approvalState.pending.firstOrNull { it.taskId == page.taskId }
            TaskDetailScreen(
                model = tasks,
                taskId = page.taskId,
                onBack = onBack,
                onOpenTask = model::openTask,
                pendingApproval = pending,
                hold = approvalState.held.firstOrNull { it.card.taskId == page.taskId },
                onAnswerApproval =
                pending?.let { request ->
                    { decision: ApprovalDecision -> approvals.answer(request.requestId, decision) }
                },
                answering = pending?.requestId in answering,
                onTop = onTop,
                online = linkState is LinkState.Connected,
                disconnected = linkState == LinkState.Disconnected,
                onNote = chat::send,
            )
        }

        is Page.Conversations ->
            ConversationsRoute(
                commands = commands,
                macName = page.pairing.macName,
                onBack = onBack,
                // 切回去的结果在对话页上说
                onPicked = onBack,
            )
    }
}
