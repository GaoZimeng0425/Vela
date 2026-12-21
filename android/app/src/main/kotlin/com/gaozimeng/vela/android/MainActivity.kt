package com.gaozimeng.vela.android

import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import com.gaozimeng.vela.android.chat.ChatModel
import com.gaozimeng.vela.android.ui.ChatScreen
import com.gaozimeng.vela.android.ui.ScanPairScreen
import com.gaozimeng.vela.android.ui.StartScreen
import com.gaozimeng.vela.android.ui.StatusScreen
import com.gaozimeng.vela.android.ui.theme.VelaColors
import com.gaozimeng.vela.android.ui.theme.VelaTheme

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val app = application as VelaApplication
        val model: AppViewModel by viewModels {
            viewModelFactory { initializer { AppViewModel(app.pairingStore, app.link) } }
        }
        setContent {
            VelaTheme { VelaApp(model, app.chat) }
        }
    }
}

/** 根:按页切换,并跟着前后台开关连接 */
@Composable
fun VelaApp(
    model: AppViewModel,
    chat: ChatModel,
) {
    val page by model.page.collectAsStateWithLifecycle()
    val notice by model.notice.collectAsStateWithLifecycle()
    val linkState by model.linkState.collectAsStateWithLifecycle()
    val lifecycleOwner = LocalLifecycleOwner.current

    // 回到前台就连,退到后台就不占连接。放在组合里而不是 Activity 里:以后接别的入口时这里不用动
    DisposableEffect(lifecycleOwner, model) {
        val observer =
            LifecycleEventObserver { _, event ->
                when (event) {
                    Lifecycle.Event.ON_START -> model.onForeground()
                    Lifecycle.Event.ON_STOP -> model.onBackground()
                    else -> Unit
                }
            }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    // 返回键:扫码页与连接状态页都退一层,其余交给系统
    BackHandler(enabled = page is Page.Scan) { model.closeScanner() }
    BackHandler(enabled = page is Page.Status) { model.closeStatus() }

    Box(
        Modifier
            .fillMaxSize()
            .background(VelaColors.backdrop),
    ) {
        when (val current = page) {
            Page.Loading -> Unit
            Page.Start -> StartScreen(onScan = model::openScanner)
            Page.Scan -> ScanPairScreen(notice = notice, onBack = model::closeScanner, onPairCode = model::onPairCode)
            is Page.Chat ->
                ChatScreen(
                    chat = chat,
                    linkState = linkState,
                    macName = current.pairing.macName,
                    onOpenStatus = model::openStatus,
                )

            is Page.Status ->
                StatusScreen(
                    state = linkState,
                    macName = current.pairing.macName,
                    onScanAgain = model::openScanner,
                    onRetry = model::retry,
                    onUnpair = model::unpair,
                    onBack = model::closeStatus,
                )
        }
    }
}
