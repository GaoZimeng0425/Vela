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
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gaozimeng.vela.android.attach.AttachmentOffer
import com.gaozimeng.vela.android.attach.AttachmentUploader
import com.gaozimeng.vela.android.attach.DraftAttachment
import com.gaozimeng.vela.android.attach.MAX_ATTACHMENTS
import com.gaozimeng.vela.android.attach.admit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.File
import java.util.UUID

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
        if (uploader.state.value.isEmpty() && saved.isNotEmpty()) {
            val uris = saved.map(Uri::parse)
            val readable = withContext(Dispatchers.IO) { uris.filter { context.canRead(it) } }
            if (readable.isNotEmpty()) uploader.add(readable)
            val lost = uris.size - readable.size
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
 * 拍照的文件放在缓存里专给它的一个子目录,经 FileProvider 交给相机(res/xml/capture_paths.xml 只开这一个目录)。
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
            if (uri != null && taken) take(listOf(uri))
        }

    fun shoot() {
        val directory = File(context.cacheDir, CAPTURE_DIRECTORY).apply { mkdirs() }
        val file = File(directory, "照片-${UUID.randomUUID().toString().take(8)}.jpg")
        val uri = FileProvider.getUriForFile(context, context.packageName + CAPTURE_AUTHORITY_SUFFIX, file)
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

/** 拍照落在缓存目录的哪个子目录(与 res/xml/capture_paths.xml 一致) */
private const val CAPTURE_DIRECTORY = "captures"

/** 与清单里 FileProvider 的 authorities 一致 */
private const val CAPTURE_AUTHORITY_SUFFIX = ".captures"
