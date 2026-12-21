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
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.service.ApprovalWatchService
import com.gaozimeng.vela.android.ui.ChatScreen
import com.gaozimeng.vela.android.ui.ScanPairScreen
import com.gaozimeng.vela.android.ui.StartScreen
import com.gaozimeng.vela.android.ui.StatusScreen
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
        // 点开通知(冷启动):带着请求编号进来,对话页把那张卡亮出来
        intent?.getStringExtra(ApprovalWatchService.EXTRA_APPROVAL_ID)?.let(model::onApprovalTapped)
        setContent {
            VelaTheme {
                VelaApp(
                    model = model,
                    chat = app.chat,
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

    // 返回键:扫码页与连接状态页都退一层,其余交给系统
    BackHandler(enabled = page is Page.Scan) { model.closeScanner() }
    BackHandler(enabled = page is Page.Status) { model.closeStatus() }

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
                    approvals = approvalState,
                    answeringIds = answering,
                    approvalNotice = approvalNotice,
                    highlightId = highlight,
                    onAnswer = approvals::answer,
                    onDismissApprovalNotice = approvals::dismissNotice,
                )

            is Page.Status ->
                StatusScreen(
                    state = linkState,
                    macName = current.pairing.macName,
                    onScanAgain = model::openScanner,
                    onRetry = model::retry,
                    onUnpair = model::unpair,
                    onBack = model::closeStatus,
                )
        }
    }
}
