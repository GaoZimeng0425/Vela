package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.CommandServiceGrpc
import com.gaozimeng.vela.android.proto.CompactReply
import com.gaozimeng.vela.android.proto.CompactRequest
import com.gaozimeng.vela.android.proto.CompactResult
import com.gaozimeng.vela.android.proto.ListResumableReply
import com.gaozimeng.vela.android.proto.ListResumableRequest
import com.gaozimeng.vela.android.proto.ListSkillsReply
import com.gaozimeng.vela.android.proto.ListSkillsRequest
import com.gaozimeng.vela.android.proto.ReloadReply
import com.gaozimeng.vela.android.proto.ReloadRequest
import com.gaozimeng.vela.android.proto.ResumableConversation
import com.gaozimeng.vela.android.proto.ResumeReply
import com.gaozimeng.vela.android.proto.ResumeRequest
import com.gaozimeng.vela.android.proto.SetEffortReply
import com.gaozimeng.vela.android.proto.SetEffortRequest
import com.gaozimeng.vela.android.proto.SetPermissionModeReply
import com.gaozimeng.vela.android.proto.SetPermissionModeRequest
import com.gaozimeng.vela.android.proto.SkillCandidate
import com.gaozimeng.vela.android.proto.StartOverReply
import com.gaozimeng.vela.android.proto.StartOverRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList

/**
 * 进程内的假 Mac,给命令的测试当服务端:每个调用各有一档答法,收到的请求都记下来
 * (数调用次数 = 验「不自动重试」与「重试一次」)。错误按契约的错误表回:
 * FAILED_PRECONDITION(busy)、INTERNAL(not_saved / compact_failed)、
 * NOT_FOUND(conversation_not_found)、UNAVAILABLE(收不下)。
 * 不带版本服务时,单独测 CommandClient 与 CommandModel 不经连接——测试自己直接发调用。
 */
class FakeCommandMac : CommandServiceGrpc.CommandServiceImplBase() {
    /** 答法:收下 / 一直这样错 / 只错第一次 / 挂着不回 */
    enum class Answer {
        Ok,

        /** 一直在跑(busy,FAILED_PRECONDITION) */
        Busy,

        /** 没写完盘(not_saved,INTERNAL) */
        NotSaved,

        /** 切回的对话不在(conversation_not_found,NOT_FOUND) */
        NotFound,

        /** 压缩没成(compact_failed,INTERNAL),原因在 message 冒号后 */
        CompactFailed,

        /** 参数不合法(bad_request,INVALID_ARGUMENT) */
        BadRequest,

        /** 收不下(UNAVAILABLE);FailOnce = 只错第一次,之后收下 */
        Unavailable,

        FailOnce,

        /** 不回,等客户端的截止时间 */
        Hold,
    }

    @Volatile
    var startOverAnswer = Answer.Ok

    @Volatile
    var resumeAnswer = Answer.Ok

    @Volatile
    var compactAnswer = Answer.Ok

    @Volatile
    var reloadAnswer = Answer.Ok

    @Volatile
    var setModeAnswer = Answer.Ok

    @Volatile
    var setEffortAnswer = Answer.Ok

    @Volatile
    var listResumableAnswer = Answer.Ok

    @Volatile
    var listSkillsAnswer = Answer.Ok

    /** /compact 收下时回的这一句(Mac 给用户的那句) */
    @Volatile
    var compactText = "已压缩对话上下文"

    /** listSkills 收下时回的 loading(契约:第一次没读完时为真) */
    @Volatile
    var skillsLoading = false

    /** listSkills 收下时回的候选 */
    @Volatile
    var skills: List<SkillCandidate> = emptyList()

    /** listResumable 收下时回的旧对话 */
    @Volatile
    var resumables: List<ResumableConversation> = emptyList()

    val startOvers = CopyOnWriteArrayList<StartOverRequest>()
    val resumes = CopyOnWriteArrayList<ResumeRequest>()
    val compacts = CopyOnWriteArrayList<CompactRequest>()
    val reloads = CopyOnWriteArrayList<ReloadRequest>()
    val setModes = CopyOnWriteArrayList<SetPermissionModeRequest>()
    val setEfforts = CopyOnWriteArrayList<SetEffortRequest>()
    val listResumables = CopyOnWriteArrayList<ListResumableRequest>()
    val listSkillsCalls = CopyOnWriteArrayList<ListSkillsRequest>()

    override fun startOver(
        request: StartOverRequest,
        responseObserver: StreamObserver<StartOverReply>,
    ) {
        startOvers += request
        answer(responseObserver, startOverAnswer, "busy: 正在进行中") { StartOverReply.newBuilder().build() }
    }

    override fun resume(
        request: ResumeRequest,
        responseObserver: StreamObserver<ResumeReply>,
    ) {
        resumes += request
        answer(responseObserver, resumeAnswer, "busy: 正在进行中") { ResumeReply.newBuilder().build() }
    }

    override fun compact(
        request: CompactRequest,
        responseObserver: StreamObserver<CompactReply>,
    ) {
        compacts += request
        when (compactAnswer) {
            Answer.Ok ->
                reply(
                    responseObserver,
                    CompactReply
                        .newBuilder()
                        .setResult(CompactResult.COMPACT_RESULT_DONE)
                        .setText(compactText)
                        .build(),
                )

            else -> failCompact(responseObserver, compactAnswer, busy = "busy: 正在进行中", internal = "compact_failed: 磁盘写不进去")
        }
    }

    override fun reload(
        request: ReloadRequest,
        responseObserver: StreamObserver<ReloadReply>,
    ) {
        reloads += request
        answer(responseObserver, reloadAnswer, "internal: 没读成") { ReloadReply.newBuilder().setSummary("重新读了 3 个 skill").build() }
    }

    override fun setPermissionMode(
        request: SetPermissionModeRequest,
        responseObserver: StreamObserver<SetPermissionModeReply>,
    ) {
        setModes += request
        when (setModeAnswer) {
            // 只错第一次,之后收下:验幂等写类「重试一次」
            Answer.FailOnce ->
                if (setModes.size == 1) {
                    failUnavailable(responseObserver)
                } else {
                    reply(responseObserver, SetPermissionModeReply.newBuilder().build())
                }

            else -> answer(responseObserver, setModeAnswer, "bad_request: 档位不认识") { SetPermissionModeReply.newBuilder().build() }
        }
    }

    override fun setEffort(
        request: SetEffortRequest,
        responseObserver: StreamObserver<SetEffortReply>,
    ) {
        setEfforts += request
        when (setEffortAnswer) {
            Answer.FailOnce ->
                if (setEfforts.size == 1) {
                    failUnavailable(responseObserver)
                } else {
                    reply(responseObserver, SetEffortReply.newBuilder().build())
                }

            else -> answer(responseObserver, setEffortAnswer, "bad_request: 档位不认识") { SetEffortReply.newBuilder().build() }
        }
    }

    override fun listResumable(
        request: ListResumableRequest,
        responseObserver: StreamObserver<ListResumableReply>,
    ) {
        listResumables += request
        val n = listResumables.size
        when (listResumableAnswer) {
            Answer.FailOnce ->
                if (n == 1) {
                    failUnavailable(responseObserver)
                } else {
                    replyResumables(responseObserver)
                }

            else -> answer(responseObserver, listResumableAnswer, "internal: 没读成") {
                ListResumableReply.newBuilder().addAllConversations(resumables).build()
            }
        }
    }

    override fun listSkills(
        request: ListSkillsRequest,
        responseObserver: StreamObserver<ListSkillsReply>,
    ) {
        listSkillsCalls += request
        val n = listSkillsCalls.size
        when (listSkillsAnswer) {
            Answer.FailOnce ->
                if (n == 1) {
                    failUnavailable(responseObserver)
                } else {
                    replySkills(responseObserver)
                }

            else -> answer(responseObserver, listSkillsAnswer, "internal: 没读成") { skillsReply() }
        }
    }

    private fun skillsReply(): ListSkillsReply =
        ListSkillsReply
            .newBuilder()
            .setLoading(skillsLoading)
            .addAllSkills(skills)
            .build()

    private fun replyResumables(responseObserver: StreamObserver<ListResumableReply>) {
        reply(responseObserver, ListResumableReply.newBuilder().addAllConversations(resumables).build())
    }

    private fun replySkills(responseObserver: StreamObserver<ListSkillsReply>) {
        reply(responseObserver, skillsReply())
    }

    /** 收下就回一个空回复;其余按档回错(busy 与 internal 两条常见的,NotFound/NotSaved 由各自的枚举走) */
    private fun <R> answer(
        responseObserver: StreamObserver<R>,
        what: Answer,
        busy: String,
        ok: () -> R,
    ) {
        when (what) {
            Answer.Ok -> reply(responseObserver, ok())

            Answer.Busy -> fail(responseObserver, Status.FAILED_PRECONDITION, busy)

            Answer.NotSaved -> fail(responseObserver, Status.INTERNAL, "not_saved: 没写完盘")

            Answer.NotFound -> fail(responseObserver, Status.NOT_FOUND, "conversation_not_found: 不在")

            Answer.CompactFailed -> fail(responseObserver, Status.INTERNAL, "compact_failed: 没压成")

            Answer.BadRequest -> fail(responseObserver, Status.INVALID_ARGUMENT, busy)

            Answer.Unavailable -> failUnavailable(responseObserver)

            Answer.FailOnce -> reply(responseObserver, ok())

            Answer.Hold -> Unit
        }
    }

    /** compact 专用:busy 与 compact_failed 两类错 */
    private fun failCompact(
        responseObserver: StreamObserver<CompactReply>,
        what: Answer,
        busy: String,
        internal: String,
    ) {
        when (what) {
            Answer.Ok, Answer.FailOnce ->
                reply(
                    responseObserver,
                    CompactReply
                        .newBuilder()
                        .setResult(CompactResult.COMPACT_RESULT_DONE)
                        .setText(compactText)
                        .build(),
                )

            Answer.Busy -> fail(responseObserver, Status.FAILED_PRECONDITION, busy)

            Answer.CompactFailed -> fail(responseObserver, Status.INTERNAL, internal)

            else -> failUnavailable(responseObserver)
        }
    }

    private fun <R> reply(
        responseObserver: StreamObserver<R>,
        message: R,
    ) {
        responseObserver.onNext(message)
        responseObserver.onCompleted()
    }

    private fun fail(
        responseObserver: StreamObserver<*>,
        status: Status,
        description: String,
    ) {
        responseObserver.onError(status.withDescription(description).asRuntimeException())
    }

    private fun failUnavailable(responseObserver: StreamObserver<*>) {
        fail(responseObserver, Status.UNAVAILABLE, "internal: 收不下")
    }

    companion object {
        /** 一段旧对话:测试共用 */
        fun resumable(
            id: String,
            firstSaid: String,
            timeLabel: String,
            messageCount: Int,
        ): ResumableConversation =
            ResumableConversation
                .newBuilder()
                .setId(id)
                .setLastAtMs(1_734_400_000_000L)
                .setTimeLabel(timeLabel)
                .setFirstSaid(firstSaid)
                .setMessageCount(messageCount)
                .build()

        /** 一个 skill 候选:测试共用 */
        fun skill(
            name: String,
            description: String,
        ): SkillCandidate =
            SkillCandidate
                .newBuilder()
                .setName(name)
                .setDescription(description)
                .build()
    }
}
