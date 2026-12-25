package com.gaozimeng.vela.android.ui

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.gaozimeng.vela.android.ScanNotice
import com.gaozimeng.vela.android.ui.components.CapsuleButton
import com.gaozimeng.vela.android.ui.components.PageHeader
import com.gaozimeng.vela.android.ui.icons.MaterialSymbols
import com.gaozimeng.vela.android.ui.scan.PairCamera
import com.gaozimeng.vela.android.ui.theme.DesignTokens
import com.gaozimeng.vela.android.ui.theme.Hairline
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaType
import com.gaozimeng.vela.android.ui.theme.iconSize

private enum class CameraPermission {
    Granted,
    Denied,
}

private fun cameraPermission(context: Context): CameraPermission =
    if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
        CameraPermission.Granted
    } else {
        CameraPermission.Denied
    }

/** 从 Compose 拿到的 Context 一层层剥到 Activity */
private fun Context.findActivity(): Activity? {
    var current = this
    while (current is ContextWrapper) {
        if (current is Activity) return current
        current = current.baseContext
    }
    return null
}

/**
 * 扫码配对页(自 herdr 的 ScanPairScreen 搬来,界面按 Vela 重写):一个方框放相机,读到的码交给 [onPairCode]。
 * 相机权限在这页里要:第一次拒绝还给「再试一次」,彻底拒绝只剩「打开设置」。
 * [notice] 是上一枚码的处置结果(不是配对码、版本太新),由调用方给、由调用方清
 */
@Composable
fun ScanPairScreen(
    notice: ScanNotice?,
    onBack: () -> Unit,
    onPairCode: (String) -> Unit,
    modifier: Modifier = Modifier,
    /** 还在最上面吗:返回了、认出来了,页还在淡出,相机这一刻就关 */
    active: Boolean = true,
) {
    val context = LocalContext.current
    var permission by remember { mutableStateOf(cameraPermission(context)) }
    var canAskAgain by remember { mutableStateOf(true) }
    val launcher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            permission = if (granted) CameraPermission.Granted else CameraPermission.Denied
            canAskAgain =
                granted ||
                context.findActivity()?.shouldShowRequestPermissionRationale(Manifest.permission.CAMERA) == true
        }

    // 进来就问一次;从系统设置回来时再看一眼
    LaunchedEffect(Unit) {
        if (permission != CameraPermission.Granted) launcher.launch(Manifest.permission.CAMERA)
    }
    LifecycleResumeEffect(Unit) {
        permission = cameraPermission(context)
        onPauseOrDispose {}
    }

    ScanPairLayout(
        camera = permission == CameraPermission.Granted,
        paused = !active,
        notice = notice,
        onBack = onBack,
        onPairCode = onPairCode,
        onRetry =
        if (permission == CameraPermission.Denied && canAskAgain) {
            { launcher.launch(Manifest.permission.CAMERA) }
        } else {
            null
        },
        onOpenSettings =
        if (permission == CameraPermission.Denied) {
            {
                context.startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", context.packageName, null),
                    ),
                )
            }
        } else {
            null
        },
        modifier = modifier,
    )
}

/** 扫码页的样子,不含要权限的那套动作;截图测试也直接画它 */
@Composable
internal fun ScanPairLayout(
    camera: Boolean,
    notice: ScanNotice?,
    onBack: () -> Unit,
    onPairCode: (String) -> Unit,
    onRetry: (() -> Unit)?,
    onOpenSettings: (() -> Unit)?,
    modifier: Modifier = Modifier,
    paused: Boolean = false,
) {
    val frameShape = RoundedCornerShape(DesignTokens.Radius.lg.dp)

    Column(
        modifier
            .fillMaxSize()
            .statusBarsPadding(),
    ) {
        PageHeader(title = "扫码配对", onBack = onBack)

        Column(Modifier.fillMaxWidth().padding(horizontal = DesignTokens.Spacing.lg.dp)) {
            Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
            Box(
                Modifier
                    .fillMaxWidth()
                    .aspectRatio(1f)
                    .clip(frameShape)
                    .background(VelaColors.fill)
                    .border(Hairline, VelaColors.glassEdge, frameShape),
                contentAlignment = Alignment.Center,
            ) {
                if (camera) {
                    if (!paused) PairCamera(onPairCode = onPairCode, modifier = Modifier.fillMaxSize())
                } else {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Icon(
                            imageVector = MaterialSymbols.QrCodeScanner,
                            contentDescription = null,
                            tint = VelaColors.textTertiary,
                            modifier = Modifier.size(iconSize(DesignTokens.Typography.iconLg)),
                        )
                        Spacer(Modifier.height(DesignTokens.Spacing.md.dp))
                        Text(text = "需要相机权限才能扫码", style = VelaType.bodyStrong, color = VelaColors.primary)
                        Spacer(Modifier.height(DesignTokens.Spacing.xs.dp))
                        Text(
                            text = "相机只用来认二维码。",
                            style = VelaType.body,
                            color = VelaColors.textSecondary,
                            textAlign = TextAlign.Center,
                        )
                    }
                }
            }

            if (onRetry != null || onOpenSettings != null) {
                Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
                Row(horizontalArrangement = Arrangement.spacedBy(DesignTokens.Spacing.sm.dp)) {
                    onRetry?.let { CapsuleButton(text = "再试一次", onClick = it) }
                    onOpenSettings?.let { CapsuleButton(text = "打开设置", onClick = it) }
                }
            }

            Spacer(Modifier.height(DesignTokens.Spacing.lg.dp))
            Text(
                text = "把 Mac 上 Vela 设置「手机」页里的二维码放进框里。",
                style = VelaType.body,
                color = VelaColors.textSecondary,
            )
            if (notice != null) {
                // 扫错了、版本太新、没存上,都是出错:红(DESIGN.md「Colors」,与对话列表里的提示行同色);
                // 琥珀只属于声音与「需要你」
                Spacer(Modifier.height(DesignTokens.Spacing.sm.dp))
                Text(text = notice.text(), style = VelaType.body, color = VelaColors.red)
            }
        }
    }
}

/** 扫到一枚码之后的提示(还没配上,留在扫码页);枚举在 AppViewModel.kt */
fun ScanNotice.text(): String =
    when (this) {
        ScanNotice.NotPairCode -> "这不是 Vela 的配对码。扫 Mac 上 Vela 设置「手机」页里的那一个。"
        ScanNotice.NewerVersion -> "这个配对码来自更新版本的 Vela。先升级手机上的 Vela,再扫一次。"
        ScanNotice.NotSaved -> "配对没存上:手机的存储这会儿写不进去。清一清空间,再扫一次。"
    }
