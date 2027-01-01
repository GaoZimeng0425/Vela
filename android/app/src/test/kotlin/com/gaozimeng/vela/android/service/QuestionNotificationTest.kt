package com.gaozimeng.vela.android.service

import android.app.NotificationManager
import androidx.test.core.app.ApplicationProvider
import com.gaozimeng.vela.android.VelaApplication
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.QuestionStream
import com.gaozimeng.vela.android.net.questionOf
import com.gaozimeng.vela.android.proto.AnswerQuestionRequest
import com.gaozimeng.vela.android.questions.QuestionAnswerer
import com.gaozimeng.vela.android.questions.QuestionCenter
import com.gaozimeng.vela.android.questions.QuestionState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class QuestionNotificationTest {
    private class Answerer : QuestionAnswerer {
        override val state = MutableStateFlow(QuestionState())

        override suspend fun answer(request: AnswerQuestionRequest) = QuestionStream.AnswerOutcome.Delivered
    }

    private val app = ApplicationProvider.getApplicationContext<VelaApplication>()
    private val manager = app.getSystemService(NotificationManager::class.java)
    private val scope = CoroutineScope(Dispatchers.Unconfined)
    private val answerer = Answerer()

    @After
    fun tearDown() {
        scope.cancel()
        manager.cancelAll()
    }

    private fun titles() = manager.activeNotifications.map { it.notification.extras.getCharSequence("android.title").toString() }

    /** 后台来了问题弹一张;别处答了(在等的没了),通知自己撤掉 */
    @Test
    fun theNoticeGoesWhenAnsweredElsewhere() {
        val watch =
            QuestionWatch(
                center = QuestionCenter(scope),
                notifier = AndroidQuestionNotifier(app),
                foreground = MutableStateFlow(false),
                streamFactory = { _, _ -> answerer },
            )
        watch.start(scope, GrpcRemoteLink(scope = scope))

        answerer.state.value = QuestionState(pending = questionOf("a"), synced = true)
        assertEquals(listOf("Vela 想问你"), titles())
        answerer.state.value = QuestionState(synced = true)

        assertEquals(emptyList<String>(), titles())
    }
}
