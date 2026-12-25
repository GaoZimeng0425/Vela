package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.proto.AttachmentKind
import com.gaozimeng.vela.android.proto.DiscardRequest
import com.gaozimeng.vela.android.proto.Row
import com.gaozimeng.vela.android.proto.SendRequest
import com.gaozimeng.vela.android.proto.UploadReply
import com.gaozimeng.vela.android.proto.UploadRequest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Base64

/**
 * 跨端对账(proto/vela/remote/v1/testdata/attachments.json):附件与消息时刻的各种消息,Mac 端的 AttachmentSampleTests 生成、
 * 不手改。这里读每条的 base64,核字段编号与含义两端一致(ADR-0036 第 7 节)。
 */
class AttachmentSampleTest {
    private val fixturePath = "proto/vela/remote/v1/testdata/attachments.json"

    private val samples: Map<String, ByteArray> by lazy {
        val file =
            generateSequence(File(System.getProperty("user.dir") ?: ".").absoluteFile) { it.parentFile }
                .map { File(it, fixturePath) }
                .first { it.isFile }
        Json.parseToJsonElement(file.readText()).jsonObject.getValue("messages").jsonArray.map { it.jsonObject }.associate {
            it.getValue("name").jsonPrimitive.content to
                Base64.getDecoder().decode(it.getValue("message_b64").jsonPrimitive.content)
        }
    }

    @Test
    fun uploadMessagesReadBack() {
        val header = UploadRequest.parseFrom(samples.getValue("upload_header"))
        assertEquals(UploadRequest.PartCase.HEADER, header.partCase)
        assertEquals("IMG_0412.jpg", header.header.name)
        assertEquals("image/jpeg", header.header.mimeType)
        assertEquals(2_481_152L, header.header.sizeBytes)
        val chunk = UploadRequest.parseFrom(samples.getValue("upload_chunk"))
        assertEquals(UploadRequest.PartCase.CHUNK, chunk.partCase)
        assertEquals(4, chunk.chunk.size())
        val reply = UploadReply.parseFrom(samples.getValue("upload_reply"))
        assertEquals("att-1", reply.attachmentId)
        assertEquals(AttachmentKind.ATTACHMENT_KIND_IMAGE, reply.kind)
        val send = SendRequest.parseFrom(samples.getValue("send_only_attachments"))
        assertEquals("", send.text)
        assertEquals(listOf("att-1", "att-2"), send.attachmentIdsList)
    }

    @Test
    fun discardTakesEitherId() {
        val stored = DiscardRequest.parseFrom(samples.getValue("discard_by_attachment_id"))
        assertEquals(DiscardRequest.TargetCase.ATTACHMENT_ID, stored.targetCase)
        assertEquals("att-1", stored.attachmentId)
        val unknown = DiscardRequest.parseFrom(samples.getValue("discard_by_client_upload_id"))
        assertEquals(DiscardRequest.TargetCase.CLIENT_UPLOAD_ID, unknown.targetCase)
        assertEquals("5f0c1b9e-2f7a-4a57-9b35-2d6f0f3a1c11", unknown.clientUploadId)
    }

    @Test
    fun rowsCarryAttachmentsAndTime() {
        val both = Row.parseFrom(samples.getValue("row_text_and_attachments"))
        assertEquals("看看这两样", both.user.plainText)
        assertEquals(listOf("IMG_0412.jpg", "报价单.pdf"), both.user.attachmentsList.map { it.name })
        assertEquals(listOf("thumb-photo", ""), both.user.attachmentsList.map { it.thumbnailId })
        assertEquals(1_798_180_325_250L, both.timeMs)
        val only = Row.parseFrom(samples.getValue("row_only_attachments"))
        assertTrue(only.user.plainText.isEmpty() && only.user.attachmentsCount == 1)
        assertEquals(1_798_180_329_250L, Row.parseFrom(samples.getValue("row_reply_with_time")).timeMs)
    }
}
