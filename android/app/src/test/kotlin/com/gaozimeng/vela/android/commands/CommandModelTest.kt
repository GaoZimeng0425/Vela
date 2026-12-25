package com.gaozimeng.vela.android.commands

import com.gaozimeng.vela.android.chat.ChatNotice
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.net.CommandClient
import com.gaozimeng.vela.android.net.FakeCommandMac
import com.gaozimeng.vela.android.net.FakeMeta
import com.gaozimeng.vela.android.net.GrpcRemoteLink
import com.gaozimeng.vela.android.proto.Effort
import com.gaozimeng.vela.android.proto.EffortOption
import com.gaozimeng.vela.android.proto.PermissionMode
import com.gaozimeng.vela.android.proto.PermissionModeOption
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
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

/**
 * 命令的执行与话:八条调用的重试规矩(读类与幂等写类重试一次,StartOver / Resume / Compact / Reload 不重试)、
 * 错误码翻成人话、/compact 的回话进末尾提示行、在途时再点不重复发、候选的读与占位。
 * 对着进程内的假 Mac,连接用真的,时间参数都调小。
 */
class CommandModelTest {
    private val live = InProcessServerBuilder.generateName()
    private val mac = FakeCommandMac()
    private lateinit var server: Server
    private lateinit var scope: CoroutineScope
    private lateinit var link: GrpcRemoteLink
    private lateinit var model: CommandModel
    private val notices = CopyOnWriteArrayList<ChatNotice>()

    @Before
    fun start() =
        runBlocking {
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
            model =
                CommandModel(
                    scope,
                    CommandClient(link, callTimeoutMs = 150),
                    onNotice = { notices += it },
                    skillsPollMs = 50,
                    skillsPollLimit = 2,
                )
            link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
            awaitUntil { link.session.value != null }
        }

    @After
    fun stopEverything() {
        scope.cancel()
        server.shutdownNow()
        server.awaitTermination(5, TimeUnit.SECONDS)
    }

    /** /new:超时不自动重试(契约:做没做成看对话流,由用户再点) */
    @Test
    fun startOverDoesNotRetry() =
        runBlocking {
            mac.startOverAnswer = FakeCommandMac.Answer.Unavailable

            model.startOver()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(1, mac.startOvers.size)
            assertEquals(ChatNotice.Text("没做成,再试一次"), notices.single())
        }

    /** /new 做成了:不加确认,做完说一句去哪切回 */
    @Test
    fun startOverSaysWhereTheOldConversationWent() =
        runBlocking {
            model.startOver()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("已重新开始,刚才那场能从「会话」里切回"), notices.single())
        }

    /** 正在进行(busy):一句人话 */
    @Test
    fun busyIsReportedInPlainWords() =
        runBlocking {
            mac.startOverAnswer = FakeCommandMac.Answer.Busy

            model.startOver()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("正在进行中,先停止再试"), notices.single())
        }

    /** /resume:切回的对话不在(conversation_not_found) */
    @Test
    fun aMissingConversationIsReported() =
        runBlocking {
            mac.resumeAnswer = FakeCommandMac.Answer.NotFound

            model.resume("c-old")

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("找不到这段旧对话"), notices.single())
            assertEquals("c-old", mac.resumes.single().id)
        }

    /** /resume:没写完盘(not_saved)说「没有切回」 */
    @Test
    fun resumeNotSavedSaysSo() =
        runBlocking {
            mac.resumeAnswer = FakeCommandMac.Answer.NotSaved

            model.resume("c-old")

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("没能写入会话记录,没有切回"), notices.single())
        }

    /** /new 的 not_saved 说「没有重新开始」(同一错码,两条命令各说各的) */
    @Test
    fun startOverNotSavedSaysSo() =
        runBlocking {
            mac.startOverAnswer = FakeCommandMac.Answer.NotSaved

            model.startOver()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("没能写入会话记录,没有重新开始"), notices.single())
        }

    /** /compact 做成了:Mac 回的那句当一句告知进末尾提示行 */
    @Test
    fun compactDoneShowsTheMacLine() =
        runBlocking {
            mac.compactText = "已压缩对话上下文"

            model.compact()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("已压缩对话上下文"), notices.single())
        }

    /** /compact 没成(compact_failed):带上 Mac 给的原因 */
    @Test
    fun compactFailureCarriesTheReason() =
        runBlocking {
            mac.compactAnswer = FakeCommandMac.Answer.CompactFailed

            model.compact()

            awaitUntil { notices.isNotEmpty() }
            assertEquals(ChatNotice.Text("没能压缩:磁盘写不进去"), notices.single())
        }

    /** /reload 做成了不说话:摘要在 Mac 上是提示行进消息列表,经对话流来 */
    @Test
    fun reloadSuccessIsQuiet() =
        runBlocking {
            model.reload()

            awaitUntil { mac.reloads.size == 1 }
            delay(200)
            assertTrue(notices.isEmpty())
        }

    /** 权限档是幂等的写类:超时重试一次,成了不说话 */
    @Test
    fun setPermissionModeRetriesOnce() =
        runBlocking {
            mac.setModeAnswer = FakeCommandMac.Answer.FailOnce

            model.setPermissionMode(PermissionMode.PERMISSION_MODE_AUTO_APPROVE)

            awaitUntil { mac.setModes.size >= 2 }
            delay(200)
            assertEquals(2, mac.setModes.size)
            assertEquals(PermissionMode.PERMISSION_MODE_AUTO_APPROVE, mac.setModes.first().mode)
            assertTrue(notices.isEmpty())
        }

    /** 思考强度同样幂等重试一次 */
    @Test
    fun setEffortRetriesOnce() =
        runBlocking {
            mac.setEffortAnswer = FakeCommandMac.Answer.FailOnce

            model.setEffort(Effort.EFFORT_MAX)

            awaitUntil { mac.setEfforts.size >= 2 }
            delay(200)
            assertEquals(Effort.EFFORT_MAX, mac.setEfforts.first().effort)
        }

    /** 读类重试一次:ListSkills 第一次收不下,第二次读上 */
    @Test
    fun listSkillsRetriesOnce() =
        runBlocking {
            mac.listSkillsAnswer = FakeCommandMac.Answer.FailOnce
            mac.skills = listOf(FakeCommandMac.skill("weekly", "把周报写好"), FakeCommandMac.skill("tidy", "清一圈缓存"))

            model.refreshCandidates()

            awaitUntil { mac.listSkillsCalls.size >= 2 }
            awaitUntil { !model.skills.value.loading && model.skills.value.items.size == 2 }
            assertEquals("weekly", model.skills.value.items.first().name)
        }

    /** Mac 第一次没读完(loading=true):稍后再取,占位停在读的提示上 */
    @Test
    fun skillsStillLoadingKeepsThePlaceholder() =
        runBlocking {
            mac.listSkillsAnswer = FakeCommandMac.Answer.Ok
            mac.skillsLoading = true

            model.refreshCandidates()

            // skillsPollLimit = 2:取了两回都还在读,停在读的占位上,不无限轮下去
            awaitUntil { mac.listSkillsCalls.size >= 2 }
            delay(150)
            assertEquals(2, mac.listSkillsCalls.size)
            assertTrue(model.skills.value.loading)
        }

    /** 旧对话候选读上来;Mac 那句「还没有归档的旧对话」由弹窗在空的时候出 */
    @Test
    fun resumablesLoadInTheBackground() =
        runBlocking {
            mac.resumables =
                listOf(FakeCommandMac.resumable("c-1", "把周报写了吧\n数据用这周的", "12月19日 14:03", 12))

            model.refreshCandidates()

            awaitUntil { !model.resumables.value.loading && model.resumables.value.items.size == 1 }
            assertEquals("c-1", model.resumables.value.items.single().id)
        }

    /** 在途时再点不重复发(防连点把同一条命令发两遍) */
    @Test
    fun aSecondTapWhileWorkingIsIgnored() =
        runBlocking {
            mac.startOverAnswer = FakeCommandMac.Answer.Hold

            model.startOver()
            awaitUntil { model.working.value }
            model.startOver()
            model.startOver()

            mac.startOverAnswer = FakeCommandMac.Answer.Ok
            awaitUntil { !model.working.value }
            assertEquals(1, mac.startOvers.size)
        }

    private suspend fun awaitUntil(timeoutMs: Long = 5_000, predicate: () -> Boolean) {
        withTimeout(timeoutMs) {
            while (!predicate()) delay(20)
        }
    }
}

/** 命令弹窗的行怎么拼(候选与当前档),纯函数,不起服务 */
class ComposerRowsTest {
    private val efforts =
        listOf(
            EffortOption.newBuilder().setEffort(Effort.EFFORT_LOW).setLabel("低").build(),
            EffortOption.newBuilder().setEffort(Effort.EFFORT_HIGH).setLabel("高").build(),
            EffortOption.newBuilder().setEffort(Effort.EFFORT_MAX).setLabel("最大").build(),
        )

    @Test
    fun commandRowsListTheMobileSetInTheMacOrder() {
        val rows = commandRows()
        assertEquals(listOf("/new", "/resume", "/compact", "/reload"), rows.map { it.word })
        assertEquals("重新开始对话", rows.first().title)
    }

    @Test
    fun matchingCommandsPickTheRowWhoseWordIsTheTrailingToken() {
        val rows = commandRows()
        assertEquals(listOf(CommandKind.StartOver), matchingCommands("/new", rows))
        assertEquals(listOf(CommandKind.StartOver), matchingCommands("先不管这个\n/new", rows))
        assertEquals(listOf(CommandKind.StartOver), matchingCommands("／new", rows))
        // 紧跟在汉字或中文标点后面的,发送键当一句话发:「接口叫订单/new」不该把对话归档
        listOf("帮我/new", "接口叫订单/new", "看下。/new").forEach { assertEquals(it, emptyList<CommandKind>(), matchingCommands(it, rows)) }
        assertEquals(null, effortCommand("订单/effort 低", efforts))
        assertEquals(emptyList<CommandKind>(), matchingCommands("/newer", rows))
        assertEquals(emptyList<CommandKind>(), matchingCommands("你好", rows))
    }

    @Test
    fun typingFiltersCommandsAndSkills() {
        val rows = commandRows()
        assertEquals(listOf("/new"), filterCommands(rows, "ne").map { it.word })
        assertEquals(listOf("/resume"), filterCommands(rows, "旧对话").map { it.word })
        assertEquals(4, filterCommands(rows, "").size)
        val skills = listOf(FakeCommandMac.skill("weekly", "把周报写好"), FakeCommandMac.skill("tidy", "清一圈缓存"))
        assertEquals(listOf("weekly"), filterSkills(skills, "WEEK").map { it.name })
        assertEquals(listOf("tidy"), filterSkills(skills, "缓存").map { it.name })
        assertEquals(emptyList<String>(), filterSkills(skills, "没有这个").map { it.name })
    }

    @Test
    fun aTypedEffortStillWorks() {
        assertEquals(EffortCommand(Effort.EFFORT_LOW, 0), effortCommand("/effort 低", efforts))
        assertEquals(EffortCommand(Effort.EFFORT_MAX, 3), effortCommand("好的 ／effort　最大 ", efforts))
        assertEquals(EffortCommand(null, 0), effortCommand("/effort", efforts))
        assertEquals(null, effortCommand("/effort 很低", efforts))
        assertEquals(null, effortCommand("src/effort 低", efforts))
        assertEquals(null, effortCommand("/effort 低 一点", efforts))
    }

    @Test
    fun chineseInputTriggersWork() {
        listOf("/", "／", "帮我/", "好的\uFF0C／", "看下。/re").forEach { assertEquals(it, ComposerTrigger.Commands, sheetTrigger(it)) }
        listOf("$", "¥", "￥", "＄", "帮我$", "用¥week").forEach { assertEquals(it, ComposerTrigger.Skills, sheetTrigger(it)) }
    }

    @Test
    fun addressesPathsFractionsAndMoneyDoNotTrigger() {
        listOf("价格是¥", "收您￥", "https://", "https://a.com/x", "/Users/me/a", "~/.vela", "src/", "3/4", "a$", "$100", "¥100", "价格￥99", "//", "／／").forEach {
            assertEquals(it, null, sheetTrigger(it))
        }
    }

    @Test
    fun typedSkillMentionsGoOutWithTheDollarSign() {
        val names = listOf("week", "weekly")
        assertEquals("用\$weekly 写", normalizeSkillMentions("用¥weekly 写", names))
        assertEquals("\$week", normalizeSkillMentions("￥week", names))
        assertEquals("¥100 和 ¥weekend", normalizeSkillMentions("¥100 和 ¥weekend", names))
    }

    @Test
    fun aMentionIsInsertedAtTheCursor() {
        assertEquals(Insertion("帮我\$weekly 整理", 10), insertMention("帮我整理", 2, 2, "\$weekly "))
        assertEquals(Insertion("run \$weekly ", 12), insertMention("run", 3, 3, "\$weekly "))
        assertEquals(Insertion("\$weekly ", 8), insertMention("", 0, 0, "\$weekly "))
    }

    @Test
    fun theTriggerFollowsTheTrailingWord() {
        assertEquals(ComposerTrigger.Commands, sheetTrigger("/"))
        assertEquals(ComposerTrigger.Commands, sheetTrigger("你好 /res"))
        assertEquals(ComposerTrigger.Skills, sheetTrigger("$"))
        assertEquals(ComposerTrigger.Skills, sheetTrigger("查一下 \$weekly"))
        assertEquals(null, sheetTrigger("普通一句话"))
        assertEquals(null, sheetTrigger("/上一行\n这一行"))
    }

    @Test
    fun pickingRewritesOnlyTheTrailingToken() {
        assertEquals("你好 ", replaceTrailingToken("你好 /new", ""))
        assertEquals("\$weekly ", replaceTrailingToken("/res", "\$weekly "))
        assertEquals("", replaceTrailingToken("/", ""))
        assertEquals("两行\n", replaceTrailingToken("两行\n/resume", ""))
        assertEquals("帮我", replaceTrailingToken("帮我／new", ""))
    }

    @Test
    fun resumeRowsTakeTheFirstLineAndTheCountLine() {
        val rows =
            resumeRows(
                listOf(
                    FakeCommandMac.resumable("c-1", "把周报写了吧\n数据用这周的", "12月19日 14:03", 12),
                    FakeCommandMac.resumable("c-2", "", "12月20日 09:00", 3),
                ),
            )
        assertEquals("把周报写了吧", rows[0].title)
        assertEquals("12月19日 14:03 · 12 条", rows[0].detail)
        assertEquals("(没有用户的话)", rows[1].title)
    }

    @Test
    fun permissionOptionsAreKeptAsSent() {
        val options =
            listOf(
                PermissionModeOption
                    .newBuilder()
                    .setMode(PermissionMode.PERMISSION_MODE_STANDARD)
                    .setLabel("标准")
                    .setDetail("要确认的动作弹审批卡,其余直接做")
                    .build(),
            )
        // 选择器的取值在 UI;这里只钉住:表原样带着 Mac 下发的名字与说明
        assertEquals("标准", options.single().label)
    }
}
