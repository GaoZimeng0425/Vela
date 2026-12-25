package com.gaozimeng.vela.android

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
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
import com.gaozimeng.vela.android.ui.ChatScreen
import com.gaozimeng.vela.android.ui.ScanPairScreen
import com.gaozimeng.vela.android.ui.StartScreen
import com.gaozimeng.vela.android.ui.StatusScreen
import com.gaozimeng.vela.android.ui.TaskBoardScreen
import com.gaozimeng.vela.android.ui.TaskDetailScreen
import com.gaozimeng.vela.android.ui.theme.VelaColors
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

/** 根:按页切换,并跟着前后台开关连接 */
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
    val notice by model.notice.collectAsStateWithLifecycle()
    val linkState by model.linkState.collectAsStateWithLifecycle()
    val highlight by model.highlight.collectAsStateWithLifecycle()
    val approvalState by approvals.state.collectAsStateWithLifecycle()
    val answering by approvals.answering.collectAsStateWithLifecycle()
    val approvalNotice by approvals.notice.collectAsStateWithLifecycle()
    // 对话列表里的任务卡按任务号到这里取(与看板同一份数据):没结束的、最近结束的、翻出来的更早的
    val taskState by tasks.tasks.collectAsStateWithLifecycle()
    val lifecycleOwner = LocalLifecycleOwner.current

    // 回到前台就连(顺带补一次放行服务),退到后台就不占连接。放在组合里而不是 Activity 里:以后接别的入口时这里不用动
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

    // 配对完成后的对话页:请求一次通知权限(Android 13 起)
    LaunchedEffect(page is Page.Chat) {
        if (page is Page.Chat) onChatPage()
    }

    // 返回键:扫码页、连接状态页、看板与卡详情各退一层,其余交给系统
    BackHandler(enabled = page is Page.Scan) { model.closeScanner() }
    BackHandler(enabled = page is Page.Status) { model.closeStatus() }
    BackHandler(enabled = page is Page.TaskDetail) { model.closeTask() }
    BackHandler(enabled = page is Page.Board) { model.closeBoard() }

    Box(
        Modifier
            .fillMaxSize()
            .background(VelaColors.backdrop),
    ) {
        when (val current = page) {
            Page.Loading -> Unit
            Page.Start -> StartScreen(onScan = model::openScanner)
            Page.Scan -> ScanPairScreen(notice = notice, onBack = model::closeScanner, onPairCode = model::onPairCode)
            is Page.Chat ->
                ChatScreen(
                    chat = chat,
                    linkState = linkState,
                    macName = current.pairing.macName,
                    onOpenStatus = model::openStatus,
                    onOpenBoard = model::openBoard,
                    commands = commands,
                    approvals = approvalState,
                    answeringIds = answering,
                    approvalNotice = approvalNotice,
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
                )

            is Page.Status ->
                StatusScreen(
                    state = linkState,
                    macName = current.pairing.macName,
                    onScanAgain = model::openScanner,
                    onRetry = model::retry,
                    onUnpair = model::unpair,
                    onBack = model::closeStatus,
                    onDisconnect = model::disconnect,
                    onConnect = model::connect,
                    hosts = current.pairing.hosts,
                )

            // 任务看板(从对话页顶栏进):在等的放行卡按任务号对到卡上,回答走放行中心
            is Page.Board ->
                TaskBoardScreen(
                    model = tasks,
                    macName = current.pairing.macName,
                    onBack = model::closeBoard,
                    onOpenTask = model::openTask,
                    pendingApprovals = approvalState.pending,
                    onAnswerRequest = { request, decision -> approvals.answer(request.requestId, decision) },
                )

            // 一件任务的卡详情(从看板的卡上进):那张卡挂着的放行也在这里答
            is Page.TaskDetail -> {
                val pending = approvalState.pending.firstOrNull { it.taskId == current.taskId }
                TaskDetailScreen(
                    model = tasks,
                    taskId = current.taskId,
                    onBack = model::closeTask,
                    onOpenTask = model::openTask,
                    pendingApproval = pending,
                    onAnswerApproval =
                    pending?.let { request ->
                        { decision: ApprovalDecision -> approvals.answer(request.requestId, decision) }
                    },
                )
            }
        }
    }
}
