package com.gaozimeng.vela.android.service

import android.app.Notification
import android.content.Context
import android.content.ContextWrapper
import android.content.res.Resources
import android.view.View
import android.widget.FrameLayout
import android.widget.RemoteViews
import android.widget.TextView
import com.gaozimeng.vela.android.proto.ApprovalRequest
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

private const val TAIL = "; rm -rf ~"

/** 给了「允许」的通知,用系统自己的模板画出来,整段(含末尾)都看得见 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [30], qualifiers = "w432dp-h936dp-400dpi")
class NotificationFitTest : ApprovalNotificationRig() {
    private fun Notification.allows() = actions.any { it.title.toString() == "允许" }

    private fun text(
        views: RemoteViews,
        id: String,
    ): TextView {
        val parent = FrameLayout(app)
        parent.addView(views.apply(app, parent))
        val density = app.resources.displayMetrics.density
        val width = View.MeasureSpec.makeMeasureSpec(((432 - 16) * density).toInt(), View.MeasureSpec.EXACTLY)
        val height = View.MeasureSpec.makeMeasureSpec((SHADE_MAX_DP * density).toInt(), View.MeasureSpec.AT_MOST)
        parent.measure(width, height)
        parent.layout(0, 0, parent.measuredWidth, parent.measuredHeight)
        return parent.findViewById(app.resources.getIdentifier(id, "id", "android"))
    }

    private fun TextView.showsAll(): Boolean {
        val last = layout.lineCount - 1
        return layout.getEllipsisCount(last) == 0 &&
            layout.getLineEnd(last) == text.length &&
            layout.getLineBottom(last) <= height - totalPaddingTop - totalPaddingBottom
    }

    private fun post(
        card: ApprovalRequest,
        reason: String?,
    ): Notification {
        manager.cancelAll()
        notifier.post(card, reason)
        return posted().single()
    }

    private fun sweep() {
        var offered = 0
        val instruction = "把这个仓库里所有的改动整理成一个提交再推到远端,顺手清掉临时文件"
        for (unit in listOf("—", "W", "汉", "a ", "x\n", "WWWWWWWW ")) {
            for (count in (1..241 step 8)) {
                for (reason in listOf(null, "没送到:连不上 Mac。可以再点。")) {
                    val card = card("a", "echo " + unit.repeat(count) + TAIL).toBuilder().setTaskInstruction(instruction).build()
                    val notification = post(card, reason)
                    if (!notification.allows()) continue
                    offered++
                    val builder = Notification.Builder.recoverBuilder(app, notification)
                    val big = text(builder.createBigContentView(), "big_text")
                    assertTrue("$unit x $count 末尾看不见", big.showsAll() && big.text.toString().endsWith(TAIL))
                }
            }
        }
        assertTrue("短命令总得给得了放行", offered > 0)
    }

    @Test
    fun atTheUsersFontScale() {
        RuntimeEnvironment.setFontScale(0.91f)
        sweep()
    }

    @Test
    fun atALargeFontScale() {
        RuntimeEnvironment.setFontScale(1.3f)
        sweep()
    }

    @Config(sdk = [35])
    @Test
    fun onAndroid15TheBigAndTheCollapsedTextBothShowAll() {
        sweep()
        val notification = post(card("a", "git push origin develop"), reason = null)
        val collapsed = text(Notification.Builder.recoverBuilder(app, notification).createContentView(), "text")
        assertTrue(notification.allows() && collapsed.showsAll())
    }

    @Test
    fun whenMeasuringBlowsUpThereIsNoAllow() {
        val broken =
            object : ContextWrapper(app as Context) {
                override fun getResources(): Resources = error("量不了")
            }

        assertFalse(fitsExpanded(broken, "ls"))
        assertFalse(fitsOneLine(broken, "ls"))
    }

    private companion object {
        /** 系统给展开通知的高度上限 */
        const val SHADE_MAX_DP = 294
    }
}
