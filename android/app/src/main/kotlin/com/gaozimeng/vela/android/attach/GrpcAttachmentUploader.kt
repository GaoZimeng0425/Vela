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
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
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
) : AttachmentUploader,
    OutboxAttachments {
    private val _state = MutableStateFlow<List<DraftAttachment>>(emptyList())
    override val state: StateFlow<List<DraftAttachment>> = _state.asStateFlow()

    /** 拷进来了的那几个,按草稿编号 */
    private val copies = ConcurrentHashMap<String, PendingAttachment>()
    private val jobs = ConcurrentHashMap<String, Job>()

    override fun add(uris: List<Uri>) {
        uris.forEach { uri ->
            val id = UUID.randomUUID().toString()
            val draft = DraftAttachment(id, uri, uri.lastPathSegment.orEmpty(), isImage = false, state = UploadState.Uploading(0f))
            _state.update { it + draft }
            run(id) { take(id, uri) }
        }
    }

    override fun remove(id: String) {
        jobs.remove(id)?.cancel()
        _state.update { drafts -> drafts.filterNot { it.id == id } }
        val copy = copies.remove(id)
        files.delete(id)
        if (copy != null && copy.attachmentId.isNotEmpty()) scope.launch { client.discard(copy.attachmentId) }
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
        _state.update { drafts -> drafts.filterNot { it.id in ids } }
    }

    /** 随这句话走的那几个,按给的次序;[consume] 之前调 */
    fun handOff(ids: List<String>): List<PendingAttachment> = ids.mapNotNull { copies[it] }

    /** 换了 Mac、解除配对:草稿与拷贝都不留 */
    fun forget() {
        jobs.values.forEach { it.cancel() }
        jobs.clear()
        copies.clear()
        _state.value = emptyList()
        files.clear()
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
                when (val result = client.upload(attachment.source(), report)) {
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
        attachments.forEach { files.delete(it.uploadId) }
        if (!unsent) return
        attachments.filter { it.attachmentId.isNotEmpty() }.forEach { scope.launch { client.discard(it.attachmentId) } }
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
        val imported = withContext(io) { files.import(id, uri) }
        // 拷的时候被移除了:别把文件留下
        if (_state.value.none { it.id == id }) return files.delete(id)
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
