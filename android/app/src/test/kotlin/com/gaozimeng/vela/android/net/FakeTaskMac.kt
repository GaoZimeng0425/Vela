package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.GetTaskReply
import com.gaozimeng.vela.android.proto.GetTaskRequest
import com.gaozimeng.vela.android.proto.ListFinishedTasksReply
import com.gaozimeng.vela.android.proto.ListFinishedTasksRequest
import com.gaozimeng.vela.android.proto.StepDetailReply
import com.gaozimeng.vela.android.proto.StepDetailRequest
import com.gaozimeng.vela.android.proto.StopTaskReply
import com.gaozimeng.vela.android.proto.StopTaskRequest
import com.gaozimeng.vela.android.proto.TaskCard
import com.gaozimeng.vela.android.proto.TaskColumn
import com.gaozimeng.vela.android.proto.TaskEvent
import com.gaozimeng.vela.android.proto.TaskServiceGrpc
import com.gaozimeng.vela.android.proto.TaskSnapshot
import com.gaozimeng.vela.android.proto.TokenUsage
import com.gaozimeng.vela.android.proto.WatchTasksRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * 进程内的假 Mac,给任务流的测试当服务端:`scripts` 按 Watch 的次数排每一次流要做的事,
 * 没排到的次挂着不回(让首条闸门或取消来收)。`watchMode` 为 Unimplemented 时整个任务服务当没接上数据源。
 * 一并带着版本服务:连接靠它对上版本,会话才会发布。
 */
class FakeTaskMac : TaskServiceGrpc.TaskServiceImplBase() {
    enum class WatchMode {
        Scripted,

        /** 服务整个没注册的等价:调用得 UNIMPLEMENTED */
        Unimplemented,
    }

    enum class PageAnswer {
        /** 收下(回 [pageReply],没设就回空的一页) */
        Ok,

        /** 只把第一次的游标当过期,之后收下 */
        ExpireOnce,

        /** 不回,等客户端的截止时间 */
        Hold,

        /** 收不下:服务端停机 */
        Unavailable,
    }

    enum class StopAnswer {
        Ok,

        /** 没有这个任务号 */
        NoSuchTask,

        /** 任务本来就结束了 */
        TaskFinished,

        /** 只失败第一次,之后收下 */
        FailOnce,

        /** 一直失败 */
        FailAlways,

        /** 不回,等客户端的截止时间 */
        Hold,
    }

    enum class GetTaskAnswer {
        /** 收下(回 [getTaskReply]) */
        Ok,

        /** 没有这个任务号 */
        NoSuchTask,

        /** 不回,等客户端的截止时间 */
        Hold,
    }

    enum class StepAnswer {
        /** 收下(回 [stepReply],没设就回空的全文) */
        Ok,

        /** 这一步取不到 */
        StepUnavailable,

        /** 没有这个任务号 */
        NoSuchTask,

        /** 不回,等客户端的截止时间 */
        Hold,
    }

    @Volatile
    var watchMode = WatchMode.Scripted

    @Volatile
    var pageAnswer = PageAnswer.Ok

    @Volatile
    var stopAnswer = StopAnswer.Ok

    @Volatile
    var getTaskAnswer = GetTaskAnswer.Ok

    @Volatile
    var stepAnswer = StepAnswer.Ok

    /** 翻页收下时回的这一页 */
    @Volatile
    var pageReply: ListFinishedTasksReply? = null

    /** 取整份收下时回的这份 */
    @Volatile
    var getTaskReply: GetTaskReply? = null

    /** 取一步全文收下时回的这份 */
    @Volatile
    var stepReply: StepDetailReply? = null

    val watches = AtomicInteger()
    val stopTasks = AtomicInteger()
    val pageRequests = CopyOnWriteArrayList<ListFinishedTasksRequest>()
    val stopRequests = CopyOnWriteArrayList<StopTaskRequest>()
    val getTaskRequests = CopyOnWriteArrayList<GetTaskRequest>()
    val stepRequests = CopyOnWriteArrayList<StepDetailRequest>()

    /** 每一次 Watch 要做的事(按次数) */
    val scripts = CopyOnWriteArrayList<(StreamObserver<TaskEvent>) -> Unit>()

    /** 挂着不回的那些流,别被垃圾收走(收走会以 CANCELLED 收尾) */
    val held = CopyOnWriteArrayList<StreamObserver<TaskEvent>>()

    override fun watch(
        request: WatchTasksRequest,
        responseObserver: StreamObserver<TaskEvent>,
    ) {
        watches.incrementAndGet()
        if (watchMode == WatchMode.Unimplemented) {
            responseObserver.onError(
                Status.UNIMPLEMENTED.withDescription("unimplemented: TaskService 没注册").asRuntimeException(),
            )
            return
        }
        val script = scripts.getOrNull(watches.get() - 1)
        if (script != null) {
            script(responseObserver)
        } else {
            held += responseObserver
        }
    }

    override fun listFinished(
        request: ListFinishedTasksRequest,
        responseObserver: StreamObserver<ListFinishedTasksReply>,
    ) {
        pageRequests += request
        val reply = pageReply ?: ListFinishedTasksReply.newBuilder().build()
        when (pageAnswer) {
            PageAnswer.Ok -> {
                responseObserver.onNext(reply)
                responseObserver.onCompleted()
            }

            PageAnswer.ExpireOnce ->
                if (pageRequests.size == 1) {
                    responseObserver.onError(
                        Status.FAILED_PRECONDITION.withDescription("cursor_expired: 游标认不得").asRuntimeException(),
                    )
                } else {
                    responseObserver.onNext(reply)
                    responseObserver.onCompleted()
                }

            PageAnswer.Unavailable ->
                responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没收下").asRuntimeException())

            PageAnswer.Hold -> Unit
        }
    }

    override fun getTask(
        request: GetTaskRequest,
        responseObserver: StreamObserver<GetTaskReply>,
    ) {
        getTaskRequests += request
        when (getTaskAnswer) {
            GetTaskAnswer.Ok -> {
                responseObserver.onNext(getTaskReply ?: GetTaskReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            GetTaskAnswer.NoSuchTask ->
                responseObserver.onError(
                    Status.NOT_FOUND.withDescription("no_such_task: 没有这件任务").asRuntimeException(),
                )

            GetTaskAnswer.Hold -> Unit
        }
    }

    override fun stopTask(
        request: StopTaskRequest,
        responseObserver: StreamObserver<StopTaskReply>,
    ) {
        stopRequests += request
        val n = stopTasks.incrementAndGet()
        when (stopAnswer) {
            StopAnswer.Ok -> {
                responseObserver.onNext(StopTaskReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            StopAnswer.NoSuchTask ->
                responseObserver.onError(
                    Status.NOT_FOUND.withDescription("no_such_task: 没有这件任务").asRuntimeException(),
                )

            StopAnswer.TaskFinished ->
                responseObserver.onError(
                    Status.FAILED_PRECONDITION.withDescription("task_finished: 任务已结束").asRuntimeException(),
                )

            StopAnswer.FailOnce ->
                if (n == 1) {
                    responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())
                } else {
                    responseObserver.onNext(StopTaskReply.newBuilder().build())
                    responseObserver.onCompleted()
                }

            StopAnswer.FailAlways ->
                responseObserver.onError(Status.UNAVAILABLE.withDescription("internal: 没停成").asRuntimeException())

            StopAnswer.Hold -> Unit
        }
    }

    override fun getStepDetail(
        request: StepDetailRequest,
        responseObserver: StreamObserver<StepDetailReply>,
    ) {
        stepRequests += request
        when (stepAnswer) {
            StepAnswer.Ok -> {
                responseObserver.onNext(stepReply ?: StepDetailReply.newBuilder().build())
                responseObserver.onCompleted()
            }

            StepAnswer.StepUnavailable ->
                responseObserver.onError(
                    Status.FAILED_PRECONDITION.withDescription("step_unavailable: 读不出这一步").asRuntimeException(),
                )

            StepAnswer.NoSuchTask ->
                responseObserver.onError(
                    Status.NOT_FOUND.withDescription("no_such_task: 没有这件任务").asRuntimeException(),
                )

            StepAnswer.Hold -> Unit
        }
    }
}

/** 一张卡:假 Mac 与测试共用;时刻与内容都给上,不给的用缺省 */
fun taskCard(
    taskId: String,
    version: Long = 1,
    column: TaskColumn = TaskColumn.TASK_COLUMN_RUNNING,
    label: String = "进行中",
    instruction: String = "把周报写了吧",
    kind: String = "写作",
    worker: String = "",
    stepCount: Int = 0,
): TaskCard {
    val builder =
        TaskCard
            .newBuilder()
            .setTaskId(taskId)
            .setVersion(version)
            .setColumn(column)
            .setColumnLabel(label)
            .setInstruction(instruction)
            .setKind(kind)
            .setStepCount(stepCount)
    if (worker.isNotEmpty()) builder.setWorker(worker)
    return builder.build()
}

/** 一份快照事件:假 Mac 与测试共用 */
fun snapshotEvent(
    vararg cards: TaskCard,
    moreFinished: Boolean = false,
    nextCursor: String = "",
): TaskEvent {
    val snapshot =
        TaskSnapshot
            .newBuilder()
            .setMoreFinished(moreFinished)
            .setNextCursor(nextCursor)
    cards.forEach { snapshot.addCards(it) }
    return TaskEvent.newBuilder().setSnapshot(snapshot).build()
}

/** 一张卡的整份(updated 事件):假 Mac 与测试共用 */
fun updatedEvent(card: TaskCard): TaskEvent = TaskEvent.newBuilder().setUpdated(card).build()

/** 用量:测试共用 */
fun usage(
    input: Long,
    output: Long,
    total: Long = input + output,
): TokenUsage = TokenUsage.newBuilder().setInput(input).setOutput(output).setTotal(total).build()
