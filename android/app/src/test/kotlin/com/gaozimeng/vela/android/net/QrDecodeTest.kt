package com.gaozimeng.vela.android.net

import com.gaozimeng.vela.android.data.PairParseOutcome
import com.gaozimeng.vela.android.data.parsePairPayload
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.EncodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.Result
import com.google.zxing.ResultMetadataType
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeWriter
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.charset.Charset

/** 不经摄像头:把配对码画成二维码的亮度图,按四个方向解码,都得读回原文 */
class QrDecodeTest {
    private val token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

    private val asciiPairCode = """{"host":"100.119.43.15","name":"Test Mac","port":7791,"token":"$token","v":1}"""

    /** 两个地址的配对码,与 Mac 端 `PairPayloadTests.goldenWithHosts` 同一份字面量;录下来的那张码(见下)载的就是它 */
    private val pairCodeWithHosts =
        """{"host":"192.168.56.114","hosts":["192.168.56.114:7791","172.28.96.235:7791"],""" +
            """"name":"测试的 Mac","port":7791,"token":"$token","v":1}"""

    /** 仓库根下的相对路径:Mac 端用系统出码器录的配对码样例——配对码原文,和码的模块图 */
    private val fixturePath = "proto/vela/remote/v1/testdata/pairing-code.json"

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

    /**
     * Mac 出的码是 UTF-8、不带字符集声明:中文的机器名由 zxing 自己猜字符集就读得对,不用另解
     * (造码时指明 UTF-8 才造得出带中文的码)
     */
    @Test
    fun aCodeWithAChineseNameIsReadAsUtf8() {
        val json = """{"host":"100.119.43.15","name":"测试的 Mac","port":7791,"token":"$token","v":1}"""

        assertEquals(json, QrDecode.decode(qrPlane(json, 257, Charsets.UTF_8)))
    }

    /** 别的码不是 UTF-8 时(这里是 Latin-1 的「café」)照 zxing 猜的字符集读,不读坏 */
    @Test
    fun aCodeThatIsNotUtf8IsReadWithTheGuessedCharset() {
        assertEquals("café", QrDecode.decode(qrPlane("café", 145)))
    }

    /** 纯数字的码不走字节模式,读 zxing 给的文本 */
    @Test
    fun aNumericCodeIsReadAsIs() {
        assertEquals("12345678901234567890", QrDecode.decode(qrPlane("12345678901234567890", 145)))
    }

    /**
     * 跨端对账:Mac 端用系统的出码器录的一张码(`PhoneSettingsWiringTests`,样例里是码的模块图),这里铺成亮度图读回来得是原文。
     * 系统出码器出的是混合模式的码:地址清单 `192.168.56.114:7791` 这种连续的数字、字母数字单独成段,不是字节模式;
     * zxing 只把字节模式的段放进元数据,2026-12-22 之前 `QrDecode.decode` 只拼它,地址读成空串、令牌里的连续数字
     * 被吃掉,真机「扫码没连上」就是它。zxing 自己的出码器只出字节模式的码,造不出这种码,所以只能录系统的
     */
    @Test
    fun aCodeTheMacMadeKeepsTheAddressesAndTheWholeToken() {
        val (payload, plane) = recordedMacCode()

        assertEquals(payload, QrDecode.decode(plane))
        assertEquals("样例里的原文和测试各持的同一份配对码对不上", pairCodeWithHosts, payload)
        val outcome = parsePairPayload(payload)
        val pairing = (outcome as? PairParseOutcome.Ok)?.pairing ?: error("样例里的码不是配对码:$outcome")
        assertEquals(listOf("192.168.56.114:7791", "172.28.96.235:7791"), pairing.hosts)
        assertEquals(token, pairing.token)
    }

    /**
     * 上面那张样例得还是混合模式的码:系统出码器哪天只出字节模式了,那张码就守不住原来那个问题(只拼字节段也读得对),
     * 测试却照样绿。所以这里数一遍:字节模式的字节数得少于原文
     */
    @Test
    fun theRecordedCodeIsStillAMixedModeCode() {
        val (payload, plane) = recordedMacCode()

        @Suppress("UNCHECKED_CAST")
        val segments = rawResult(plane).resultMetadata?.get(ResultMetadataType.BYTE_SEGMENTS) as? List<ByteArray>
        val byteModeBytes = segments?.sumOf { it.size } ?: 0
        val originalBytes = payload.toByteArray(Charsets.UTF_8).size

        assertTrue(
            "样例里字节模式共 $byteModeBytes 字节,原文 $originalBytes 字节:差得越多,别的模式的段越多;相等就不是混合模式了",
            byteModeBytes < originalBytes,
        )
    }

    /** 从测试进程的工作目录往上找,直到仓库根 */
    private fun locate(path: String): File {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        while (dir != null) {
            val candidate = File(dir, path)
            if (candidate.isFile) return candidate
            dir = dir.parentFile
        }
        error("找不到 $path(从 ${System.getProperty("user.dir")} 往上找过)")
    }

    /** 读样例:配对码原文,和照 Retina 屏上的画法铺成的亮度图 */
    private fun recordedMacCode(): Pair<String, YPlane> {
        val tree = Json.parseToJsonElement(locate(fixturePath).readText()).jsonObject
        val payload = tree.getValue("payload").jsonPrimitive.content
        val rows = tree.getValue("modules").jsonArray.map { it.jsonPrimitive.content }
        return payload to luminanceOf(rows)
    }

    /**
     * 模块图铺成亮度图:每个模块 6 个像素、四周留 4 个模块的静区(Mac 的「手机」页在 Retina 屏上就是 6 个像素一个模块),
     * 黑模块 0、白底 255
     */
    private fun luminanceOf(rows: List<String>): YPlane {
        val unit = 6
        val margin = 4 * unit
        val total = (rows.size + 8) * unit
        val data = ByteArray(total * total) { 255.toByte() }
        for (y in rows.indices) {
            for (x in rows[y].indices) {
                if (rows[y][x] != '#') continue
                for (dy in 0 until unit) {
                    for (dx in 0 until unit) {
                        data[(margin + y * unit + dy) * total + margin + x * unit + dx] = 0
                    }
                }
            }
        }
        return YPlane(data, total, total, total)
    }

    /** 只为看元数据:按 QrDecode 同样的提示解码,拿到 zxing 的解码结果本身 */
    private fun rawResult(plane: YPlane): Result =
        MultiFormatReader()
            .apply {
                setHints(
                    mapOf(
                        DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                        DecodeHintType.TRY_HARDER to true,
                    ),
                )
            }
            .decode(
                BinaryBitmap(
                    HybridBinarizer(
                        PlanarYUVLuminanceSource(plane.data, plane.stride, plane.height, 0, 0, plane.width, plane.height, false),
                    ),
                ),
            )

    /** 一张正方形的亮度图:黑模块 0、白底 255,四周留 4 个模块的静区。`charset` 是造码用的字符集 */
    private fun qrPlane(text: String, size: Int, charset: Charset = Charsets.ISO_8859_1): YPlane {
        val matrix =
            QRCodeWriter().encode(
                text,
                BarcodeFormat.QR_CODE,
                size,
                size,
                mapOf(
                    EncodeHintType.MARGIN to 4,
                    EncodeHintType.ERROR_CORRECTION to ErrorCorrectionLevel.M,
                    EncodeHintType.CHARACTER_SET to charset.name(),
                ),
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
