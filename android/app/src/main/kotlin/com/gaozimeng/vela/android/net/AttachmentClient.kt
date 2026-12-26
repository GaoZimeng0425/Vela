package com.gaozimeng.vela.android.net

import android.util.Log
import com.gaozimeng.vela.android.proto.AttachmentServiceGrpcKt
import com.gaozimeng.vela.android.proto.DiscardRequest
import com.gaozimeng.vela.android.proto.UploadHeader
import com.gaozimeng.vela.android.proto.UploadReply
import com.gaozimeng.vela.android.proto.UploadRequest
import com.google.protobuf.ByteString
import io.grpc.Status
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.buffer
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.io.IOException
import java.io.InputStream

/** 旧 Mac 不认得附件时给用户的那句 */
const val OLD_MAC_HINT = "更新 Mac 上的 Vela 后能发附件"

/** 附件服务从契约第几版起有 */
const val ATTACHMENT_REVISION = 2

/** 要传的一个文件 */
data class UploadSource(
    /** client_upload_id:每选一个文件一个,重传原样带上 */
    val uploadId: String,
    val name: String,
    val mimeType: String,
    val file: File,
    /** 读文件的口子;测试用它造「读到一半出错」 */
    val open: () -> InputStream = { file.inputStream() },
)

/** 传一个文件的结局 */
sealed interface UploadResult {
    data class Done(
        val attachmentId: String,
        /** Mac 收拾过的名字 */
        val name: String,
    ) : UploadResult

    /** 再试也没用,或要用户先做点什么 */
    data class Refused(val reason: String) : UploadResult

    /** 同一个编号另开了一次上传,这一次作废;不重试 */
    data object Superseded : UploadResult

    /** 没连着,或重试到了次数还不成 */
    data object Later : UploadResult
}

/**
 * 附件服务的两个调用。上传是客户端流:首条是头,之后一块不超过 [CHUNK_BYTES],边读边发;同时最多 [PARALLEL] 个。
 * 重试照 `common.proto` 的错误表:忙(too_many_requests)退避再试,断了、太慢用同一个编号从头传,都有次数上限。
 */
class AttachmentClient(
    private val session: StateFlow<RemoteSession?>,
    /** 现在连着的 Mac 的契约修订号;没连着是 null */
    private val macRevision: () -> Int?,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    private val backoffMs: Long = BACKOFF_MS,
    private val maxBackoffMs: Long = MAX_BACKOFF_MS,
) {
    private val slots = Semaphore(PARALLEL)

    fun macTooOld(): Boolean = macRevision()?.let { it < ATTACHMENT_REVISION } == true

    fun connected(): Boolean = session.value != null

    suspend fun upload(
        source: UploadSource,
        onProgress: (Float) -> Unit,
    ): UploadResult {
        var busy = 0
        var broken = 0
        var wait = backoffMs
        while (true) {
            val live = session.value ?: return UploadResult.Later
            if (macTooOld()) return UploadResult.Refused(OLD_MAC_HINT)
            if (!withContext(io) { source.file.isFile }) return UploadResult.Refused(UNREADABLE_HINT)
            var unreadable = false
            val failure =
                try {
                    val reply = slots.withPermit { attempt(live, source, onProgress) { unreadable = true } }
                    if (reply != null) return UploadResult.Done(reply.attachmentId, reply.name)
                    Status.DEADLINE_EXCEEDED to "upload_stalled"
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    val status = Status.fromThrowable(e)
                    status to errorReason(status, Status.trailersFromThrowable(e))
                }
            if (unreadable) return UploadResult.Refused(UNREADABLE_HINT)
            val (status, reason) = failure
            Log.w(TAG, "上传没成:${status.code} $reason")
            refusal(status, reason)?.let { return it }
            val retry = if (reason == "too_many_requests") ++busy < BUSY_TRIES else ++broken < BROKEN_TRIES
            if (!retry) return UploadResult.Later
            delay(wait)
            wait = (wait * 2).coerceAtMost(maxBackoffMs)
        }
    }

    /** 不用重试的几种;null = 可以再试 */
    private fun refusal(
        status: Status,
        reason: String,
    ): UploadResult? {
        val said = status.description.orEmpty().substringAfter(':', "").trim()
        return when {
            reason == "upload_superseded" -> UploadResult.Superseded
            reason == "attachment_too_large" -> UploadResult.Refused(TOO_LARGE_HINT)
            reason == "attachment_space_full" -> UploadResult.Refused(said.ifEmpty { "Mac 上等着发的附件满了,先发掉或删掉一些" })
            status.code == Status.Code.INVALID_ARGUMENT -> UploadResult.Refused(said.ifEmpty { "Mac 没收下这个文件" })
            status.code == Status.Code.UNIMPLEMENTED -> UploadResult.Refused(OLD_MAC_HINT)
            status.code == Status.Code.UNAUTHENTICATED || status.code == Status.Code.PERMISSION_DENIED -> UploadResult.Later
            else -> null
        }
    }

    /** 传一回;到点还没回音是 null */
    private suspend fun attempt(
        live: RemoteSession,
        source: UploadSource,
        onProgress: (Float) -> Unit,
        onUnreadable: () -> Unit,
    ): UploadReply? =
        withTimeoutOrNull(UPLOAD_LIMIT_MS) {
            AttachmentServiceGrpcKt
                .AttachmentServiceCoroutineStub(live.channel)
                .upload(parts(source, onProgress, onUnreadable), live.metadata())
        }

    /**
     * 一件的分块。读出错、被取消都从这里抛出去,调用随之取消,不会照常收尾:
     * 半截照常收尾的话,Mac 可能当成传完了
     */
    private fun parts(
        source: UploadSource,
        onProgress: (Float) -> Unit,
        onUnreadable: () -> Unit,
    ): Flow<UploadRequest> =
        flow {
            val size = source.file.length()
            val header =
                UploadHeader
                    .newBuilder()
                    .setClientUploadId(source.uploadId)
                    .setName(fitName(source.name))
                    .setMimeType(source.mimeType.takeIf { it.toByteArray().size <= MAX_MIME_BYTES }.orEmpty())
                    .setSizeBytes(size)
            emit(UploadRequest.newBuilder().setHeader(header).build())
            readingLocally(onUnreadable, source.open).use { input ->
                val buffer = ByteArray(CHUNK_BYTES)
                var sent = 0L
                while (true) {
                    val read = readingLocally(onUnreadable) { input.read(buffer) }
                    if (read < 0) break
                    if (read == 0) continue
                    emit(UploadRequest.newBuilder().setChunk(ByteString.copyFrom(buffer, 0, read)).build())
                    sent += read
                    onProgress(sent.toFloat() / size.coerceAtLeast(1))
                }
            }
        }
            // 不攒块:通道收得下一块才读下一块
            .buffer(Channel.RENDEZVOUS)
            .flowOn(io)

    /** 手机上打开、读这个文件出的错记下来:和网络不好分开,不重试 */
    private inline fun <T> readingLocally(
        onUnreadable: () -> Unit,
        read: () -> T,
    ): T =
        try {
            read()
        } catch (e: IOException) {
            onUnreadable()
            throw e
        } catch (e: SecurityException) {
            onUnreadable()
            throw e
        }

    /** 传好的那个不要了。没删成不要紧:Mac 上两小时后自己作废 */
    suspend fun discard(clientUploadId: String) {
        val live = session.value ?: return
        try {
            withTimeoutOrNull(DISCARD_LIMIT_MS) {
                AttachmentServiceGrpcKt
                    .AttachmentServiceCoroutineStub(live.channel)
                    .discard(DiscardRequest.newBuilder().setClientUploadId(clientUploadId).build(), live.metadata())
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "没删成:${Status.fromThrowable(e).code}")
        }
    }

    private companion object {
        const val CHUNK_BYTES = 256 * 1024
        const val PARALLEL = 2

        /** 忙的时候最多问几回、断了最多传几回 */
        const val BUSY_TRIES = 6
        const val BROKEN_TRIES = 3
        const val BACKOFF_MS = 1_000L
        const val MAX_BACKOFF_MS = 16_000L

        /** 一回最多等这么久:比 Mac 自己的 15 分钟长一点,它先说话 */
        const val UPLOAD_LIMIT_MS = 16 * 60_000L
        const val DISCARD_LIMIT_MS = 8_000L

        const val TAG = "VelaAttach"
    }
}

private const val UNREADABLE_HINT = "手机上这个文件读不到了,要再选一次"

/** 超过单个上限时给用户的那句 */
const val TOO_LARGE_HINT = "超过 50 MB,传不了"

/** 名字超过 [MAX_NAME_BYTES] 字节 Mac 不收:截短,后缀留着。同一个名字每回截得一样,重传对得上 */
internal fun fitName(name: String): String {
    if (name.toByteArray().size <= MAX_NAME_BYTES) return name
    val dot = name.lastIndexOf('.')
    val suffix = if (dot > 0 && name.length - dot <= MAX_SUFFIX) name.substring(dot) else ""
    var stem = name.dropLast(suffix.length)
    while ((stem + suffix).toByteArray().size > MAX_NAME_BYTES) {
        // 不从一个补充平面字符中间切开
        stem = stem.dropLast(if (stem.last().isLowSurrogate()) 2 else 1)
    }
    return stem + suffix
}

private const val MAX_NAME_BYTES = 4096
private const val MAX_MIME_BYTES = 255
private const val MAX_SUFFIX = 16
