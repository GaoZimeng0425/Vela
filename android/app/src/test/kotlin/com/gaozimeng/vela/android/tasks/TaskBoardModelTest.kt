package com.gaozimeng.vela.android.tasks

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.FakeMeta
import com.gaozimeng.vela.android.net.FakeTaskMac
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.net.snapshotEvent
import com.gaozimeng.vela.android.net.taskCard
import com.gaozimeng.vela.android.net.updatedEvent
import com.gaozimeng.vela.android.net.usage
import com.gaozimeng.vela.android.proto.GetTaskReply
import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.StepDetailReply
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskHandling
import com.gaozimeng.vela.android.proto.TaskStep
import io.grpc.Server
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * 看板页的动作:停止没停成的提示、取整份卡、流上的更新并进详情、步全文的弹层、翻更早的已结束卡;
 * 卡上几处显示与 Mac 的口径对齐(用量短写、时长)。连接与流用真的(对着进程内的假 Mac),时间参数都调小。
 */
class TaskBoardModelTest {
    private val live = InProcessServerBuilder.generateName()

    private val mac = FakeTaskMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink
    private lateinit var model: TaskBoardModel

    /** 起假 Mac、连上、开流,把看板模型接好:之后的每条测试从「能看板」的状态出发 */
    @Before
    fun start() =
        runBlocking {
            mac.scripts += { observer ->
                observer.onNext(
                    snapshotEvent(
                        taskCard("t1", column = TaskColumn.TASK_COLUMN_RUNNING, label = "进行中"),
                        taskCard(
                            "t0",
                            column = TaskColumn.TASK_COLUMN_COMPLETED,
                            label = "完成",
                            instruction = "已经做完的一件",
                        ),
                        moreFinished = true,
                        nextCursor = "c-1",
                    ),
                )
                mac.held += observer
            }
            server =
                InProcessServerBuilder
                    .forName(live)
                    .addService(mac)
                    .addService(FakeMeta())
                    .build()
                    .start()
            scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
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
            model = TaskBoardModel(scope, TaskStream(scope, link, callTimeoutMs = 150))
            link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
            awaitUntil { model.tasks.value.cards.size == 2 }
        }

    @After
    fun stopEverything() {
        scope.cancel()
        server.shutdownNow()
        server.awaitTermination(5, TimeUnit.SECONDS)
    }

    /** 停止一直不成:给一句提示 */
    @Test
    fun aStopThatKeepsFailingIsReported() =
        runBlocking {
            mac.stopAnswer = FakeTaskMac.StopAnswer.FailAlways

            model.stop("t1")

            awaitUntil { model.notice.value == TaskNotice.StopFailed }
            assertEquals("重试一次为止", 2, mac.stopTasks.get())
        }

    /** 回应回来之前连点只发一次;回应回来(没停成)之后能再点 */
    @Test
    fun aStopInFlightIsNotSentTwice() =
        runBlocking {
            mac.stopAnswer = FakeTaskMac.StopAnswer.Hold

            model.stop("t1")
            model.stop("t1")

            assertEquals(setOf("t1"), model.stopping.value)
            awaitUntil { model.stopping.value.isEmpty() }
            assertEquals("一次点击加它的一次重试", 2, mac.stopTasks.get())

            mac.stopAnswer = FakeTaskMac.StopAnswer.Ok
            model.stop("t1")
            awaitUntil { mac.stopTasks.get() == 3 && model.stopping.value.isEmpty() }
        }

    /** 没有这个任务号、任务本来就结束了:都照实提示(手机不像 Mac 静默不做) */
    @Test
    fun stoppingAnUnknownOrFinishedTaskReportsIt() =
        runBlocking {
            mac.stopAnswer = FakeTaskMac.StopAnswer.NoSuchTask
            model.stop("nope")
            awaitUntil { model.notice.value == TaskNotice.StopNoSuchTask }

            mac.stopAnswer = FakeTaskMac.StopAnswer.TaskFinished
            model.stop("t0")
            awaitUntil { model.notice.value == TaskNotice.StopTaskFinished }

            assertEquals("两种都没重试", 2, mac.stopTasks.get())
        }

    /** 停成:没有提示,卡自己经流进「已停止」 */
    @Test
    fun aSuccessfulStopIsQuiet() =
        runBlocking {
            model.stop("t1")
            awaitUntil { mac.stopTasks.get() >= 1 }
            delay(200)
            assertNull(model.notice.value)
        }

    /** 点开一张卡:整份(全部步进)进了详情 */
    @Test
    fun openingATaskLoadsTheFullCard() =
        runBlocking {
            val full =
                taskCard("t1", version = 1, stepCount = 2)
                    .toBuilder()
                    .addSteps(TaskStep.newBuilder().setSeq(1).setTool("翻记录").setNote("查了").setCallId("call-1"))
                    .addSteps(TaskStep.newBuilder().setSeq(2).setTool("写").setNote("写了一半"))
                    .build()
            mac.getTaskReply = GetTaskReply.newBuilder().setCard(full).build()

            model.openTask("t1")

            awaitUntil { model.details.value.containsKey("t1") }
            assertEquals(2, model.details.value.getValue("t1").stepsList.size)
            assertEquals("t1", mac.getTaskRequests.single().taskId)
        }

    /** 点开不在流上的任务号:提示没有这件任务,并记下整份没取到(取到了就摘掉) */
    @Test
    fun openingAnUnknownTaskReportsIt() =
        runBlocking {
            mac.getTaskAnswer = FakeTaskMac.GetTaskAnswer.NoSuchTask

            model.openTask("nope")

            awaitUntil { model.notice.value == TaskNotice.NoSuchTask }
            assertTrue(model.details.value.isEmpty())
            assertEquals(setOf("nope"), model.detailMisses.value)

            // 再点开、这次取到了:记号摘掉
            mac.getTaskAnswer = FakeTaskMac.GetTaskAnswer.Ok
            mac.getTaskReply = GetTaskReply.newBuilder().setCard(taskCard("nope")).build()
            model.openTask("nope")
            awaitUntil { model.details.value.containsKey("nope") }
            awaitUntil { model.detailMisses.value.isEmpty() }
        }

    /** 流上的更新:详情那份跟着长(其余字段以流上的为准,步进两边并起来) */
    @Test
    fun aStreamUpdateGrowsTheOpenDetail() =
        runBlocking {
            val full =
                taskCard("t1", version = 1, stepCount = 3)
                    .toBuilder()
                    .addSteps(TaskStep.newBuilder().setSeq(1).setTool("翻记录").setNote("查了").setCallId("call-1"))
                    .addSteps(TaskStep.newBuilder().setSeq(2).setTool("想").setNote("想了"))
                    .addSteps(TaskStep.newBuilder().setSeq(3).setTool("写").setNote("写了一半"))
                    .build()
            mac.getTaskReply = GetTaskReply.newBuilder().setCard(full).build()
            model.openTask("t1")
            awaitUntil { model.details.value.containsKey("t1") }

            // 流上推一张更新的:只带最近两步(seq 3、4),版本更大
            val update =
                taskCard("t1", version = 2, stepCount = 4, worker = "worker-b")
                    .toBuilder()
                    .addSteps(TaskStep.newBuilder().setSeq(3).setTool("写").setNote("写了一半"))
                    .addSteps(TaskStep.newBuilder().setSeq(4).setTool("写").setNote("写完了"))
                    .build()
            mac.held.forEach { it.onNext(updatedEvent(update)) }
            awaitUntil { model.details.value.getValue("t1").version == 2L }

            val merged = model.details.value.getValue("t1")
            assertEquals("步进取并集,旧的(seq 1、2)留着", listOf(1L, 2L, 3L, 4L), merged.stepsList.map { it.seq })
            assertEquals("其余字段以流上的为准", "worker-b", merged.worker)
            assertEquals(4, merged.stepCount)
        }

    /** 点一步:底部弹层先「读取中」,拿到全文与用量就显示;收掉置 null */
    @Test
    fun openingAStepShowsTheSheetThenCloses() =
        runBlocking {
            mac.stepReply =
                StepDetailReply
                    .newBuilder()
                    .setText("查到了 3 项")
                    .setUsage(usage(1200, 300))
                    .build()

            model.openStep("t1", "call-1")
            awaitUntil {
                val sheet = model.stepDetail.value
                sheet != null && !sheet.loading
            }
            assertEquals("查到了 3 项", model.stepDetail.value?.text)
            assertEquals(1200L, model.stepDetail.value?.usage?.input)

            model.closeStep()
            assertNull(model.stepDetail.value)
        }

    /** 这一步取不到全文:弹层收掉,给一句提示 */
    @Test
    fun anUnavailableStepClosesTheSheetAndReports() =
        runBlocking {
            mac.stepAnswer = FakeTaskMac.StepAnswer.StepUnavailable

            model.openStep("t1", "call-1")

            awaitUntil { model.notice.value == TaskNotice.StepUnavailable }
            assertNull(model.stepDetail.value)
        }

    /** 翻更早的已结束卡:一页收进状态;翻到头之后不能再翻 */
    @Test
    fun loadingOlderFinishedPagesAndStopsAtTheEnd() =
        runBlocking {
            assertTrue(model.tasks.value.canPageFinished)
            mac.pageReply =
                ListFinishedTasksReply
                    .newBuilder()
                    .addCards(taskCard("t00", column = TaskColumn.TASK_COLUMN_STOPPED, label = "已停止"))
                    .setMore(false)
                    .build()

            model.loadOlderFinished()

            awaitUntil { model.tasks.value.olderFinished.isNotEmpty() }
            assertEquals(listOf("t00"), model.tasks.value.olderFinished.map { it.taskId })
            assertEquals("翻到头,不能再翻", false, model.tasks.value.canPageFinished)
            assertEquals("c-1", mac.pageRequests.single().cursor)
            assertNull(model.notice.value)

            val before = mac.pageRequests.size
            model.loadOlderFinished()
            delay(200)
            assertEquals("翻到头再喊一声不响", before, mac.pageRequests.size)
        }

    /** 翻页一直不成:给一句提示 */
    @Test
    fun aFailedPageIsReported() =
        runBlocking {
            mac.pageAnswer = FakeTaskMac.PageAnswer.Unavailable

            model.loadOlderFinished()

            awaitUntil { model.notice.value == TaskNotice.PageFailed }
            assertEquals("最多重试一次", 2, mac.pageRequests.size)
        }

    /** 点了提示那行就收掉 */
    @Test
    fun tappingTheNoticeDismissesIt() =
        runBlocking {
            mac.stopAnswer = FakeTaskMac.StopAnswer.FailAlways
            model.stop("t1")
            awaitUntil { model.notice.value != null }

            model.dismissNotice()

            assertNull(model.notice.value)
        }

    /** 用量的短写与 Mac 同口径:两位有效数字的 K / M */
    @Test
    fun tokenCountMatchesTheMacFormat() {
        assertEquals("950", tokenCountShort(950))
        assertEquals("1K", tokenCountShort(1_000))
        assertEquals("1.2K", tokenCountShort(1_234))
        assertEquals("45.7K", tokenCountShort(45_678))
        assertEquals("1M", tokenCountShort(999_500))
        assertEquals("3.5M", tokenCountShort(3_456_789))
    }

    /** 卡上的用量一行:有缓存带百分比,口径同 Mac 的 TaskUsageLine */
    @Test
    fun theUsageLineMentionsTheCacheShare() {
        assertEquals(
            "token 输入 28K· 输出 3K",
            taskUsageLine(usage(28_000, 3_000)),
        )
        assertEquals(
            "token 输入 28K(缓存 72%)· 输出 3K",
            taskUsageLine(usage(28_000, 3_000).toBuilder().setCachedInput(20_160).build()),
        )
        assertEquals(
            "没有输入就没有缓存比",
            "token 输入 0· 输出 3K",
            taskUsageLine(usage(0, 3_000).toBuilder().setCachedInput(20_000).build()),
        )
    }

    /** 时长与时刻、卡上那行时间的几种形状 */
    @Test
    fun cardTimeCoversRunningFinishedAndJustDispatched() {
        assertEquals("45 秒", durationText(45_000))
        assertEquals("3 分 12 秒", durationText(192_000))
        assertEquals("1 时 23 分", durationText(4_980_000))

        val now = 1_766_300_000_000L
        val running = taskCard("t1").toBuilder().setStartedAtMs(now - 192_000).build()
        assertTrue(cardTimeLine(running, now).startsWith("已跑 3 分"))

        val finished =
            taskCard("t1").toBuilder().setStartedAtMs(now - 4_980_000).setEndedAtMs(now).build()
        assertEquals("用时 1 时 23 分", cardTimeLine(finished, now))

        val dispatched = taskCard("t1").toBuilder().setDispatchedAtMs(now).build()
        assertTrue(cardTimeLine(dispatched, now).startsWith("派于 "))

        assertEquals("", cardTimeLine(taskCard("t1"), now))
    }

    /** 卡的元信息一行:空的字段略去 */
    @Test
    fun theMetaLineSkipsEmptyFields() {
        assertEquals("操作电脑 · 3 步", taskMetaLine(taskCard("t1", kind = "desktop", stepCount = 3), 0))
        assertEquals("改写选中文字 · 3 步", taskMetaLine(taskCard("t1", kind = "rewrite", stepCount = 3, worker = "worker-a"), 0))
        // 认不得的种类不写,不露内部名
        assertEquals("3 步", taskMetaLine(taskCard("t1", kind = "tidy", stepCount = 3, worker = "worker-a"), 0))
    }

    /** 流上的事件照契约在归约里走:一份更新的版本更大才被详情吸收(其余口径在 TaskStateTest) */
    @Test
    fun aStaleUpdateDoesNotTouchTheDetail() =
        runBlocking {
            val full = taskCard("t1", version = 3, worker = "worker-a")
            mac.getTaskReply = GetTaskReply.newBuilder().setCard(full).build()
            model.openTask("t1")
            awaitUntil { model.details.value.containsKey("t1") }

            // 过时的流上事件:版本更小,详情不动
            mac.held.forEach { it.onNext(updatedEvent(taskCard("t1", version = 2, worker = "更旧"))) }
            delay(200)

            assertEquals("worker-a", model.details.value.getValue("t1").worker)
            assertEquals(3L, model.details.value.getValue("t1").version)
        }

    /** 流上的一份只带最近的「走了一步」:详情里更早的经手留着,不重复,按 seq 排 */
    @Test
    fun mergingAStreamCardKeepsEarlierHandlings() {
        fun card(
            version: Long,
            vararg seqs: Long,
        ) = taskCard("t1", version = version)
            .toBuilder()
            .addAllHandlings(seqs.map { TaskHandling.newBuilder().setSeq(it).build() })
            .build()

        val merged = mergeTask(card(1, 1, 2, 3, 4), card(2, 1, 3, 4, 5))

        assertEquals(listOf(1L, 2L, 3L, 4L, 5L), merged.handlingsList.map { it.seq })
        assertEquals(2L, merged.version)
    }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
