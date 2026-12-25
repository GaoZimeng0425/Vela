package com.gaozimeng.vela.android

import android.content.Intent
import android.os.Looper
import androidx.lifecycle.ViewModelProvider
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.service.ApprovalWatchService
import com.gaozimeng.vela.android.ui.nav.VelaAppFixture
import com.gaozimeng.vela.android.ui.nav.request
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import java.time.Duration

@RunWith(RobolectricTestRunner::class)
class MainActivityTest {
    /** 点通知进来的那个编号只算一次:转个屏页面重建,不能又当成刚点了通知、把人从看板带回对话页 */
    /** 切后台、锁屏:扣着撤回的放行立刻发;转个屏不算离开 */
    @Test
    fun leavingTheAppSendsWhatWasStillUndoable() {
        val approvals = (RuntimeEnvironment.getApplication() as VelaApplication).approvals
        val answerer = VelaAppFixture.FakeAnswerer()
        answerer.state.value = ApprovalState(pending = listOf(request("r1")))
        approvals.attach(answerer)
        val controller = Robolectric.buildActivity(MainActivity::class.java).setup()
        approvals.answer("r1", ApprovalDecision.APPROVAL_DECISION_ALLOW)

        controller.recreate()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(emptyList<Any>(), answerer.answers)

        controller.pause().stop()
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("r1" to ApprovalDecision.APPROVAL_DECISION_ALLOW), answerer.answers)
    }

    @Test
    fun rotatingDoesNotOpenTheNotificationAgain() {
        val tapped =
            Intent(RuntimeEnvironment.getApplication(), MainActivity::class.java)
                .putExtra(ApprovalWatchService.EXTRA_APPROVAL_ID, "req-1")
        val controller = Robolectric.buildActivity(MainActivity::class.java, tapped).setup()
        val model = ViewModelProvider(controller.get())[AppViewModel::class.java]
        assertEquals("req-1", model.highlight.value)
        // 亮过了,收了
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(10))
        assertNull(model.highlight.value)

        controller.recreate()

        assertSame("还是同一个视图模型", model, ViewModelProvider(controller.get())[AppViewModel::class.java])
        assertNull(model.highlight.value)
    }
}
