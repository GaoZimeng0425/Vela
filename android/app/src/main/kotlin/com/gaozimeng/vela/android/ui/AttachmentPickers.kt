package com.gaozimeng.vela.android.ui

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.MAX_ATTACHMENTS
import com.gaozimeng.vela.android.attach.admit
import com.gaozimeng.vela.android.attach.discardCapture
import com.gaozimeng.vela.android.attach.newCapture
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** 三个入口:选照片、拍照、选文件;[offer] 是这会儿给不给 */
internal data class AttachmentPickers(
    val photos: () -> Unit,
    val camera: () -> Unit,
    val files: () -> Unit,
    val offer: AttachmentOffer = AttachmentOffer.Offered,
)

/**
 * 草稿里现在有哪些附件,顺带替它记一份 uri:进程被系统收走再回来时,实现方手里是空的,
 * 拿记下的重新加;系统已经收回读权限的那几个直说,不装作还在。
 */
@Composable
internal fun rememberDraftAttachments(
    uploader: AttachmentUploader,
    onNotice: (String) -> Unit,
): List<DraftAttachment> {
    val context = LocalContext.current
    val notice by rememberUpdatedState(onNotice)
    var saved by rememberSaveable { mutableStateOf(listOf<String>()) }
    LaunchedEffect(uploader) {
        // 手里可能已经有一个了(进程重建后相机的结果先到):只加缺的那几个,不因为非空就整份不要
        val missing = saved.map(Uri::parse).filterNot { uri -> uploader.state.value.any { it.uri == uri } }
        if (missing.isNotEmpty()) {
            val readable = withContext(Dispatchers.IO) { missing.filter { context.canRead(it) } }
            val accepted = admit(uploader.state.value, readable).accepted
            if (accepted.isNotEmpty()) uploader.add(accepted)
            val lost = missing.size - readable.size
            if (lost > 0) notice("有 $lost 个附件读不到了,要再选一次")
        }
        uploader.state.collect { list -> saved = list.map { it.uri.toString() } }
    }
    val current by uploader.state.collectAsStateWithLifecycle()
    return current
}

private fun Context.canRead(uri: Uri): Boolean = runCatching { contentResolver.openInputStream(uri)?.use { true } ?: false }.getOrDefault(false)

/** 读权限能留到进程之后的就留着;给不了的(自己的 FileProvider)不用留 */
private fun Context.keepReadable(uris: List<Uri>) {
    uris.forEach { uri ->
        runCatching { contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
    }
}

/**
 * 系统的选图(Android 11 上没有照片选择器时它自己退到系统的文件选择)、选文件与拍照。
 * 拍照的文件放哪、什么时候删见 attach/Captures.kt。
 */
@Composable
internal fun rememberAttachmentPickers(
    uploader: AttachmentUploader,
    onNotice: (String) -> Unit,
): AttachmentPickers {
    val context = LocalContext.current
    val notice by rememberUpdatedState(onNotice)

    fun take(uris: List<Uri>) {
        if (uris.isEmpty()) return
        val admission = admit(uploader.state.value, uris)
        if (admission.overflow) notice("一句话最多带 $MAX_ATTACHMENTS 个附件")
        context.keepReadable(admission.accepted)
        if (admission.accepted.isNotEmpty()) uploader.add(admission.accepted)
    }

    fun open(start: () -> Unit) {
        try {
            start()
        } catch (_: ActivityNotFoundException) {
            notice("这台手机上没有能打开它的应用")
        }
    }

    val photos = rememberLauncherForActivityResult(ActivityResultContracts.PickMultipleVisualMedia(MAX_ATTACHMENTS)) { take(it) }
    val files = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { take(it) }

    // 相机开着时进程可能被收走:正在拍的那张记下来,回来接得上
    var capture by rememberSaveable { mutableStateOf<String?>(null) }
    val camera =
        rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { taken ->
            val uri = capture?.let(Uri::parse)
            capture = null
            if (uri != null && taken) take(listOf(uri)) else uri?.let { discardCapture(context, it) }
        }

    fun shoot() {
        val uri = newCapture(context)
        capture = uri.toString()
        open { camera.launch(uri) }
    }

    // 清单里声明过相机权限(扫码用)的应用,叫系统相机也得先拿到它,否则直接抛异常
    val permission =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) shoot() else notice("没有相机权限,去系统设置里打开")
        }

    return AttachmentPickers(
        photos = { open { photos.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) } },
        camera = {
            if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                shoot()
            } else {
                permission.launch(Manifest.permission.CAMERA)
            }
        },
        files = { open { files.launch(arrayOf("*/*")) } },
    )
}
