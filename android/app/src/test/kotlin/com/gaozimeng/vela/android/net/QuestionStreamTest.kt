package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.Pairing
import com.gaozimeng.vela.android.proto.AnswerQuestionRequest
import com.gaozimeng.vela.android.proto.QuestionSkip
import io.grpc.Server
import io.grpc.inprocess.InProcessChannelBuilder
import io.grpc.inprocess.InProcessServerBuilder
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

/** 提问流对着进程内的假 Mac:回答送到、别处先答了不算失败、旧 Mac 安静收场 */
class QuestionStreamTest {
    private val live = InProcessServerBuilder.generateName()
    private val mac = FakeQuestionMac()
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
        stopClientsThenServer(listOf(scope), server)
    }

    private suspend fun connect(): QuestionStream {
        link =
            GrpcRemoteLink(
                scope = scope,
                dial = { _, _ -> InProcessChannelBuilder.forName(live).build() },
                switchAfterMs = 300,
                probeEveryMs = 150,
                retryBackoffMs = 50,
                maxBackoffMs = 100,
            )
        link.start(Pairing("good-token", listOf("live:7791"), "测试的 Mac"))
        val stream = QuestionStream(scope = scope, link = link, reopenBackoffMs = 50, maxReopenBackoffMs = 100)
        withTimeout(5_000) { link.session.filterNotNull().first() }
        return stream
    }

    private suspend fun awaitUntil(predicate: () -> Boolean) {
        withTimeout(5_000) { while (!predicate()) delay(10) }
    }

    private fun skip(id: String) =
        AnswerQuestionRequest.newBuilder().setRequestId(id).setSkip(QuestionSkip.getDefaultInstance()).build()

    @Test
    fun anAnswerReachesTheMac() =
        runBlocking {
            mac.first = questionOf("a")
            val stream = connect()
            awaitUntil { stream.state.value.pending?.requestId == "a" }

            assertEquals(QuestionStream.AnswerOutcome.Delivered, stream.answer(skip("a")))
            assertEquals(listOf(skip("a")), mac.answers.toList())
        }

    @Test
    fun answeredElsewhereIsNotAFailure() =
        runBlocking {
            mac.first = questionOf("a")
            mac.resolvedElsewhere = true
            val stream = connect()
            awaitUntil { stream.state.value.pending != null }

            assertEquals(QuestionStream.AnswerOutcome.Resolved, stream.answer(skip("a")))
        }

    @Test
    fun anOldMacMeansNothingIsWaiting() =
        runBlocking {
            mac.unimplemented = true
            val stream = connect()
            awaitUntil { mac.watches.get() == 1 }
            // 退避是 50 毫秒起:这么久还只开过一次,就是不重开了
            delay(400)

            assertEquals(1, mac.watches.get())
            assertNull(stream.state.value.pending)
        }
}
