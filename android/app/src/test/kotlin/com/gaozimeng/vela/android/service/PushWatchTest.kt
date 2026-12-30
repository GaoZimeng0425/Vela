package com.gaozimeng.vela.android.service

import com.gaozimeng.vela.android.net.push
import com.gaozimeng.vela.android.proto.Push
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Test

/** 推送怎么弹(ADR-0061):后台时来一条弹一条;重连后整份里补来的不重弹;前台时不弹;记得的编号有上限;听着流直到被取消 */
@OptIn(ExperimentalCoroutinesApi::class)
class PushWatchTest {
    private class FakeNotifier : PushNotifier {
        val shown = mutableListOf<String>()
        var withdrawnAll = 0

        override fun show(push: Push) {
            shown += push.pushId
        }

        override fun withdrawAll() {
            withdrawnAll += 1
        }
    }

    /** 后台来一条弹一条;同一个编号再来(重连补拿)不重弹 */
    @Test
    fun backgroundShowsOncePerPushId() {
        val notifier = FakeNotifier()
        val watch = PushWatch(MutableStateFlow(false), notifier)

        watch.receive(push("a"))
        watch.receive(push("b"))
        watch.receive(push("a"))
        watch.receive(push("c"))

        assertEquals(listOf("a", "b", "c"), notifier.shown)
    }

    /** App 在前台:那一轮已经在眼前,不弹;之后退到后台,同一条也不再弹 */
    @Test
    fun foregroundShowsNothing() {
        val foreground = MutableStateFlow(true)
        val notifier = FakeNotifier()
        val watch = PushWatch(foreground, notifier)

        watch.receive(push("a"))
        foreground.value = false
        watch.receive(push("a"))

        assertEquals(emptyList<String>(), notifier.shown)
    }

    /** 记得的编号有上限:翻掉的很早的编号再来会再弹(进程里收到的推送不多,够用);收摊后清空 */
    @Test
    fun seenIdsAreBoundedAndForgottenOnStop() {
        val notifier = FakeNotifier()
        val watch = PushWatch(MutableStateFlow(false), notifier, seenLimit = 2)

        watch.receive(push("a"))
        watch.receive(push("b"))
        watch.receive(push("c"))
        watch.receive(push("a")) // a 已经翻出记得的范围
        assertEquals(listOf("a", "b", "c", "a"), notifier.shown)

        watch.forget()
        watch.receive(push("c"))
        assertEquals(listOf("a", "b", "c", "a", "c"), notifier.shown)
    }

    /** 听着推送流:流上来的都当收到的;作用域取消后就不再听 */
    @Test
    fun listensToTheStreamUntilCancelled() =
        runTest {
            val pushes = MutableSharedFlow<Push>(extraBufferCapacity = 64)
            val notifier = FakeNotifier()
            val job = PushWatch(MutableStateFlow(false), notifier).start(this, pushes)
            advanceUntilIdle() // 听上了

            pushes.tryEmit(push("a"))
            advanceUntilIdle()
            job.cancelAndJoin()
            pushes.tryEmit(push("b"))
            advanceUntilIdle()

            assertEquals(listOf("a"), notifier.shown)
        }
}
