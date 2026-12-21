package com.gaozimeng.vela.android.net

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.Result
import com.google.zxing.ResultMetadataType
import com.google.zxing.ResultPoint
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** 不经摄像头:把配对码画成二维码的亮度图,按四个方向解码,都得读回原文 */
class QrDecodeTest {
    private val token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    /** zxing 默认按 ISO-8859-1 造码,中文的机器名在造码时就被换成「?」,所以这条样例只用 ASCII */
    private val asciiPairCode = """{"host":"100.119.43.15","name":"Test Mac","port":7791,"token":"$token","v":1}"""

    @Test
    fun readsTheCodeBackFromEveryRotation() {
        val upright = qrPlane(asciiPairCode, 257)

        for (rotation in listOf(0, 90, 180, 270)) {
            assertEquals("转了 $rotation 度", asciiPairCode, QrDecode.decode(QrDecode.rotateCw(upright, rotation)))
        }
    }

    @Test
    fun rotationKeepsEveryPixel() {
        val plane = YPlane(ByteArray(3 * 4) { it.toByte() }, width = 3, height = 4, stride = 3)

        val turned = QrDecode.rotateCw(plane, 90)

        assertEquals(4, turned.width)
        assertEquals(3, turned.height)
        assertEquals(4, turned.stride)
        assertEquals(3 * 4, turned.data.size)
        assertEquals(plane.data.toSet(), turned.data.toSet())
    }

    @Test
    fun aBlankFrameHasNoCode() {
        assertNull(QrDecode.decode(YPlane(ByteArray(64 * 64) { 128.toByte() }, 64, 64, 64)))
    }

    /** 别的码不是 UTF-8 时(这里是 Latin-1 的「café」)照 zxing 猜的字符集读,不读坏 */
    @Test
    fun aCodeThatIsNotUtf8FallsBackToTheGuessedCharset() {
        assertEquals("café", QrDecode.decode(qrPlane("café", 145)))
    }

    /** 纯数字的码不走字节模式,没有字节段,读 zxing 给的文本 */
    @Test
    fun aNumericCodeIsReadAsIs() {
        assertEquals("12345678901234567890", QrDecode.decode(qrPlane("12345678901234567890", 145)))
    }

    /**
     * Mac 的「手机」页用系统出码:UTF-8 的字节,不带字符集声明。zxing 读这种码按 ISO-8859-1 猜,中文的机器名读成乱码;
     * 字节段按 UTF-8 严格解才对。zxing 自己造不出这种码(中文在造码时就被换成「?」),所以手搭一个解码结果
     */
    @Test
    fun aUtf8CodeWithoutACharsetDeclarationIsReadAsUtf8() {
        val json = """{"host":"100.119.43.15","name":"测试的 Mac","port":7791,"token":"$token","v":1}"""
        val result = qrResult(text = mojibakeOf(json), bytes = listOf(json.toByteArray(Charsets.UTF_8)))

        assertEquals(json, QrDecode.textOf(result))
    }

    @Test
    fun textOfFallsBackWhenThereAreNoBytesOrTheyAreNotUtf8() {
        assertEquals("12345678901234567890", QrDecode.textOf(qrResult("12345678901234567890", emptyList())))
        assertEquals("café", QrDecode.textOf(qrResult("café", listOf("café".toByteArray(Charsets.ISO_8859_1)))))
    }

    private fun qrResult(text: String, bytes: List<ByteArray>): Result =
        Result(text, ByteArray(0), arrayOf<ResultPoint>(), BarcodeFormat.QR_CODE).apply {
            if (bytes.isNotEmpty()) putMetadata(ResultMetadataType.BYTE_SEGMENTS, bytes)
        }

    /** 把 UTF-8 的字节按 ISO-8859-1 读出来:zxing 猜错字符集时给的就是这种文本 */
    private fun mojibakeOf(text: String): String = String(text.toByteArray(Charsets.UTF_8), Charsets.ISO_8859_1)

    /** 一张正方形的亮度图:黑模块 0、白底 255,四周留 4 个模块的静区 */
    private fun qrPlane(text: String, size: Int): YPlane {
        val matrix =
            QRCodeWriter().encode(
                text,
                BarcodeFormat.QR_CODE,
                size,
                size,
                mapOf(EncodeHintType.MARGIN to 4, EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M),
            )
        val data = ByteArray(size * size)
        for (y in 0 until size) {
            for (x in 0 until size) {
                data[y * size + x] = if (matrix[x, y]) 0.toByte() else 255.toByte()
            }
        }
        return YPlane(data, size, size, size)
    }
}
