package com.gaozimeng.vela.android.ui.scan

import android.util.Log
import android.util.Size
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.gaozimeng.vela.android.net.QrDecode
import com.gaozimeng.vela.android.net.YPlane

private const val TAG = "VelaPairCamera"

/**
 * 扫码用的相机画面(自 herdr 的 ScanPairScreen 搬来):CameraX 预览铺满给它的大小,同一路流交给取帧分析器认二维码。
 * 每读到一个码就调一次 [onPairCode](在相机的线程上);怎么处置由调用方决定。
 * 离开组合时解绑、关线程
 */
@Composable
fun PairCamera(
    onPairCode: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val mainExecutor = remember(context) { ContextCompat.getMainExecutor(context) }
    // 一次只解一张,单线程就够;QrDecode 里那只读码器也不能并发用
    val executor = remember { java.util.concurrent.Executors.newSingleThreadExecutor() }
    val currentOnPairCode by rememberUpdatedState(onPairCode)
    val previewView =
        remember(context) {
            PreviewView(context).apply { scaleType = PreviewView.ScaleType.FILL_CENTER }
        }

    DisposableEffect(lifecycleOwner) {
        var provider: ProcessCameraProvider? = null
        var disposed = false
        val pending = ProcessCameraProvider.getInstance(context)
        pending.addListener(
            {
                val cameras = pending.get()
                provider = cameras
                if (disposed) return@addListener
                val analysis =
                    ImageAnalysis
                        .Builder()
                        .setResolutionSelector(
                            ResolutionSelector
                                .Builder()
                                .setResolutionStrategy(
                                    ResolutionStrategy(
                                        Size(1280, 720),
                                        ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER,
                                    ),
                                ).build(),
                        ).setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .build()
                        .also { it.setAnalyzer(executor, QrAnalyzer { text -> currentOnPairCode(text) }) }
                val preview = Preview.Builder().build()
                preview.surfaceProvider = previewView.surfaceProvider
                val selector =
                    if (cameras.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) {
                        CameraSelector.DEFAULT_BACK_CAMERA
                    } else {
                        CameraSelector.DEFAULT_FRONT_CAMERA
                    }
                try {
                    cameras.unbindAll()
                    cameras.bindToLifecycle(lifecycleOwner, selector, preview, analysis)
                } catch (e: IllegalArgumentException) {
                    Log.w(TAG, "相机绑不上,扫码页没有画面", e)
                }
            },
            mainExecutor,
        )
        onDispose {
            disposed = true
            provider?.unbindAll()
            executor.shutdown()
        }
    }

    AndroidView(
        factory = { previewView },
        modifier = modifier,
    )
}

/** 取帧分析器:只看 Y 平面(亮度),按相机的转向转正了再认码 */
private class QrAnalyzer(private val onText: (String) -> Unit) : ImageAnalysis.Analyzer {
    /** 第一帧到没到(诊断:相机给了多大的帧、要转多少度) */
    private var loggedFirstFrame = false

    /** 上一次报过的码:同一个码连着好几帧都读得到,只报一次 */
    private var lastReported: String? = null

    override fun analyze(image: ImageProxy) {
        try {
            if (!loggedFirstFrame) {
                loggedFirstFrame = true
                Log.i(TAG, "相机开始出帧:${image.width}x${image.height},转 ${image.imageInfo.rotationDegrees} 度才正")
            }
            val plane = image.planes[0]
            // 帧的末一行常常没填满一行步长:按「行步长 × 高」开数组,缺的留 0
            val data = ByteArray(plane.rowStride * image.height)
            plane.buffer.get(data, 0, plane.buffer.remaining())
            val luminance =
                YPlane(data = data, width = image.width, height = image.height, stride = plane.rowStride)
            val text = QrDecode.decode(QrDecode.rotateCw(luminance, image.imageInfo.rotationDegrees))
            if (text != null && text != lastReported) {
                lastReported = text
                Log.i(TAG, "读到一个码,${text.length} 个字符")
            }
            text?.let(onText)
        } finally {
            image.close()
        }
    }
}
