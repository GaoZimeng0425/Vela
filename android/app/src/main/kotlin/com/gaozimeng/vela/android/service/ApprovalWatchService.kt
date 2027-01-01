package com.gaozimeng.vela.android.service

import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import androidx.core.app.ServiceCompat
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.PushStream
import com.gaozimeng.vela.android.net.QuestionStream
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.net.defaultNetworkChanges
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.combine

/**
 * 放行的前台服务(ADR-0036 第 3.8 节):配对过就起着,解除配对或点了「断开」才停,常驻一条到 Mac 的连接与放行流。
 * 服务只是壳:逻辑都在 [ApprovalWatch](不依赖 Android 框架,好做 JVM 单元测试)。
 *
 * 前台类型用 `remoteMessaging`:设备之间传消息的连续性,没有时限(`dataSync` 在 Android 15 上
 * 只有 6 小时,不适合常驻)。后台起来的进程 startForeground 会被系统拒,拒了就先收着,
 * 等 App 回前台由 [VelaApplication.pulseApprovals] 再起一次。
 *
 * 通知权限(Android 13 起)在配对完成后的对话页请求一次;不给就只是不弹通知,服务照常跑。
 */
class ApprovalWatchService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var watch: ApprovalWatch? = null

    override fun onCreate() {
        super.onCreate()
        val app = application as VelaApplication
        openChannels(this)
        watch =
            ApprovalWatch(
                scope = scope,
                store = app.pairingStore,
                center = app.approvals,
                notifier = AndroidApprovalsNotifier(this),
                foreground = app.foreground,
                linkFactory = { watchScope ->
                    GrpcRemoteLink(
                        scope = watchScope,
                        onAddressProven = app.pairingStore::rememberHost,
                        networkChanges = defaultNetworkChanges(app),
                    )
                },
                streamFactory = { watchScope, link -> ApprovalStream(scope = watchScope, link = link) },
                progressFactory = { watchScope, link -> taskProgress(watchScope, link) },
                // 推送(ADR-0061):同一条连接上多挂一条推送流,来了且 App 在后台就弹系统通知
                pushFactory = { watchScope, link -> PushStream(scope = watchScope, link = link) },
                pushNotifier = AndroidPushNotifier(this),
                questionWatch =
                QuestionWatch(
                    center = app.questions,
                    notifier = AndroidQuestionNotifier(this),
                    foreground = app.foreground,
                    streamFactory = { watchScope, link -> QuestionStream(scope = watchScope, link = link) },
                ),
            )
        startAsForeground()
        watch?.start()
        Log.i(TAG, "放行服务起了")
    }

    override fun onDestroy() {
        watch?.stop()
        scope.cancel()
        Log.i(TAG, "放行服务停了")
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    /** 同一条连接上再开任务流,流不在(连不上)时按没任务说 */
    private fun taskProgress(
        watchScope: CoroutineScope,
        link: RemoteLink,
    ): Flow<WatcherProgress?> {
        val tasks = TaskStream(scope = watchScope, link = link)
        val approvals = (application as VelaApplication).approvals
        val line = WatcherLine()
        return combine(tasks.tasks, tasks.health, approvals.state, approvals.committed) { state, health, cards, committed ->
            if (health == TaskStream.Health.Live) line.of(state, cards.pending, committed) else null
        }.paced(PROGRESS_INTERVAL_MS)
    }

    private fun startAsForeground() {
        val notification = watcherNotification(this, progress = null)
        try {
            ServiceCompat.startForeground(this, WATCHER_NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING)
        } catch (e: Exception) {
            Log.w(TAG, "前台服务没起来(后台启动限制?):${e.javaClass.simpleName}")
            stopSelf()
        }
    }

    companion object {
        /** 点通知直达那张卡时带在 intent 里的请求编号 */
        const val EXTRA_APPROVAL_ID = "vela.approval.request_id"

        /** 点提问通知进来时带在 intent 里的请求编号 */
        const val EXTRA_QUESTION_ID = "vela.question.request_id"

        /** 点开推送(做完了)的通知时带在 intent 里的那一轮首行行号(long;0 = 不知道是哪一轮,只进对话页) */
        const val EXTRA_PUSH_ROW_ID = "vela.push.turn_row_id"

        const val CHANNEL_APPROVALS = "approvals"
        const val CHANNEL_WATCHER = "watcher"
        const val CHANNEL_PROGRESS = "progress"

        /** 推送(做完了)的通知走这一路(ADR-0061) */
        const val CHANNEL_PUSHES = "pushes"

        const val WATCHER_NOTIFICATION_ID = 1

        private const val TAG = "VelaApproval"
        private const val PROGRESS_INTERVAL_MS = 1_000L
    }
}
