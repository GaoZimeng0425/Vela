package com.gaozimeng.vela.android.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.gaozimeng.vela.android.MainActivity
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 正从通知上答、或刚答完正摆着结果的那些编号(进程级):这时卡从流上撤下,通知不跟着撤,
 * 结果那一句自己到点收走。
 */
internal object NotificationClaims {
    private val ids: MutableSet<String> = ConcurrentHashMap.newKeySet()

    /** false = 这张已经在答 */
    fun claim(id: String) = ids.add(id)

    fun release(id: String) {
        ids.remove(id)
    }

    operator fun contains(id: String) = id in ids

    /** 测试之间清空 */
    fun clear() = ids.clear()
}

/** 系统通知的实现:一张卡一条通知,tag 用请求编号;点开带着编号进对话页,两粒按钮就地答 */
class AndroidApprovalsNotifier(
    private val context: Context,
) : ApprovalsNotifier {
    private val shown = CopyOnWriteArrayList<String>()

    override fun show(request: ApprovalRequest) = post(request, reason = null)

    override fun showUndelivered(request: ApprovalRequest) =
        post(request, context.getString(R.string.notification_approval_undelivered))

    /** 那张卡的通知;[reason] 是上回点了没成的原因,写在最前面 */
    fun post(
        request: ApprovalRequest,
        reason: String?,
    ) {
        val question = request.question.trim()
        val whole = fitsNotification(request)
        val big =
            listOfNotNull(
                reason,
                context.getString(R.string.notification_approval_too_long).takeUnless { whole },
                question,
                request.command.ifBlank { null },
            ).joinToString("\n")
        val builder =
            base(request.requestId)
                .setContentTitle(request.taskInstruction.ifBlank { context.getString(R.string.notification_task_unknown) })
                .setContentText(reason ?: question.lineSequence().first())
                .setStyle(NotificationCompat.BigTextStyle().bigText(big))
                .setCategory(NotificationCompat.CATEGORY_REMINDER)
                .addAction(action(request, ApprovalDecision.APPROVAL_DECISION_DENY))
        // 显示不全的命令不让在通知上放行
        if (whole) builder.addAction(action(request, ApprovalDecision.APPROVAL_DECISION_ALLOW))
        notify(request.requestId, builder.build())
    }

    /** 通知换成一句结果,没有按钮;[timeoutMs] 到了系统自己收走,0 = 留着 */
    fun result(
        requestId: String,
        text: String,
        timeoutMs: Long = 0,
    ) {
        val builder =
            base(requestId)
                .setContentTitle(context.getString(R.string.app_name))
                .setContentText(text)
                .setStyle(NotificationCompat.BigTextStyle().bigText(text))
                .setOnlyAlertOnce(true)
                .setSilent(true)
        if (timeoutMs > 0) builder.setTimeoutAfter(timeoutMs)
        notify(requestId, builder.build())
    }

    override fun withdraw(requestId: String) {
        shown -= requestId
        if (requestId !in NotificationClaims) cancel(requestId)
    }

    override fun withdrawAll() {
        shown.forEach(::cancel)
        shown.clear()
    }

    override fun progress(progress: WatcherProgress?) = postWatcher(context, progress)

    private fun cancel(requestId: String) = NotificationManagerCompat.from(context).cancel(TAG, requestId.hashCode())

    private fun base(requestId: String): NotificationCompat.Builder {
        openChannels(context)
        val open =
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_APPROVAL_ID, requestId)
        return NotificationCompat
            .Builder(context, ApprovalWatchService.CHANNEL_APPROVALS)
            .setSmallIcon(R.drawable.ic_notification)
            .setContentIntent(PendingIntent.getActivity(context, requestId.hashCode(), open, FLAGS))
            .setAutoCancel(true)
    }

    /**
     * 一粒按钮。放行要先解一次锁:Android 12 起交给系统(setAuthenticationRequired),
     * 之前的版本经 [ApprovalUnlockActivity] 让系统解锁。拒绝直接到接收器。
     */
    private fun action(
        request: ApprovalRequest,
        decision: ApprovalDecision,
    ): NotificationCompat.Action {
        val allow = decision == ApprovalDecision.APPROVAL_DECISION_ALLOW
        val uri = ApprovalAction(decision, request.requestId, fingerprintOf(request)).toUri()
        val pending =
            if (allow && Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
                val intent =
                    Intent(context, ApprovalUnlockActivity::class.java)
                        .setData(uri)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
                PendingIntent.getActivity(context, 0, intent, FLAGS)
            } else {
                PendingIntent.getBroadcast(context, 0, Intent(context, ApprovalActionReceiver::class.java).setData(uri), FLAGS)
            }
        val label = if (allow) R.string.notification_approval_allow else R.string.notification_approval_deny
        return NotificationCompat.Action
            .Builder(0, context.getString(label), pending)
            .setAuthenticationRequired(allow)
            .build()
    }

    private fun notify(
        requestId: String,
        notification: Notification,
    ) {
        val manager = NotificationManagerCompat.from(context)
        // 没给通知权限就只是不弹,服务照常跑
        if (!manager.areNotificationsEnabled()) return
        try {
            manager.notify(TAG, requestId.hashCode(), notification)
            if (requestId !in shown) shown += requestId
        } catch (e: SecurityException) {
            Log.w(TAG, "通知弹不出(没有权限):${e.javaClass.simpleName}")
        }
    }

    private companion object {
        const val TAG = "VelaApproval"
        const val FLAGS = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    }
}

/**
 * 通知展开后能不能把问的话与命令整段显示出来:系统最多露十来行,超了就截。
 * 按半角宽估行数(汉字算两格),宁可估多。
 */
internal fun fitsNotification(request: ApprovalRequest): Boolean {
    val lines = "${request.question.trim()}\n${request.command}".trimEnd().split('\n')
    val rows = lines.sumOf { line -> (line.sumOf { if (it.code >= WIDE_FROM) 2L else 1L } / ROW_WIDTH + 1).toInt() }
    return rows <= MAX_ROWS
}

private const val WIDE_FROM = 0x2E80
private const val ROW_WIDTH = 36
private const val MAX_ROWS = 8

/** 三路通知:要放行的是高优先级;常驻那条有任务时用低优先级写进度,没任务时最低调 */
internal fun openChannels(context: Context) {
    val manager = context.getSystemService(NotificationManager::class.java)
    listOf(
        Triple(ApprovalWatchService.CHANNEL_APPROVALS, R.string.notification_channel_approvals, NotificationManager.IMPORTANCE_HIGH),
        Triple(ApprovalWatchService.CHANNEL_PROGRESS, R.string.notification_channel_progress, NotificationManager.IMPORTANCE_LOW),
        Triple(ApprovalWatchService.CHANNEL_WATCHER, R.string.notification_channel_watcher, NotificationManager.IMPORTANCE_MIN),
    ).forEach { (id, name, importance) ->
        manager.createNotificationChannel(NotificationChannel(id, context.getString(name), importance))
    }
}

/** 常驻那一条:有任务在跑写进度,没有就安静地说一句 */
internal fun watcherNotification(
    context: Context,
    progress: WatcherProgress?,
): Notification {
    openChannels(context)
    val open =
        PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
    val channel = if (progress == null) ApprovalWatchService.CHANNEL_WATCHER else ApprovalWatchService.CHANNEL_PROGRESS
    return NotificationCompat
        .Builder(context, channel)
        .setSmallIcon(R.drawable.ic_notification)
        .setContentTitle(progress?.title ?: context.getString(R.string.app_name))
        .setContentText(progress?.text ?: context.getString(R.string.notification_watcher_text))
        .setContentIntent(open)
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setSilent(true)
        .build()
}

private fun postWatcher(
    context: Context,
    progress: WatcherProgress?,
) {
    val manager = NotificationManagerCompat.from(context)
    if (!manager.areNotificationsEnabled()) return
    try {
        manager.notify(ApprovalWatchService.WATCHER_NOTIFICATION_ID, watcherNotification(context, progress))
    } catch (e: SecurityException) {
        Log.w("VelaApproval", "常驻通知更新不了(没有权限):${e.javaClass.simpleName}")
    }
}
