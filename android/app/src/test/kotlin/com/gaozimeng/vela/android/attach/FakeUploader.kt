package com.gaozimeng.vela.android.attach

import android.net.Uri
import kotlinx.coroutines.flow.MutableStateFlow

/** 附件通道的假实现:状态由测试摆,调过什么记下来 */
internal class FakeUploader(
    initial: List<DraftAttachment> = emptyList(),
) : AttachmentUploader {
    override val state = MutableStateFlow(initial)
    val added = mutableListOf<Uri>()
    val removed = mutableListOf<String>()
    val retried = mutableListOf<String>()

    override fun add(uris: List<Uri>) {
        added += uris
        state.value += uris.map { draft(it.toString(), UploadState.Uploading(0f), uri = it) }
    }

    override fun remove(id: String) {
        removed += id
        state.value = state.value.filterNot { it.id == id }
    }

    override fun retry(id: String) {
        retried += id
    }

    override fun consume(ids: Set<String>) {
        state.value = state.value.filterNot { it.id in ids }
    }

    companion object {
        fun draft(
            id: String,
            state: UploadState = UploadState.Ready,
            isImage: Boolean = false,
            uri: Uri = Uri.parse("content://fake/$id"),
        ) = DraftAttachment(id = id, uri = uri, name = "$id.pdf", isImage = isImage, state = state)
    }
}
