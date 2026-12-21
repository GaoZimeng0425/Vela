package com.gaozimeng.vela.android.net

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.Result
import com.google.zxing.ResultMetadataType
import com.google.zxing.common.HybridBinarizer
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

/**
 * Y 平面(相机亮度图)的旋转与 QR 解码(自 herdr 的 QrDecode.kt 搬来,只改了 [textOf] 一处)。不依赖 Android,可以单测。
 *
 * 旋转语义对齐 CameraX `ImageProxy.imageInfo.rotationDegrees`:顺时针转这么多度之后图像才是正的,
 * 所以 [rotateCw] 一律顺时针。
 */
data class YPlane(val data: ByteArray, val width: Int, val height: Int, val stride: Int)

object QrDecode {
    /** 顺时针旋转 90 / 180 / 270(其余角度原样返回) */
    fun rotateCw(plane: YPlane, degrees: Int): YPlane {
        val (data, w, h, stride) = plane
        return when (((degrees % 360) + 360) % 360) {
            90 -> {
                // (x, y) -> (h-1-y, x):新图宽 h 高 w,紧凑无 padding
                val out = ByteArray(data.size)
                for (y in 0 until h) {
                    for (x in 0 until w) {
                        out[x * h + (h - 1 - y)] = data[y * stride + x]
                    }
                }
                YPlane(out, h, w, h)
            }

            180 -> {
                val out = ByteArray(data.size)
                for (y in 0 until h) {
                    for (x in 0 until w) {
                        out[(h - 1 - y) * stride + (w - 1 - x)] = data[y * stride + x]
                    }
                }
                YPlane(out, w, h, stride)
            }

            270 -> {
                // (x, y) -> (y, w-1-x):新图宽 h 高 w,紧凑无 padding
                val out = ByteArray(data.size)
                for (y in 0 until h) {
                    for (x in 0 until w) {
                        out[y + (w - 1 - x) * h] = data[y * stride + x]
                    }
                }
                YPlane(out, h, w, h)
            }

            else -> plane
        }
    }

    /** QR 解码;没对准码(NotFoundException)是常态,返回 null 不抛。只在一个线程上用(扫码页用单线程 executor) */
    fun decode(plane: YPlane): String? {
        val source =
            PlanarYUVLuminanceSource(plane.data, plane.stride, plane.height, 0, 0, plane.width, plane.height, false)
        return try {
            textOf(reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))))
        } catch (_: NotFoundException) {
            null
        } finally {
            reader.reset()
        }
    }

    /**
     * 码里的字。Mac 出的码是 UTF-8,而 zxing 猜字符集只猜得到 ISO-8859-1:字节模式的内容先按 UTF-8 严格解一遍
     * (中文的机器名才读得对);解不出来,或者不是字节模式(纯数字、纯字母的码),才用 zxing 猜的。
     * 这是相对 herdr 原版改的唯一一处
     */
    internal fun textOf(result: Result): String {
        // 字节模式的码把原始字节段放在元数据里;别的模式(纯数字、纯字母)没有这一项
        @Suppress("UNCHECKED_CAST")
        val segments = result.resultMetadata?.get(ResultMetadataType.BYTE_SEGMENTS) as? List<ByteArray>
        val bytes = segments?.flatMap { it.asIterable() }?.toByteArray() ?: ByteArray(0)
        if (bytes.isEmpty()) return result.text
        return try {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).decode(ByteBuffer.wrap(bytes)).toString()
        } catch (_: CharacterCodingException) {
            result.text
        }
    }

    private val reader =
        MultiFormatReader().apply {
            setHints(
                mapOf(
                    DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
                    DecodeHintType.TRY_HARDER to true,
                ),
            )
        }
}
