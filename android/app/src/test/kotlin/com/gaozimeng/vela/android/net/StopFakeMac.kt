package com.gaozimeng.vela.android.net

import io.grpc.Server
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.job
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.TimeUnit

/**
 * 测试收尾:等客户端的协程真停下,再关假 Mac。
 *
 * 只取消不等的话,正在重开的一条流会撞上关了一半的进程内服务端(空指针),这个没人接的异常
 * 会算到后面第一个用 runTest 的测试头上(2026-12-26:WatchProgressTest 偶发 UncaughtExceptionsBeforeTest)。
 */
internal fun stopClientsThenServer(
    scopes: Collection<CoroutineScope>,
    server: Server,
) {
    runBlocking {
        withTimeoutOrNull(STOP_TIMEOUT_MS) { scopes.forEach { it.coroutineContext.job.cancelAndJoin() } }
            ?: scopes.forEach { it.coroutineContext.job.cancel() }
    }
    server.shutdownNow()
    server.awaitTermination(STOP_TIMEOUT_MS, TimeUnit.MILLISECONDS)
}

private const val STOP_TIMEOUT_MS = 5_000L
