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
import com.gaozimeng.vela.android.approvals.withVisibleMarks
import com.gaozimeng.vela.android.proto.Question

/**
 * 提问的系统通知:走放行那一路渠道(响铃、震动、锁屏上露什么都跟它一样),点开带着编号进对话页。
 * 没有按钮:长选项会截断,容易点错(ADR-0070 第 12 条)。
 */
class AndroidQuestionNotifier(
    private val context: Context,
) : QuestionNotifier {
    override fun show(question: Question) {
        openChannels(context)
        val asked = question.question.trim().withVisibleMarks()
        val open =
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                .putExtra(ApprovalWatchService.EXTRA_QUESTION_ID, question.requestId)
        val notification =
            NotificationCompat
                .Builder(context, ApprovalWatchService.CHANNEL_APPROVALS)
                .setSmallIcon(R.drawable.ic_notification)
                .setContentTitle(context.getString(R.string.notification_question_title))
                .setContentText(asked)
                .setStyle(NotificationCompat.BigTextStyle().bigText(asked))
                .setCategory(NotificationCompat.CATEGORY_REMINDER)
                .setContentIntent(
                    PendingIntent.getActivity(
                        context,
                        question.requestId.hashCode(),
                        open,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                    ),
                ).setAutoCancel(true)
                // 断线时收不到收场:过了等的时限自己收(按时长算,两台机器的钟不一定对得上)
                .setTimeoutAfter((question.deadlineMs - question.createdAtMs).coerceAtLeast(MIN_SHOWN_MS))
                .build()
        val manager = NotificationManagerCompat.from(context)
        // 没给通知权限就只是不弹
        if (!manager.areNotificationsEnabled()) return
        try {
            manager.notify(TAG, question.requestId.hashCode(), notification)
        } catch (e: SecurityException) {
            Log.w(TAG, "通知弹不出(没有权限):${e.javaClass.simpleName}")
        }
    }

    override fun keepOnly(requestId: String?) {
        val manager = NotificationManagerCompat.from(context)
        context
            .getSystemService(NotificationManager::class.java)
            .activeNotifications
            .filter { it.tag == TAG && it.id != requestId?.hashCode() }
            .forEach { manager.cancel(TAG, it.id) }
    }

    private companion object {
        const val TAG = "VelaQuestion"

        /** 时限写得再短,通知也至少留一分钟 */
        const val MIN_SHOWN_MS = 60_000L
    }
}
