package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.AnswerQuestionReply
import com.gaozimeng.vela.android.proto.AnswerQuestionRequest
import com.gaozimeng.vela.android.proto.Question
import com.gaozimeng.vela.android.proto.QuestionEvent
import com.gaozimeng.vela.android.proto.QuestionOption
import com.gaozimeng.vela.android.proto.QuestionResolved
import com.gaozimeng.vela.android.proto.QuestionServiceGrpc
import com.gaozimeng.vela.android.proto.QuestionSnapshot
import com.gaozimeng.vela.android.proto.WatchQuestionsRequest
import io.grpc.Status
import io.grpc.stub.StreamObserver
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicInteger

/** 进程内的假 Mac 的提问服务:连上先给 [first],流挂着;[resolvedElsewhere] 时回答得 question_resolved */
class FakeQuestionMac : QuestionServiceGrpc.QuestionServiceImplBase() {
    @Volatile
    var unimplemented = false

    @Volatile
    var resolvedElsewhere = false

    @Volatile
    var first: Question? = null

    val watches = AtomicInteger()
    val answers = CopyOnWriteArrayList<AnswerQuestionRequest>()
    val streams = CopyOnWriteArrayList<StreamObserver<QuestionEvent>>()

    override fun watch(
        request: WatchQuestionsRequest,
        responseObserver: StreamObserver<QuestionEvent>,
    ) {
        watches.incrementAndGet()
        if (unimplemented) {
            responseObserver.onError(Status.UNIMPLEMENTED.asRuntimeException())
            return
        }
        streams += responseObserver
        responseObserver.onNext(questionSnapshotEvent(first))
    }

    override fun answer(
        request: AnswerQuestionRequest,
        responseObserver: StreamObserver<AnswerQuestionReply>,
    ) {
        answers += request
        if (resolvedElsewhere) {
            responseObserver.onError(Status.ABORTED.withDescription("question_resolved: 已经答过了").asRuntimeException())
        } else {
            responseObserver.onNext(AnswerQuestionReply.getDefaultInstance())
            responseObserver.onCompleted()
        }
    }
}

fun questionOf(id: String): Question =
    Question
        .newBuilder()
        .setRequestId(id)
        .setQuestion("发给哪个张伟?")
        .addOptions(QuestionOption.newBuilder().setLabel("市场部"))
        .addOptions(QuestionOption.newBuilder().setLabel("研发部"))
        .build()

fun questionSnapshotEvent(card: Question? = null): QuestionEvent {
    val snapshot = QuestionSnapshot.newBuilder()
    card?.let { snapshot.setPending(it) }
    return QuestionEvent.newBuilder().setSnapshot(snapshot).build()
}

fun questionResolvedEvent(
    id: String,
    text: String,
): QuestionEvent =
    QuestionEvent.newBuilder().setResolved(QuestionResolved.newBuilder().setRequestId(id).setText(text)).build()
