package com.gaozimeng.vela.android.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.app.ServiceCompat
import com.gaozimeng.vela.android.MainActivity
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.defaultNetworkChanges
import com.gaozimeng.vela.android.proto.ApprovalRequest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import java.util.concurrent.CopyOnWriteArrayList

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
        openChannels()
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

    /** 两路通知:要放行的卡是高优先级(等你放行是全应用两件能打断人的事之一),常驻那条最低调 */
    private fun openChannels() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_APPROVALS, getString(R.string.notification_channel_approvals), NotificationManager.IMPORTANCE_HIGH),
        )
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_WATCHER, getString(R.string.notification_channel_watcher), NotificationManager.IMPORTANCE_MIN),
        )
    }

    private fun startAsForeground() {
        val notification =
            NotificationCompat.Builder(this, CHANNEL_WATCHER)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(getString(R.string.app_name))
                .setContentText(getString(R.string.notification_watcher_text))
                .setOngoing(true)
                .build()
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

        const val CHANNEL_APPROVALS = "approvals"
        const val CHANNEL_WATCHER = "watcher"

        const val WATCHER_NOTIFICATION_ID = 1

        private const val TAG = "VelaApproval"
    }
}

/** 系统通知的实现:一张卡一条通知,tag 用请求编号,点开带着编号进对话页 */
class AndroidApprovalsNotifier(
    private val context: Context,
) : ApprovalsNotifier {
    private val shown = CopyOnWriteArrayList<String>()

    override fun show(request: ApprovalRequest) {
        val manager = NotificationManagerCompat.from(context)
        // 没给通知权限就只是不弹,服务照常跑
        if (!manager.areNotificationsEnabled()) return
        val instruction = request.taskInstruction.ifBlank { context.getString(R.string.notification_task_unknown) }
        val questionFirstLine = request.question.lineSequence().firstOrNull { it.isNotBlank() }?.trim().orEmpty()
        val openHint = context.getString(R.string.notification_approvals_open)
        val intent =
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_APPROVAL_ID, request.requestId)
        val pendingIntent =
            PendingIntent.getActivity(
                context,
                request.requestId.hashCode(),
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        val notification: Notification =
            NotificationCompat.Builder(context, ApprovalWatchService.CHANNEL_APPROVALS)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(instruction)
                .setContentText(questionFirstLine.ifBlank { openHint })
                .setStyle(NotificationCompat.BigTextStyle().bigText("$questionFirstLine\n$openHint"))
                .setContentIntent(pendingIntent)
                .setCategory(NotificationCompat.CATEGORY_REMINDER)
                .setAutoCancel(true)
                .build()
        try {
            manager.notify(TAG, request.requestId.hashCode(), notification)
            shown += request.requestId
        } catch (e: SecurityException) {
            Log.w(TAG, "通知弹不出(没有权限):${e.javaClass.simpleName}")
        }
    }

    override fun withdraw(requestId: String) {
        NotificationManagerCompat.from(context).cancel(TAG, requestId.hashCode())
        shown -= requestId
    }

    override fun withdrawAll() {
        shown.forEach { NotificationManagerCompat.from(context).cancel(TAG, it.hashCode()) }
        shown.clear()
    }

    private companion object {
        const val TAG = "VelaApproval"
    }
}
