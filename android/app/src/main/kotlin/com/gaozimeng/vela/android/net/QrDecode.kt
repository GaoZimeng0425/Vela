package com.gaozimeng.vela.android.net

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.MultiFormatReader
import com.google.zxing.NotFoundException
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer

/**
 * Y 平面(相机亮度图)的旋转与 QR 解码(自 herdr 的 QrDecode.kt 搬来)。不依赖 Android,可以单测。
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

    /**
     * QR 解码,读的是整段;没对准码(NotFoundException)是常态,返回 null 不抛。只在一个线程上用(扫码页用单线程 executor)。
     *
     * 必须读整段、不能只拼字节模式的段:Mac 的「手机」页用系统出码器出的是混合模式的码——连续的数字、字母数字
     * (`192.168.56.114:7791` 这种)单独成段,用数字 / 字母数字模式编码,其余才是字节模式。zxing 只把字节模式的段
     * 放进元数据 `BYTE_SEGMENTS`,2026-12-22 之前这里只拼它(为的是把中文的机器名按 UTF-8 读对),地址清单读成空串、
     * 令牌里的连续数字也被吃掉,真机上「扫码没连上」就是它。中文交给 zxing 自己猜字符集就读得对(实测带重音的
     * 拉丁字母、单个与多个汉字都对,Latin-1 的码也照旧读对),不用另解。
     * Mac 端用系统解码器读回自己的码读的是整段,它那边的自证抓不到,靠跨端的样例
     * `proto/vela/remote/v1/testdata/pairing-code.json`(系统出码器出的模块图)守,QrDecodeTest
     */
    fun decode(plane: YPlane): String? {
        val source =
            PlanarYUVLuminanceSource(plane.data, plane.stride, plane.height, 0, 0, plane.width, plane.height, false)
        return try {
            reader.decodeWithState(BinaryBitmap(HybridBinarizer(source))).text
        } catch (_: NotFoundException) {
            null
        } finally {
            reader.reset()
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
