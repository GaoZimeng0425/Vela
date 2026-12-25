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
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.service.ApprovalWatchService
import com.gaozimeng.vela.android.tasks.TaskBoardModel
import com.gaozimeng.vela.android.tasks.TaskLineage
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.ApprovalNoticeHaptics
import com.gaozimeng.vela.android.ui.ChatScreen
import com.gaozimeng.vela.android.ui.ScanPairScreen
import com.gaozimeng.vela.android.ui.StartScreen
import com.gaozimeng.vela.android.ui.StatusScreen
import com.gaozimeng.vela.android.ui.TaskBoardScreen
import com.gaozimeng.vela.android.ui.TaskDetailScreen
import com.gaozimeng.vela.android.ui.chatStatusLabel
import com.gaozimeng.vela.android.ui.menu.ChatMenuButton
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
            intent?.getStringExtra(ApprovalWatchService.EXTRA_APPROVAL_ID)?.let(model::onApprovalTapped)
        }
        setContent {
            VelaTheme {
                VelaApp(
                    model = model,
                    chat = app.chat,
                    tasks = app.taskBoard,
                    commands = app.commands,
                    approvals = app.approvals,
                    onChatPage = { ensureNotificationPermission() },
                    onPulseApprovals = app::pulseApprovals,
                )
            }
        }
    }

    /** 点开通知(App 还开着):带着新的请求编号进来 */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.getStringExtra(ApprovalWatchService.EXTRA_APPROVAL_ID)?.let(model::onApprovalTapped)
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
) {
    val page by model.page.collectAsStateWithLifecycle()
    val pairing by model.pairing.collectAsStateWithLifecycle()
    val approvalState by approvals.visible.collectAsStateWithLifecycle()
    // 对话列表里的任务卡按任务号到这里取(与看板同一份数据):没结束的、最近结束的、翻出来的更早的
    val taskState by tasks.tasks.collectAsStateWithLifecycle()
    val taskDetails by tasks.details.collectAsStateWithLifecycle()

    val approvalNotice by approvals.notice.collectAsStateWithLifecycle()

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
                approvals = approvals,
                taskState = taskState,
                onBack = goBack,
            )
        }

        val dockShown = remember { mutableSetOf<String>() }
        val onDock = !hasOwnApprovals(page)
        val onCards =
            approvalsOnOwnCards(
                page = page,
                pending = approvalState.pending,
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
        )
    }
}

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
    approvals: ApprovalCenter,
    taskState: TaskState,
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

        is Page.Chat -> {
            val approvalNotice by approvals.notice.collectAsStateWithLifecycle()
            val highlight by model.highlight.collectAsStateWithLifecycle()
            val health by chat.health.collectAsStateWithLifecycle()
            // 换了另一台 Mac 就是另一场对话:草稿与翻到的位置不带过去。同一台换了令牌的,archiveId 不变,都留着
            key(page.pairing.archiveId) {
                ChatScreen(
                    chat = chat,
                    linkState = linkState,
                    macName = page.pairing.macName,
                    onOpenStatus = model::openStatus,
                    commands = commands,
                    approvals = approvalState,
                    answeringIds = answering,
                    // 被盖着时这句在底部那一叠里说
                    approvalNotice = approvalNotice.takeIf { onTop },
                    highlightId = highlight,
                    onAnswer = approvals::answer,
                    onDismissApprovalNotice = approvals::dismissNotice,
                    taskCard = { taskId ->
                        taskState.cards.firstOrNull { it.taskId == taskId }
                            ?: taskState.olderFinished.firstOrNull { it.taskId == taskId }
                    },
                    taskKinship = remember(taskState.cards, taskState.olderFinished) { TaskLineage(taskState) }::kinship,
                    // 从对话页点进卡详情:返回键回到对话页(看板没开着,关掉详情就落回对话页)
                    onOpenTask = model::openTask,
                    covered = !onTop,
                    onConnect = model::connect,
                    topBarActions = {
                        ChatMenuButton(
                            deviceDetail = "${page.pairing.macName ?: "Mac"} · ${chatStatusLabel(linkState, health).detail}",
                            onOpenBoard = model::openBoard,
                            onOpenConversations = model::openConversations,
                            onOpenDevices = model::openStatus,
                            onStartOver = commands::startOver,
                        )
                    },
                )
            }
        }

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

        // 任务看板(从对话页右上角的菜单进):在等的放行卡按任务号对到卡上,回答走放行中心
        is Page.Board ->
            TaskBoardScreen(
                model = tasks,
                macName = page.pairing.macName,
                onBack = onBack,
                onOpenTask = model::openTask,
                pendingApprovals = approvalState.pending,
                onAnswerRequest = { request, decision -> approvals.answer(request.requestId, decision) },
                answeringIds = answering,
                onTop = onTop,
            )

        // 一件任务的卡详情(从看板的卡上进):那张卡挂着的放行也在这里答
        is Page.TaskDetail -> {
            val pending = approvalState.pending.firstOrNull { it.taskId == page.taskId }
            TaskDetailScreen(
                model = tasks,
                taskId = page.taskId,
                onBack = onBack,
                onOpenTask = model::openTask,
                pendingApproval = pending,
                onAnswerApproval =
                pending?.let { request ->
                    { decision: ApprovalDecision -> approvals.answer(request.requestId, decision) }
                },
                answering = pending?.requestId in answering,
                onTop = onTop,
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
