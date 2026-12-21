package com.gaozimeng.vela.android

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import com.gaozimeng.vela.android.data.Pairing
import kotlinx.coroutines.launch

/**
 * 只进 debug 包(见 src/debug/AndroidManifest.xml):把一份配对直接存下来,再进主界面,不用扫码。
 * 经 adb 启动,参数放 extras 里:
 * `token`(必有)、`host`(默认 127.0.0.1)、`port`(默认 7791)、`name`、`hosts`(多个地址用逗号隔开,给了就不用 host / port)。
 * 用法与清理办法见 android/README.md「调试用的配对钩子」
 */
class DebugPairActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val token = intent.getStringExtra("token")
        if (token.isNullOrBlank()) {
            finish()
            return
        }
        val hosts =
            intent
                .getStringExtra("hosts")
                ?.split(',')
                ?.map { it.trim() }
                ?.filter { it.isNotEmpty() }
                ?.takeIf { it.isNotEmpty() }
                ?: listOf("${intent.getStringExtra("host") ?: "127.0.0.1"}:${intent.getIntExtra("port", 7791)}")
        val pairing = Pairing(token = token, hosts = hosts, macName = intent.getStringExtra("name"))

        val app = application as VelaApplication
        app.appScope.launch {
            app.pairingStore.save(pairing)
            // CLEAR_TOP:主界面已在栈顶就复用它,再 am start 一次不多开一个实例
            startActivity(
                Intent(this@DebugPairActivity, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP),
            )
            finish()
        }
    }
}
