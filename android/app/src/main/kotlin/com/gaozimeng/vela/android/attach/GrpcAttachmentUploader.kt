package com.gaozimeng.vela.android.attach

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import com.gaozimeng.vela.android.chat.OutboxAttachments
import com.gaozimeng.vela.android.chat.PendingAttachment
import com.gaozimeng.vela.android.chat.PendingSend
import com.gaozimeng.vela.android.chat.Uploaded
import com.gaozimeng.vela.android.net.AttachmentClient
import com.gaozimeng.vela.android.net.OLD_MAC_HINT
import com.gaozimeng.vela.android.net.TOO_LARGE_HINT
import com.gaozimeng.vela.android.net.UploadResult
import com.gaozimeng.vela.android.net.UploadSource
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/** 选中的那个地址是什么 */
data class Described(
    val name: String,
    val mimeType: String,
    val isImage: Boolean,
)

fun describeUri(
    context: Context,
    uri: Uri,
): Described {
    val name =
        runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        }.getOrNull() ?: uri.lastPathSegment.orEmpty()
    val mime = runCatching { context.contentResolver.getType(uri) }.getOrNull().orEmpty()
    return Described(name, mime, mime.startsWith("image/"))
}

/**
 * 附件的真实现:选了就拷一份进私有目录([AttachmentFiles]),连着就先传([AttachmentClient]);
 * 没连着的算准备好了,随话排进发件箱,发的时候再传([upload])。
 */
class GrpcAttachmentUploader(
    private val scope: CoroutineScope,
    private val files: AttachmentFiles,
    private val client: AttachmentClient,
    private val describe: (Uri) -> Described,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /** 现在或上次连着的那台 Mac 的契约修订号;从没连上过是 null。没连着时给不给附件入口看它 */
    val macRevision: StateFlow<Int?> = MutableStateFlow(null),
    /** 草稿用不着这个地址了:是自己拍的照片就删掉。在 [io] 上调 */
    private val dispose: (Uri) -> Unit = {},
) : AttachmentUploader,
    OutboxAttachments {
    /** 同时最多拷这么几件:卡住一两个来源,后选的照样往下走 */
    private val copying = Semaphore(COPIES)

    private val _state = MutableStateFlow<List<DraftAttachment>>(emptyList())
    override val state: StateFlow<List<DraftAttachment>> = _state.asStateFlow()

    /** 拷进来了的那几个,按草稿编号 */
    private val copies = ConcurrentHashMap<String, PendingAttachment>()
    private val jobs = ConcurrentHashMap<String, Job>()

    /** 发件箱正在传的那几件;和草稿的 [jobs] 分开,免得 [consume] 把它停掉 */
    private val sending = ConcurrentHashMap<String, Job>()

    override fun add(uris: List<Uri>) {
        uris.forEach { uri ->
            val id = UUID.randomUUID().toString()
            val draft = DraftAttachment(id, uri, uri.lastPathSegment.orEmpty(), isImage = false, state = UploadState.Uploading(0f))
            _state.update { it + draft }
            run(id) { take(id, uri) }
        }
    }

    override fun remove(id: String) {
        val job = jobs.remove(id)?.also { it.cancel() }
        val draft = _state.value.firstOrNull { it.id == id }
        _state.update { drafts -> drafts.filterNot { it.id == id } }
        val started = copies.remove(id) != null
        onDisk {
            files.delete(id)
            draft?.let { dispose(it.uri) }
        }
        if (started) discardAfter(job, id)
    }

    override fun retry(id: String) {
        val draft = _state.value.firstOrNull { it.id == id } ?: return
        change(id) { it.copy(state = UploadState.Uploading(0f)) }
        run(id) { if (copies.containsKey(id)) send(id) else take(id, draft.uri) }
    }

    /** 已经交给发件箱的从草稿里拿掉,文件留着 */
    override fun consume(ids: Set<String>) {
        ids.forEach {
            jobs.remove(it)?.cancel()
            copies.remove(it)
        }
        val gone = _state.value.filter { it.id in ids }
        _state.update { drafts -> drafts.filterNot { it.id in ids } }
        onDisk { gone.forEach { dispose(it.uri) } }
    }

    /** 随这句话走的那几个,按给的次序;[consume] 之前调 */
    fun handOff(ids: List<String>): List<PendingAttachment> = ids.mapNotNull { copies[it] }

    /** 换了 Mac、解除配对:草稿与拷贝都不留 */
    fun forget() {
        jobs.values.forEach { it.cancel() }
        jobs.clear()
        copies.clear()
        val gone = _state.value
        _state.value = emptyList()
        onDisk {
            files.clear()
            gone.forEach { dispose(it.uri) }
        }
    }

    override suspend fun upload(
        item: PendingSend,
        onProgress: (Float) -> Unit,
    ): Uploaded {
        if (client.macTooOld()) return Uploaded.Refused(OLD_MAC_HINT)
        // 进度按字节算:各件大小差得远
        val sizes = withContext(io) { item.attachments.map { File(it.path).length() } }
        val total = sizes.sum().coerceAtLeast(1)
        var before = 0L
        var percent = -1
        val done = mutableListOf<PendingAttachment>()
        for ((index, attachment) in item.attachments.withIndex()) {
            val size = sizes[index]
            if (attachment.attachmentId.isNotEmpty()) {
                done += attachment
            } else {
                val report: (Float) -> Unit = { part ->
                    val now = ((before + size * part) * PERCENT / total).toInt()
                    if (now > percent) {
                        percent = now
                        onProgress(now / PERCENT.toFloat())
                    }
                }
                val result =
                    coroutineScope {
                        sending[attachment.uploadId] = coroutineContext.job
                        client.upload(attachment.source(), report)
                    }
                sending.remove(attachment.uploadId)
                when (result) {
                    is UploadResult.Done -> done += attachment.copy(attachmentId = result.attachmentId, shownName = result.name)
                    is UploadResult.Refused -> return Uploaded.Refused("${attachment.label}:${result.reason}")
                    UploadResult.Superseded, UploadResult.Later -> return Uploaded.Later
                }
            }
            before += size
        }
        return Uploaded.Done(done)
    }

    override fun release(
        attachments: List<PendingAttachment>,
        unsent: Boolean,
    ) {
        onDisk { attachments.forEach { files.delete(it.uploadId) } }
        if (!unsent) return
        attachments.forEach { discardAfter(sending.remove(it.uploadId), it.uploadId) }
    }

    /** 先把那次上传停下,再让 Mac 扔掉:按手机自己的编号,没收到过回执的也扔得掉 */
    private fun discardAfter(
        running: Job?,
        uploadId: String,
    ) {
        scope.launch {
            running?.cancelAndJoin()
            client.discard(uploadId)
        }
    }

    private fun onDisk(work: () -> Unit) {
        scope.launch(io) { work() }
    }

    /**
     * 拷一份进来。读来源的那一下可能一直不返回、也取消不掉,所以放在外面读、这里只等结果:
     * 移除时马上撒手,名额、额度与文件当场收回
     */
    private suspend fun import(
        id: String,
        uri: Uri,
    ): AttachmentFiles.Imported =
        copying.withPermit {
            try {
                scope.async(io) { files.import(id, uri) }.await()
            } catch (e: CancellationException) {
                withContext(NonCancellable + io) { files.delete(id) }
                throw e
            }
        }

    private fun run(
        id: String,
        work: suspend () -> Unit,
    ) {
        val job = scope.launch(start = CoroutineStart.LAZY) { work() }
        jobs.put(id, job)?.cancel()
        job.start()
    }

    private suspend fun take(
        id: String,
        uri: Uri,
    ) {
        val what = withContext(io) { describe(uri) }
        change(id) { it.copy(name = what.name, isImage = what.isImage) }
        val imported = import(id, uri)
        when (imported) {
            is AttachmentFiles.Imported.Ok -> {
                copies[id] = PendingAttachment(id, what.name, what.isImage, what.mimeType, imported.file.path)
                send(id)
            }

            AttachmentFiles.Imported.TooLarge -> fail(id, TOO_LARGE_HINT)

            AttachmentFiles.Imported.NoRoom -> fail(id, "手机上等着发的附件太多了,先发掉或删掉一些")

            AttachmentFiles.Imported.Unreadable -> fail(id, "读不到这个文件,要再选一次")
        }
    }

    private suspend fun send(id: String) {
        val copy = copies[id] ?: return
        val result = client.upload(copy.source()) { done -> change(id) { it.copy(state = UploadState.Uploading(done)) } }
        kotlin.coroutines.coroutineContext.ensureActive()
        when (result) {
            is UploadResult.Done -> {
                copies[id] = copy.copy(attachmentId = result.attachmentId, shownName = result.name)
                change(id) { it.copy(name = result.name, state = UploadState.Ready) }
            }

            is UploadResult.Refused -> fail(id, result.reason)

            UploadResult.Superseded -> fail(id, "这次上传作废了,点一下重试")

            // 断了线的不算失败:排进发件箱,连上再传
            UploadResult.Later ->
                if (client.connected()) fail(id, "网络不稳,没传上") else change(id) { it.copy(state = UploadState.Ready) }
        }
    }

    private fun PendingAttachment.source() = UploadSource(uploadId, name, mimeType, files.file(uploadId))

    private fun fail(
        id: String,
        reason: String,
    ) = change(id) { it.copy(state = UploadState.Failed(reason)) }

    private fun change(
        id: String,
        edit: (DraftAttachment) -> DraftAttachment,
    ) = _state.update { drafts -> drafts.map { if (it.id == id) edit(it) else it } }
}

private const val PERCENT = 100
private const val COPIES = 4
