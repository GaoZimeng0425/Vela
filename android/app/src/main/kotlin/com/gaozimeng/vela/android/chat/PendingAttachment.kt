package com.gaozimeng.vela.android.chat

import kotlinx.serialization.Serializable

/** 随一句还没送到的话带的一个附件;和那句话一起存盘 */
@Serializable
data class PendingAttachment(
    /** client_upload_id,重传时原样带上;也是手机上那份拷贝的文件名 */
    val uploadId: String,
    /** 手机上原来的名字:重传永远报它,Mac 按同一个编号比名字与大小 */
    val name: String,
    val isImage: Boolean = false,
    val mimeType: String = "",
    /** 手机上私有目录里那份拷贝 */
    val path: String,
    /** Mac 回的编号;空 = 还没传上,或传过的那个已经不能用了 */
    val attachmentId: String = "",
    /** Mac 收拾过的名字,只给界面看;空 = 还没回过 */
    val shownName: String = "",
) {
    val label: String get() = shownName.ifEmpty { name }
}

/** 发一句话之前把附件传齐的结局 */
sealed interface Uploaded {
    /** 都有编号了 */
    data class Done(val attachments: List<PendingAttachment>) : Uploaded

    /** 再试也没用,或要用户先做点什么;原因照实给用户看 */
    data class Refused(val reason: String) : Uploaded

    /** 这会儿传不上,歇一下再来 */
    data object Later : Uploaded
}

/** 发件箱对附件要做的两件事 */
interface OutboxAttachments {
    /** 把这句话里还没有编号的附件传上去;[onProgress] 报传到几成(0 到 1) */
    suspend fun upload(
        item: PendingSend,
        onProgress: (Float) -> Unit,
    ): Uploaded

    /** 这几个用不着了:删掉手机上的拷贝;[unsent] 为真时(话没发出就删了)Mac 上传好的那份也不要了 */
    fun release(
        attachments: List<PendingAttachment>,
        unsent: Boolean,
    )

    /** 发件箱没接附件通道(测试):带附件的话照原样发 */
    object None : OutboxAttachments {
        override suspend fun upload(
            item: PendingSend,
            onProgress: (Float) -> Unit,
        ): Uploaded = Uploaded.Done(item.attachments)

        override fun release(
            attachments: List<PendingAttachment>,
            unsent: Boolean,
        ) = Unit
    }
}
