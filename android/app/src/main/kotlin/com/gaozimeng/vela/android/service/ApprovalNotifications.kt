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
import com.gaozimeng.vela.android.approvals.hasHiddenChars
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import java.util.concurrent.ConcurrentHashMap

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
    override fun show(request: ApprovalRequest) = post(request, reason = null)

    override fun showUndelivered(request: ApprovalRequest) =
        post(request, context.getString(R.string.notification_approval_undelivered))

    /**
     * 那张卡的通知;[reason] 是上回点了没成的原因,顶在标题上。收起样式与横幅只有一行正文,放的是命令
     * (没有命令放问的话)。「允许」只在整段看得全时给:展开的看得全;Android 12 起不能从按钮再开页面,
     * 还要收起那一行也放得下(更早的版本由 [ApprovalUnlockActivity] 在解着锁时改开 App)。
     * 卡上含前台(once_also_remembers,单独或合卡)的「允许」会记到这场对话,管得比这一次宽:
     * 通知上只有「拒绝」,同意要点开 App 看着问的话选。
     */
    fun post(
        request: ApprovalRequest,
        reason: String?,
    ) {
        val instruction = request.taskInstruction.ifBlank { context.getString(R.string.notification_task_unknown) }
        val asked = askedText(request)
        val shownText =
            listOfNotNull(
                instruction.takeIf { reason != null },
                request.question.trim().withVisibleMarks(),
                request.command.ifBlank { null }?.withVisibleMarks(),
            ).joinToString("\n")
        val hidden = request.hasHiddenChars()
        val whole =
            !hidden &&
                fitsExpanded(context, shownText) &&
                (Build.VERSION.SDK_INT < Build.VERSION_CODES.S || fitsOneLine(context, asked))
        val needsScope = request.onceAlsoRemembers
        val allowable = whole && !needsScope
        val why =
            when {
                hidden -> R.string.notification_approval_hidden
                needsScope -> R.string.notification_approval_open
                else -> R.string.notification_approval_too_long
            }
        val big = if (allowable) shownText else context.getString(why) + "\n" + shownText
        val builder =
            base(request.requestId)
                .setContentTitle(reason ?: instruction)
                .setContentText(asked.withVisibleMarks().lineSequence().first())
                .setStyle(NotificationCompat.BigTextStyle().bigText(big))
                .setCategory(NotificationCompat.CATEGORY_REMINDER)
                // 同一张卡带着原因贴回来,不再响一次
                .setOnlyAlertOnce(reason != null)
                .addAction(action(request, ApprovalDecision.APPROVAL_DECISION_DENY))
        if (allowable) builder.addAction(action(request, ApprovalDecision.APPROVAL_DECISION_ALLOW))
        notify(request.requestId, builder.build())
    }

    /** 这张卡的通知现在还挂着没有(按系统里的算,别的实例发的也在) */
    fun isShowing(requestId: String): Boolean = active().any { it.id == requestId.hashCode() }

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
        if (requestId !in NotificationClaims) cancel(requestId)
    }

    /** 撤系统里现有的每一张卡通知:接收器发的、上一个进程留下的都算 */
    override fun withdrawAll() {
        val manager = NotificationManagerCompat.from(context)
        active().forEach { manager.cancel(TAG, it.id) }
    }

    private fun active() =
        context
            .getSystemService(NotificationManager::class.java)
            .activeNotifications
            .filter { it.tag == TAG }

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
        } catch (e: SecurityException) {
            Log.w(TAG, "通知弹不出(没有权限):${e.javaClass.simpleName}")
        }
    }

    private companion object {
        const val TAG = "VelaApproval"
        const val FLAGS = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    }
}

/** 要放行的那件事本身:有命令看命令,没有看问的话 */
internal fun askedText(request: ApprovalRequest): String = request.command.ifBlank { request.question }.trim()

/** 命令或问的话里有看不见、会打乱顺序的字符 */
internal fun ApprovalRequest.hasHiddenChars(): Boolean = command.hasHiddenChars() || question.hasHiddenChars()

/** 四路通知:要放行的是高优先级;推送(做完了)是普通级别;常驻那条有任务时用低优先级写进度,没任务时最低调 */
internal fun openChannels(context: Context) {
    val manager = context.getSystemService(NotificationManager::class.java)
    listOf(
        Triple(ApprovalWatchService.CHANNEL_APPROVALS, R.string.notification_channel_approvals, NotificationManager.IMPORTANCE_HIGH),
        Triple(ApprovalWatchService.CHANNEL_PUSHES, R.string.notification_channel_pushes, NotificationManager.IMPORTANCE_DEFAULT),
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
