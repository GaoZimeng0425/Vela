package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.Push
import com.gaozimeng.vela.android.proto.PushEvent
import com.gaozimeng.vela.android.proto.PushKind
import com.gaozimeng.vela.android.proto.PushServiceGrpc
import com.gaozimeng.vela.android.proto.PushSnapshot
import com.gaozimeng.vela.android.proto.WatchPushesRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/**
 * 进程内的假 Mac,给推送流的测试当服务端(ADR-0059):`scripts` 按 Watch 的次数排每一次流要做的事,
 * 没排到的次挂着不回。`watchMode` 为 Unimplemented 时整个推送服务当没接上(旧 Mac)。
 */
class FakePushMac : PushServiceGrpc.PushServiceImplBase() {
    enum class WatchMode {
        Scripted,

        /** 服务整个没注册的等价:调用得 UNIMPLEMENTED */
        Unimplemented,
    }

    @Volatile
    var watchMode = WatchMode.Scripted

    val watches = AtomicInteger()

    /** 每一次 Watch 要做的事(按次数) */
    val scripts = CopyOnWriteArrayList<(StreamObserver<PushEvent>) -> Unit>()

    /** 挂着不回的那些流,别被垃圾收走 */
    val held = CopyOnWriteArrayList<StreamObserver<PushEvent>>()

    override fun watch(
        request: WatchPushesRequest,
        responseObserver: StreamObserver<PushEvent>,
    ) {
        watches.incrementAndGet()
        if (watchMode == WatchMode.Unimplemented) {
            responseObserver.onError(Status.UNIMPLEMENTED.withDescription("unimplemented: PushService 没注册").asRuntimeException())
            return
        }
        val script = scripts.getOrNull(watches.get() - 1)
        if (script != null) script(responseObserver) else held += responseObserver
    }
}

/** 一条推送:假 Mac 与测试共用 */
fun push(
    id: String,
    kind: PushKind = PushKind.PUSH_KIND_SCHEDULE_DONE,
    title: String = "定时「早报」做完了",
    body: String = "今天三件事",
    turnRowId: Long = 12L,
    finishedAtMs: Long = SERVER_NOW_MS,
): Push =
    Push
        .newBuilder()
        .setPushId(id)
        .setKind(kind)
        .setTitle(title)
        .setBody(body)
        .setFinishedAtMs(finishedAtMs)
        .setTurnRowId(turnRowId)
        .build()

/** 一条整份:Mac 上最近几分钟内推的(按先后) */
fun pushSnapshotEvent(
    vararg pushes: Push,
    serverTimeMs: Long = SERVER_NOW_MS,
): PushEvent =
    PushEvent
        .newBuilder()
        .setSnapshot(PushSnapshot.newBuilder().apply { pushes.forEach { addPushes(it) } })
        .setServerTimeMs(serverTimeMs)
        .build()

/** 新推的一条 */
fun postedEvent(
    push: Push,
    serverTimeMs: Long = SERVER_NOW_MS,
): PushEvent = PushEvent.newBuilder().setPosted(push).setServerTimeMs(serverTimeMs).build()
