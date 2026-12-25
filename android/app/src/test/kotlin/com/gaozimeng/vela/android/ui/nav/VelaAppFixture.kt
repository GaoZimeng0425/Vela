package com.gaozimeng.vela.android.ui.nav

import com.gaozimeng.vela.android.AppViewModel
import com.gaozimeng.vela.android.approvals.ApprovalAnswerer
import com.gaozimeng.vela.android.approvals.ApprovalCenter
import com.gaozimeng.vela.android.approvals.ApprovalEnding
import com.gaozimeng.vela.android.approvals.ApprovalState
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.chat.ChatNotice
import com.gaozimeng.vela.android.chat.ConversationState
import com.gaozimeng.vela.android.commands.CommandModel
import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.data.PairingStore
import com.gaozimeng.vela.android.data.isSameMac
import com.gaozimeng.vela.android.net.ApprovalStream
import com.gaozimeng.vela.android.net.CommandClient
import com.gaozimeng.vela.android.net.ConversationStream
import com.gaozimeng.vela.android.net.LinkState
import com.gaozimeng.vela.android.net.RemoteLink
import com.gaozimeng.vela.android.net.RemoteSession
import com.gaozimeng.vela.android.proto.ApprovalDecision
import com.gaozimeng.vela.android.proto.ApprovalRequest
import com.gaozimeng.vela.android.proto.ApprovalResolved
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.RowGrouping
import com.gaozimeng.vela.android.proto.RowPlacement
import com.gaozimeng.vela.android.proto.UserInput
import com.gaozimeng.vela.android.tasks.TaskState
import com.gaozimeng.vela.android.ui.seededTasks
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow

/** 整个应用的界面([com.gaozimeng.vela.android.VelaApp])要的几样东西,全用不连 Mac 的替身:配对着、对话有 [rows] 行、任务是 [tasks] */
internal class VelaAppFixture(
    rows: Int = 0,
    tasks: TaskState = TaskState(),
    pairing: Pairing? = Pairing("0123456789abcdef", listOf("100.119.43.15:7791"), "测试的 Mac"),
    holdMs: Long = 0,
) {
    class FakeStore(initial: Pairing?) : PairingStore {
        val current = MutableStateFlow(initial)
        override val pairing: Flow<Pairing?> = current

        // 与真的一样:还是同一台 Mac 就接着用原来的 archiveId
        override suspend fun save(pairing: Pairing): Boolean {
            val old = current.value
            current.value = if (old != null && isSameMac(old, pairing)) pairing.copy(archiveId = old.archiveId) else pairing
            return true
        }

        override suspend fun clear(): Boolean {
            current.value = null
            return true
        }

        override suspend fun setPaused(paused: Boolean): Boolean {
            current.value = current.value?.copy(paused = paused)
            return true
        }

        override suspend fun rememberHost(address: String) = Unit
    }

    class IdleLink : RemoteLink {
        override val state = MutableStateFlow<LinkState>(LinkState.Unpaired)
        override val session = MutableStateFlow<RemoteSession?>(null)

        override fun start(pairing: Pairing) = Unit

        override fun stop() = Unit
    }

    /** 放行流的替身:状态由测试直接摆,回答只记下来 */
    class FakeAnswerer : ApprovalAnswerer {
        override val state = MutableStateFlow(ApprovalState())
        val answers = mutableListOf<Pair<String, ApprovalDecision>>()
        var outcome = ApprovalStream.AnswerOutcome.Delivered

        override suspend fun answer(
            requestId: String,
            decision: ApprovalDecision,
        ): ApprovalStream.AnswerOutcome {
            answers += requestId to decision
            return outcome
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val link = IdleLink()
    val store = FakeStore(pairing)
    val model = AppViewModel(store, link)
    val chat =
        ChatModel(
            scope,
            ConversationStream(scope, link, initialState = ConversationState(rows = (1L..rows).map { said(it, "第 $it 句话") })),
        )
    val tasks = seededTasks(tasks)

    /** 命令没做成时说的话 */
    val notices = mutableListOf<ChatNotice>()
    val commands = CommandModel(scope, CommandClient(link), onNotice = { notices += it })
    val answerer = FakeAnswerer()
    val approvals = ApprovalCenter(scope, holdMs = holdMs).also { it.attach(answerer) }

    /** 摆出这几张在等的放行 */
    fun ask(vararg requests: ApprovalRequest) {
        answerer.state.value = ApprovalState(pending = requests.toList())
    }

    /** 这一张结束了:撤下卡,换成结局那句 */
    fun end(
        id: String,
        task: String,
        text: String,
    ) {
        val resolved = ApprovalResolved.newBuilder().setRequestId(id).setTaskId(task).setText(text).build()
        answerer.state.value = ApprovalState(endings = listOf(ApprovalEnding(resolved, shownAtMs = System.currentTimeMillis())))
    }

    private fun said(
        id: Long,
        text: String,
    ): Row =
        Row
            .newBuilder()
            .setId(id)
            .setUser(UserInput.newBuilder().setText(text))
            .setGrouping(RowGrouping.newBuilder().setPlacement(RowPlacement.ROW_PLACEMENT_SHOWN).setTurnId(id))
            .build()
}

/** 一张在等的放行 */
internal fun request(
    id: String,
    task: String = "task-$id",
    question: String = "要跑一条命令,可以吗?",
    command: String = "",
    scope: String? = null,
    conversation: String? = null,
    once: Boolean = true,
): ApprovalRequest {
    val builder =
        ApprovalRequest
            .newBuilder()
            .setRequestId(id)
            .setTaskId(task)
            .setTaskInstruction("任务 $id")
            .setQuestion(question)
            .setCommand(command)
            .setDeadlineMs(System.currentTimeMillis() + 30 * 60_000L)
    scope?.let { builder.setAlwaysScope(it) }
    conversation?.let { builder.setConversationScope(it) }
    builder.setOnceNotOffered(!once)
    return builder.build()
}
