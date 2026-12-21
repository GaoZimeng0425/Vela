package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.GetTaskReply
import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.StepDetailReply
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskEvent
import com.gaozimeng.vela.android.proto.TaskStep
import io.grpc.Server
import io.grpc.Status
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import io.grpc.stub.StreamObserver
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * 任务流的走向,对着进程内的假 Mac 钉住:共用连接上的一条 Watch 服务端流,断了按退避重开;
 * 翻页、取整份、停止、取一步全文四个一元调用同一条连接;游标过期重开任务流、用新游标接着翻。
 * 时间参数都调小(首条闸门 300 毫秒、退避 50 毫秒起),其余逻辑与真机上一样。
 * 带时序的测试连跑三遍都过才算数。
 */
class TaskStreamTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakeTaskMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink

    @Before
    fun startTheMac() {
        server =
            InProcessServerBuilder
                .forName(live)
                .addService(mac)
                .addService(FakeMeta())
                .build()
                .start()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    }

    @After
    fun stopEverything() {
        scope.cancel()
        server.shutdownNow()
        server.awaitTermination(5, TimeUnit.SECONDS)
    }

    /** 连接换小时间参数;主机名 `live` 连到假 Mac */
    private fun startLink() {
        link =
            GrpcRemoteLink(
                scope = scope,
                dial = { host, _ ->
                    InProcessChannelBuilder.forName(if (host == "live") live else "nothing-at-$host").build()
                },
                switchAfterMs = 300,
                probeEveryMs = 150,
                retryBackoffMs = 50,
                maxBackoffMs = 100,
            )
        link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
    }

    /** 流换小时间参数:首条闸门 300 毫秒、退避 50 毫秒起、一元调用截止 300 毫秒 */
    private fun stream(
        firstEventTimeoutMs: Long = 300,
        reopenBackoffMs: Long = 50,
        maxReopenBackoffMs: Long = 100,
        callTimeoutMs: Long = 300,
    ) = TaskStream(
        scope = scope,
        link = link,
        firstEventTimeoutMs = firstEventTimeoutMs,
        reopenBackoffMs = reopenBackoffMs,
        maxReopenBackoffMs = maxReopenBackoffMs,
        callTimeoutMs = callTimeoutMs,
    )

    /** 连上并等到会话(任务流跟着会话走) */
    private suspend fun awaitSession(): RemoteSession =
        withTimeout(5_000) { link.session.filterNotNull().first() }

    /** 客户端断开或服务端停机:UNAVAILABLE(stream_cancelled) */
    private fun cancelStream(observer: StreamObserver<TaskEvent>) {
        observer.onError(Status.UNAVAILABLE.withDescription("stream_cancelled: 流断了").asRuntimeException())
    }

    /** 首条整份,之后一张卡有变就推那张卡的整份、逐条收进状态 */
    @Test
    fun snapshotThenUpdatesArriveInOrder() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1", worker = "worker-a")))
                observer.onNext(updatedEvent(taskCard("t2", version = 1, column = TaskColumn.TASK_COLUMN_DISPATCHED, label = "已派")))
                observer.onNext(updatedEvent(taskCard("t1", version = 2, worker = "worker-b")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.tasks.value.cards.size == 2 && stream.tasks.value.cards.first().worker == "worker-b" }

            assertEquals(listOf("t1", "t2"), stream.tasks.value.cards.map { it.taskId })
            assertEquals("worker-b", stream.tasks.value.cards.first().worker)
            assertEquals(TaskStream.Health.Live, stream.health.value)
        }

    /** 流上的 updated 也只收 version 更大的(重复或过时的丢掉) */
    @Test
    fun anUpdatedCardWithAnOlderVersionIsIgnored() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1", version = 5, worker = "新的人")))
                observer.onNext(updatedEvent(taskCard("t1", version = 5, worker = "一样大")))
                observer.onNext(updatedEvent(taskCard("t1", version = 4, worker = "更旧")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()

            awaitUntil { stream.tasks.value.cards.isNotEmpty() }
            delay(200)

            assertEquals("过时的两条都丢掉", "新的人", stream.tasks.value.cards.single().worker)
        }

    /** 客户端断开或服务端停机:退避之后重开,重新拿首条整份(整份替换,不与旧的合并) */
    @Test
    fun aDroppedStreamReopensAfterBackingOff() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                cancelStream(observer)
            }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1"), taskCard("t2")))
                mac.held += observer
            }
            startLink()
            val stream = stream(reopenBackoffMs = 50, maxReopenBackoffMs = 100)
            awaitSession()

            awaitUntil { stream.tasks.value.cards.size == 2 }

            assertTrue("重开要走退避,不是立刻", mac.watches.get() >= 2)
        }

    /** 退避在等的时候不开第二条流 */
    @Test
    fun aDroppedStreamWaitsTheBackoffBeforeReopening() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                cancelStream(observer)
            }
            startLink()
            // 退避 10 秒、封顶 20 秒:测试窗口里不该有第二条流
            val stream = stream(reopenBackoffMs = 10_000, maxReopenBackoffMs = 20_000)
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }

            delay(800)

            assertEquals("退避之中不开流", 1, mac.watches.get())
        }

    /** 15 秒(测试里 300 毫秒)没等到首条:取消这条流,按断开退避重开 */
    @Test
    fun aStreamWithoutAFirstEventTimesOutAndRetries() =
        runBlocking {
            mac.scripts += { observer -> mac.held += observer }
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1", instruction = "这次到了")))
                mac.held += observer
            }
            startLink()
            val stream = stream(firstEventTimeoutMs = 300)
            awaitSession()

            awaitUntil { stream.tasks.value.cards.size == 1 }

            assertTrue("闸门超时之后重开过", mac.watches.get() >= 2)
            assertEquals(TaskStream.Health.Live, stream.health.value)
        }

    /** 会话没了(退到后台、换地址):流收尾,不重开 */
    @Test
    fun losingTheSessionEndsTheStreamWithoutReopening() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.size == 1 }

            link.stop()

            assertEquals(
                TaskStream.Health.Offline,
                stream.awaitHealth(timeoutMs = 30_000) { it == TaskStream.Health.Offline },
            )
            val watchesAtLoss = mac.watches.get()
            delay(400)
            assertEquals("会话没了不再开流", watchesAtLoss, mac.watches.get())
        }

    /** TaskService 整个没注册(Mac 太旧):不重开,报给界面 */
    @Test
    fun anOldMacStopsTheStreamWithoutReopening() =
        runBlocking {
            mac.watchMode = FakeTaskMac.WatchMode.Unimplemented
            startLink()
            val stream = stream(reopenBackoffMs = 50)

            assertEquals(
                TaskStream.Health.MacTooOld,
                stream.awaitHealth { it == TaskStream.Health.MacTooOld },
            )

            val watchesAtOld = mac.watches.get()
            delay(400)
            assertEquals("Mac 太旧不再重开", watchesAtOld, mac.watches.get())
        }

    /** 翻一页已结束的卡:手里那份的游标原样交回,更早的一批收进状态 */
    @Test
    fun aPageLoadsOlderCards() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(
                    snapshotEvent(
                        taskCard("t1", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"),
                        moreFinished = true,
                        nextCursor = "c-1",
                    ),
                )
                mac.held += observer
            }
            mac.pageReply =
                ListFinishedTasksReply
                    .newBuilder()
                    .addCards(taskCard("t0", column = TaskColumn.TASK_COLUMN_FAILED, label = "失败"))
                    .setMore(true)
                    .setNextCursor("c-2")
                    .build()
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }

            val outcome = stream.listFinished()

            assertEquals(TaskStream.PageOutcome.Loaded, outcome)
            assertEquals("游标原样交回", "c-1", mac.pageRequests.single().cursor)
            assertEquals(50, mac.pageRequests.single().limit)
            assertEquals(listOf("t0"), stream.tasks.value.olderFinished.map { it.taskId })
            assertEquals(true, stream.tasks.value.olderMore)
            assertEquals("游标换成回复里的", "c-2", stream.tasks.value.finishedCursor)
        }

    /** 游标认不得(Vela 重启后):重开任务流、用新首条的游标接着翻 */
    @Test
    fun anExpiredPageCursorReopensTheStreamAndRetriesWithTheFreshCursor() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(
                    snapshotEvent(taskCard("t1"), moreFinished = true, nextCursor = "c-1"),
                )
                mac.held += observer
            }
            mac.scripts += { observer ->
                observer.onNext(
                    snapshotEvent(taskCard("t1"), taskCard("t2"), moreFinished = true, nextCursor = "c-2"),
                )
                mac.held += observer
            }
            mac.pageAnswer = FakeTaskMac.PageAnswer.ExpireOnce
            mac.pageReply =
                ListFinishedTasksReply
                    .newBuilder()
                    .addCards(taskCard("t0", column = TaskColumn.TASK_COLUMN_STOPPED, label = "已停止"))
                    .setMore(false)
                    .build()
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.size == 1 }

            val outcome = stream.listFinished()

            assertEquals(TaskStream.PageOutcome.Loaded, outcome)
            assertEquals("第一回带的是旧游标", "c-1", mac.pageRequests[0].cursor)
            assertEquals("重开后带新首条给的游标", "c-2", mac.pageRequests[1].cursor)
            assertEquals("任务流重开过", 2, mac.watches.get())
            assertEquals(listOf("t0"), stream.tasks.value.olderFinished.map { it.taskId })
        }

    /** 翻页一直收不下(超时重试一次也不成):报失败 */
    @Test
    fun aPageThatKeepsFailingIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1"), moreFinished = true, nextCursor = "c-1"))
                mac.held += observer
            }
            mac.pageAnswer = FakeTaskMac.PageAnswer.Unavailable
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }

            val outcome = stream.listFinished()

            assertEquals(TaskStream.PageOutcome.Failed, outcome)
            assertEquals("最多重试一次", 2, mac.pageRequests.size)
        }

    /** 停止失败:用同一个调用重试一次 */
    @Test
    fun aFailedStopIsRetriedOnce() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }
            mac.stopAnswer = FakeTaskMac.StopAnswer.FailOnce

            val outcome = stream.stopTask("t1")

            assertEquals(TaskStream.StopOutcome.Stopped, outcome)
            assertEquals(2, mac.stopTasks.get())
        }

    /** 一直停不成:报失败 */
    @Test
    fun aStopThatKeepsFailingIsReported() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }
            mac.stopAnswer = FakeTaskMac.StopAnswer.FailAlways

            val outcome = stream.stopTask("t1")

            assertEquals(TaskStream.StopOutcome.Failed, outcome)
            assertEquals("重试一次为止", 2, mac.stopTasks.get())
        }

    /** 没有这个任务号:不重试,如实报回去(要让用户知道没停成) */
    @Test
    fun stoppingAnUnknownTaskIsNotRetried() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.stopAnswer = FakeTaskMac.StopAnswer.NoSuchTask

            val outcome = stream.stopTask("nope")

            assertEquals(TaskStream.StopOutcome.NoSuchTask, outcome)
            assertEquals("拒了就不重发", 1, mac.stopTasks.get())
        }

    /** 任务本来就结束了(第一回就知道):报「没停成」,不重试 */
    @Test
    fun stoppingAFinishedTaskReportsItDidNotStop() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.stopAnswer = FakeTaskMac.StopAnswer.TaskFinished

            val outcome = stream.stopTask("t1")

            assertEquals(TaskStream.StopOutcome.TaskFinished, outcome)
            assertEquals(1, mac.stopTasks.get())
        }

    /** 取整份:回的卡带全部步进;没有这个任务号如实报回去 */
    @Test
    fun getTaskReturnsTheFullCard() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            awaitUntil { stream.tasks.value.cards.isNotEmpty() }
            val full =
                taskCard("t1", stepCount = 2)
                    .toBuilder()
                    .addSteps(TaskStep.newBuilder().setSeq(1).setTool("翻记录").setNote("查了").setCallId("call-1"))
                    .addSteps(TaskStep.newBuilder().setSeq(2).setTool("写").setNote("写完了"))
                    .build()
            mac.getTaskReply = GetTaskReply.newBuilder().setCard(full).build()

            val outcome = stream.getTask("t1")

            assertTrue(outcome is TaskStream.TaskOutcome.Loaded)
            assertEquals(2, (outcome as TaskStream.TaskOutcome.Loaded).card.stepsList.size)
            assertEquals("t1", mac.getTaskRequests.single().taskId)

            mac.getTaskAnswer = FakeTaskMac.GetTaskAnswer.NoSuchTask
            assertEquals(TaskStream.TaskOutcome.NoSuchTask, stream.getTask("nope"))
        }

    /** 取一步全文:全文与用量;这一步取不到报「取不到」,call_id 为空根本不发 */
    @Test
    fun stepDetailComesBackWithTextAndUsage() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(snapshotEvent(taskCard("t1")))
                mac.held += observer
            }
            startLink()
            val stream = stream()
            awaitSession()
            mac.stepReply =
                StepDetailReply
                    .newBuilder()
                    .setText("查到了 3 项")
                    .setUsage(usage(1200, 300))
                    .build()

            val loaded = stream.getStepDetail("t1", "call-1")

            assertTrue(loaded is TaskStream.StepOutcome.Loaded)
            assertEquals("查到了 3 项", (loaded as TaskStream.StepOutcome.Loaded).text)
            assertEquals(1200L, loaded.usage?.input)
            assertEquals("t1", mac.stepRequests.single().taskId)
            assertEquals("call-1", mac.stepRequests.single().callId)

            mac.stepAnswer = FakeTaskMac.StepAnswer.StepUnavailable
            assertEquals(TaskStream.StepOutcome.Unavailable, stream.getStepDetail("t1", "call-1"))

            mac.stepAnswer = FakeTaskMac.StepAnswer.Ok
            val empty = stream.getStepDetail("t1", "")
            assertEquals("call_id 为空不发出", TaskStream.StepOutcome.Unavailable, empty)
            assertEquals("空 call_id 没有发请求", 2, mac.stepRequests.size)
        }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }

    private suspend fun TaskStream.awaitHealth(
        timeoutMs: Long = 5_000,
        predicate: (TaskStream.Health) -> Boolean,
    ): TaskStream.Health = withTimeout(timeoutMs) { health.first { predicate(it) } }
}
