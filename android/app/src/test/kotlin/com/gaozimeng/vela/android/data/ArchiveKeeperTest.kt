package com.gaozimeng.vela.android.data

import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.chat.Outbox
import com.gaozimeng.vela.android.chat.encodeOutbox
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.FakeConversationMac
import com.gaozimeng.vela.android.net.FakeMeta
import com.gaozimeng.vela.android.net.FakeTaskMac
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.net.TaskStream
import com.gaozimeng.vela.android.net.snapshotEvent
import com.gaozimeng.vela.android.net.taskCard
import com.gaozimeng.vela.android.net.userRow
import com.gaozimeng.vela.android.proto.ConversationEvent
import com.gaozimeng.vela.android.proto.ConversationSnapshot
import com.gaozimeng.vela.android.proto.Generation
import com.gaozimeng.vela.android.proto.TaskColumn
import io.grpc.Server
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList

/** 打开先看到上次的内容,连上换成新的;解除配对删干净,换一台 Mac 看不到上一台的。连接与流用真的,对着进程内的假 Mac */
class ArchiveKeeperTest {
    @get:Rule
    val tmp = TemporaryFolder()

    private val name = InProcessServerBuilder.generateName()
    private val mac = FakeConversationMac()
    private val taskMac = FakeTaskMac()
    private lateinit var server: Server
    private val dir get() = File(tmp.root, "archive")
    private val scopes = CopyOnWriteArrayList<CoroutineScope>()

    /** 一次打开着的应用 */
    private inner class App(paired: Pairing?) {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default).also { scopes += it }
        val pairing = MutableStateFlow(paired)
        val archive = LocalArchive(dir)
        val link =
            GrpcRemoteLink(scope = scope, dial = { host, _ -> InProcessChannelBuilder.forName(if (host == "mac") name else host).build() })
        val conversation = ConversationStream(scope, link)
        val tasks = TaskStream(scope, link)
        val outbox =
            Outbox(
                scope,
                conversation.live,
                deliver = { item, to -> conversation.send(item.text, item.requestId, to.token) },
                save = { token, items -> archive.write(LocalArchive.Slot.Outbox, archiveOwner(token), encodeOutbox(items)) },
            )

        init {
            ArchiveKeeper(scope, archive, pairing, conversation, tasks, outbox, saveEveryMs = 20).start()
        }

        val texts get() = conversation.chat.value.rows.map { it.user.text }
        val cards get() = tasks.tasks.value.cards.map { it.taskId }
    }

    @Before
    fun startTheMac() {
        server =
            InProcessServerBuilder
                .forName(name)
                .addService(mac)
                .addService(taskMac)
                .addService(FakeMeta())
                .build()
                .start()
    }

    @After
    fun stopEverything() {
        scopes.forEach { it.cancel() }
        server.shutdownNow()
    }

    private fun macSays(vararg texts: String) {
        mac.scripts += { observer ->
            val snapshot = ConversationSnapshot.newBuilder().setGeneration(Generation.newBuilder().setConversationId("c1").setBootId("boot-1"))
            texts.forEachIndexed { i, text -> snapshot.addRows(userRow(i + 1L, text)) }
            observer.onNext(ConversationEvent.newBuilder().setSnapshot(snapshot).build())
            mac.held += observer
        }
    }

    private val home = Pairing("good-token", listOf("mac:1"), "家里的 Mac")

    /** 连一次、存下来、关掉应用 */
    private suspend fun useTheAppOnce(vararg texts: String) {
        macSays(*texts)
        val app = App(home)
        app.link.start(home)
        awaitUntil { app.texts == texts.toList() }
        awaitUntil { File(dir, "conversation").exists() }
        app.scope.cancel()
    }

    @Test
    fun openingShowsTheLastConversationThenTheFreshOne() =
        runBlocking {
            useTheAppOnce("上次的话")

            val app = App(home)
            awaitUntil { app.texts == listOf("上次的话") }

            macSays("上次的话", "新的话")
            app.link.start(home)
            awaitUntil { app.texts == listOf("上次的话", "新的话") }
        }

    /** 任务卡也先摆上次的;在跑的那张不摆,它多半已经往前走了 */
    @Test
    fun openingShowsTheLastFinishedTasks() =
        runBlocking {
            taskMac.scripts += { observer ->
                observer.onNext(
                    snapshotEvent(taskCard("done", column = TaskColumn.TASK_COLUMN_COMPLETED, label = "完成"), taskCard("running")),
                )
                taskMac.held += observer
            }
            val app = App(home)
            app.link.start(home)
            awaitUntil { app.cards == listOf("done", "running") }
            awaitUntil { File(dir, "tasks").exists() }
            app.scope.cancel()

            val again = App(home)
            awaitUntil { again.cards == listOf("done") }

            again.pairing.value = null
            awaitUntil { again.cards.isEmpty() }
        }

    /** 读盘比连上还慢:不能拿存着的旧的盖掉刚到的新的 */
    @Test
    fun aSlowReadNeverCoversWhatTheMacJustSent() =
        runBlocking {
            macSays("新的话")
            val app = App(null)
            app.link.start(home)
            awaitUntil { app.texts == listOf("新的话") }

            app.conversation.stage("good-token", ConversationState(rows = listOf(userRow(1, "旧的话"))))

            assertEquals(listOf("新的话"), app.texts)
        }

    @Test
    fun unpairingEmptiesTheScreenAndTheDisk() =
        runBlocking {
            useTheAppOnce("上次的话")
            val app = App(home)
            awaitUntil { app.texts == listOf("上次的话") }
            app.outbox.send("没发出去的")
            awaitUntil { File(dir, "outbox").exists() }

            app.pairing.value = null

            awaitUntil { app.texts.isEmpty() && app.outbox.pending.value.isEmpty() }
            awaitUntil { dir.listFiles().orEmpty().isEmpty() }
            delay(200)
            assertTrue("清完没有又写回去", dir.listFiles().orEmpty().isEmpty())
        }

    @Test
    fun anotherMacNeverShowsThePreviousOnesConversation() =
        runBlocking {
            useTheAppOnce("上次的话")
            val app = App(home)
            awaitUntil { app.texts == listOf("上次的话") }

            app.pairing.value = Pairing("other-token", listOf("other:1"), "公司的 Mac")
            awaitUntil { app.texts.isEmpty() }

            // 关掉再打开,也还是没有
            app.scope.cancel()
            val again = App(app.pairing.value)
            delay(300)
            assertTrue(again.texts.isEmpty())
        }

    /** 没发出去的话,杀掉应用再打开还在,连上就发 */
    @Test
    fun unsentWordsSurviveARestartAndGoOutOnceConnected() =
        runBlocking {
            val app = App(home)
            app.outbox.send("路上说的")
            awaitUntil { File(dir, "outbox").exists() }
            delay(100)
            app.scope.cancel()

            val again = App(home)
            awaitUntil { again.outbox.pending.value.map { it.text } == listOf("路上说的") }
            macSays()
            again.link.start(home)

            awaitUntil { again.outbox.pending.value.isEmpty() }
            assertEquals(listOf("路上说的"), mac.sendRequests.map { it.text })
        }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}
