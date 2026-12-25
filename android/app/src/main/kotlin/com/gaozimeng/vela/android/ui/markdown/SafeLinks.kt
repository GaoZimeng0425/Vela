package com.gaozimeng.vela.android.ui.markdown

import android.widget.Toast
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.UriHandler

/** 里面的链接打不开(手机上没有能接它的应用)时说一句:系统那份处理器抛异常,链接自己只会默默吞掉 */
@Composable
internal fun SafeLinks(content: @Composable () -> Unit) {
    val system = LocalUriHandler.current
    val context = LocalContext.current
    val safe =
        remember(system, context) {
            object : UriHandler {
                override fun openUri(uri: String) {
                    try {
                        system.openUri(uri)
                    } catch (e: IllegalArgumentException) {
                        Toast.makeText(context, "手机上没有能打开这个链接的应用", Toast.LENGTH_SHORT).show()
                    }
                }
            }
        }
    CompositionLocalProvider(LocalUriHandler provides safe, content = content)
}
