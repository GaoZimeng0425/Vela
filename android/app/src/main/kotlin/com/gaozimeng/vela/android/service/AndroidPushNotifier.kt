package com.gaozimeng.vela.android.service

import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import com.gaozimeng.vela.android.MainActivity
import com.gaozimeng.vela.android.R
import com.gaozimeng.vela.android.proto.Push

/**
 * 推送的系统通知(ADR-0061):一条推送一条通知,tag 固定、号取自推送编号——同一条重发(进程重启后补拿)是静默替换,
 * 不再响一次。标题与正文 Mac 写好随推送来,这里照显示。点开带着那一轮首行的行号进对话页。
 * 渠道「做完了」普通级别:响一声,不悬在顶上(手机需求文档的「安静」原则)。
 */
class AndroidPushNotifier(
    private val context: Context,
) : PushNotifier {
    override fun show(push: Push) {
        openChannels(context)
        val open =
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_PUSH_ROW_ID, push.turnRowId)
        val builder =
            NotificationCompat
                .Builder(context, ApprovalWatchService.CHANNEL_PUSHES)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(push.title)
                .setContentText(push.body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(push.body))
                .setContentIntent(PendingIntent.getActivity(context, push.pushId.hashCode(), open, FLAGS))
                .setCategory(NotificationCompat.CATEGORY_EVENT)
                .setAutoCancel(true)
                // 同一条带着重发(重连补拿)时不再响
                .setOnlyAlertOnce(true)
        val manager = NotificationManagerCompat.from(context)
        // 没给通知权限就只是不弹,服务照常跑
        if (!manager.areNotificationsEnabled()) return
        try {
            manager.notify(TAG, push.pushId.hashCode(), builder.build())
        } catch (e: SecurityException) {
            Log.w(TAG, "推送通知弹不出(没有权限):${e.javaClass.simpleName}")
        }
    }

    override fun withdrawAll() {
        val manager = NotificationManagerCompat.from(context)
        active().forEach { manager.cancel(TAG, it.id) }
    }

    /** 系统里现有的是否挂着某一条(测试用;别的进程留下的也算) */
    fun isShowing(pushId: String): Boolean = active().any { it.id == pushId.hashCode() }

    private fun active() =
        context
            .getSystemService(NotificationManager::class.java)
            .activeNotifications
            .filter { it.tag == TAG }

    private companion object {
        const val TAG = "VelaPush"
        const val FLAGS = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    }
}
