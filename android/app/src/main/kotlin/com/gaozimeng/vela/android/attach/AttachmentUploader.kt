package com.gaozimeng.vela.android.attach

import android.net.Uri
import kotlinx.coroutines.flow.StateFlow

/** 草稿里的一个附件 */
data class DraftAttachment(
    val id: String,
    val uri: Uri,
    /** 显示用的文件名 */
    val name: String,
    val isImage: Boolean,
    val state: UploadState,
)

/** 一个附件传到哪了 */
sealed interface UploadState {
    /** [progress] 0 到 1 */
    data class Uploading(val progress: Float) : UploadState

    data object Ready : UploadState

    /** [reason] 是给人看的一句话(传断了、文件读不了) */
    data class Failed(val reason: String) : UploadState
}

/**
 * 输入条要附件通道做的事。草稿里有哪几个附件以 [state] 为准,由实现方持有(进程级,转屏、切后台都在);
 * 进程被系统收走之后,输入条拿存下的 uri 再 [add] 一遍,读不了的由输入条直说。
 */
interface AttachmentUploader {
    val state: StateFlow<List<DraftAttachment>>

    /** 加进草稿并开始传。读不了的以 [UploadState.Failed] 出现在 [state] 里,不静默丢 */
    fun add(uris: List<Uri>)

    /** 用户拿掉一个:停传,传上去的作废 */
    fun remove(id: String)

    /** 失败的那个再传一次 */
    fun retry(id: String)

    /** 这几个已经跟着一句话发出去了:从草稿里拿掉,传上去的留着 */
    fun consume(ids: Set<String>)
}

/** 「+」菜单里附件那三项给不给 */
enum class AttachmentOffer {
    Offered,

    /** 连着的 Mac 太旧:不给,菜单里说一句为什么 */
    OldMac,

    /** 没连着,不知道 Mac 认不认:不给也不说 */
    Hidden,
}

/** 附件通道接上时输入条要的几样。没接上(null)时「照片」「拍照」「文件」不显示 */
class ComposerAttachments(
    val uploader: AttachmentUploader,
    val offer: AttachmentOffer = AttachmentOffer.Offered,
    /** 带附件的一句话发出去(字可能是空的);只会带准备好了的。发完输入条调 [AttachmentUploader.consume] */
    val send: (String, List<DraftAttachment>) -> Unit,
)

/** 一句话最多带几个(照 Mac) */
const val MAX_ATTACHMENTS = 10

/** 这次挑的里面能收哪几个:同一个不重复加,合计不超过 [MAX_ATTACHMENTS]。[overflow] = 有超出上限没收的 */
data class Admission(
    val accepted: List<Uri>,
    val overflow: Boolean,
)

fun admit(
    current: List<DraftAttachment>,
    picked: List<Uri>,
): Admission {
    val fresh = picked.distinct().filterNot { uri -> current.any { it.uri == uri } }
    val room = (MAX_ATTACHMENTS - current.size).coerceAtLeast(0)
    return Admission(fresh.take(room), fresh.size > room)
}

/** 现在为什么发不出去;null = 能发 */
fun sendBlocker(attachments: List<DraftAttachment>): String? {
    if (attachments.any { it.state is UploadState.Uploading }) return "附件还在传,传完才能发"
    // 几个没传上就几个都写原因:块上只放得下「重试」
    val failures = attachments.mapNotNull { item -> (item.state as? UploadState.Failed)?.let { item.name to it.reason } }
    if (failures.isEmpty()) return null
    val why = failures.filter { it.second.isNotEmpty() }.joinToString(";") { "${it.first} 没传上:${it.second}" }
    return "${why.ifEmpty { "有附件没传上" }}。重试或移除后再发"
}
